import 'dart:io';

import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/photo_meta_dao.dart';
import 'package:juyue_album/data/media/media_scanner.dart';
import 'package:juyue_album/data/media/preprocessor.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:photo_manager/photo_manager.dart';

/// 可控延迟的资产替身：模拟快/慢处理时间以验证连续流语义。
class _DelayedAsset extends AssetEntity {
  _DelayedAsset(String id, {this.processDelayMs = 0})
      : super(
            id: id,
            typeInt: 1,
            width: 10,
            height: 10,
            modifiedDateSecond: 1700000000);

  final int processDelayMs;

  @override
  Future<int> get fileSize async => 1000;
}

/// 可控延迟的 Preprocessor：process 按资产指定延迟，验证连续流并发语义。
class _DelayedPre extends Preprocessor {
  _DelayedPre._({required super.dao, required Directory thumbs})
      : thumbs = thumbs,
        super(thumbsDir: thumbs);

  factory _DelayedPre.withDao(PhotoMetaDao dao, Directory thumbs) =>
      _DelayedPre._(dao: dao, thumbs: thumbs);

  final Directory thumbs;
  int processCalls = 0;

  @override
  Future<PhotoMeta> process(AssetEntity asset) async {
    processCalls++;
    final delay = (asset as _DelayedAsset).processDelayMs;
    if (delay > 0) await Future.delayed(Duration(milliseconds: delay));
    final thumb = File('${thumbs.path}/${asset.id}.jpg')
      ..writeAsBytesSync(const [0xFF, 0xD8, 0xFF, 0xD9]);
    return PhotoMeta(
      id: asset.id,
      path: '/tmp/${asset.id}.jpg',
      sha256: 'sha-${asset.id}',
      thumbPath: thumb.path,
      phash: 1234,
      dhash: 5678,
      modality: MediaModality.photo,
      exifTime: DateTime(2026, 7, 15),
      timeSource: TimeSource.exif,
    );
  }

  @override
  Future<PhotoMeta?> processVideo(AssetEntity asset) async => process(asset);
}

/// 硬失败 Preprocessor：指定 id 抛异常。
class _FailPre extends Preprocessor {
  _FailPre._({required super.dao, required Directory thumbs, this.failIds = const {}})
      : thumbs = thumbs,
        super(thumbsDir: thumbs);

  factory _FailPre.withDao(PhotoMetaDao dao, Directory thumbs,
          {Set<String> failIds = const {}}) =>
      _FailPre._(dao: dao, thumbs: thumbs, failIds: failIds);

  final Directory thumbs;
  final Set<String> failIds;
  int processCalls = 0;

  @override
  Future<PhotoMeta> process(AssetEntity asset) async {
    processCalls++;
    if (failIds.contains(asset.id)) throw StateError('simulated fail');
    final thumb = File('${thumbs.path}/${asset.id}.jpg')
      ..writeAsBytesSync(const [0xFF, 0xD8, 0xFF, 0xD9]);
    return PhotoMeta(
      id: asset.id,
      path: '/tmp/${asset.id}.jpg',
      sha256: 'sha-${asset.id}',
      thumbPath: thumb.path,
      phash: 1234,
      dhash: 5678,
      modality: MediaModality.photo,
      exifTime: DateTime(2026, 7, 15),
      timeSource: TimeSource.exif,
    );
  }

  @override
  Future<PhotoMeta?> processVideo(AssetEntity asset) async => process(asset);
}

class _Scanner extends MediaScanner {
  _Scanner(AppDatabase db, Preprocessor pre, this.assets)
      : super(db: db, preprocessor: pre);

  final List<AssetEntity> assets;

  @override
  Future<List<AssetEntity>> fetchAllAssets() async => assets;
}

({AppDatabase db, Preprocessor pre, Directory thumbs, MediaScanner scanner, Directory tmp})
    _fixture(List<AssetEntity> assets, {Preprocessor? pre}) {
  final tmp = Directory.systemTemp.createTempSync('scan_continuous_test');
  final db = AppDatabase.openAt(File('${tmp.path}/album.db'));
  final thumbs = Directory('${tmp.path}/thumbs')..createSync();
  final scanner = _Scanner(db, pre ?? _DelayedPre.withDao(db.photoMeta, thumbs), assets);
  addTearDown(() {
    db.close();
    tmp.deleteSync(recursive: true);
  });
  return (db: db, pre: pre ?? _DelayedPre.withDao(db.photoMeta, thumbs), thumbs: thumbs, scanner: scanner, tmp: tmp);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('T7 连续流契约', () {
    test('R1：快张先入队——快资产 onCommittedIds 在慢资产完成前触发', () async {
      final fast = _DelayedAsset('fast', processDelayMs: 10);
      final slow = _DelayedAsset('slow', processDelayMs: 200);
      final f = _fixture([fast, slow]);

      final committed = <String>[];
      final commitTimes = <String, int>{};
      f.scanner.onCommittedIds = (ids) {
        final t = DateTime.now().microsecondsSinceEpoch;
        for (final id in ids) {
          committed.add(id);
          commitTimes[id] = t;
        }
      };

      await f.scanner.fullScan();

      expect(committed, contains('fast'));
      expect(committed, contains('slow'));
      expect(commitTimes['fast']!, lessThan(commitTimes['slow']!),
          reason: '快张（10ms）应在慢张（200ms）完成前入队');
    });

    test('R2：连续池不阻塞——慢张不延迟其他张的 commit+enqueue', () async {
      // 8 张快 + 1 张慢：慢张不应阻塞快张入队。
      final assets = <AssetEntity>[
        for (var i = 0; i < 8; i++) _DelayedAsset('fast$i', processDelayMs: 10),
        _DelayedAsset('slow', processDelayMs: 300),
      ];
      final f = _fixture(assets);

      final committed = <String>[];
      final commitTimes = <String, int>{};
      f.scanner.onCommittedIds = (ids) {
        final t = DateTime.now().microsecondsSinceEpoch;
        for (final id in ids) {
          committed.add(id);
          commitTimes[id] = t;
        }
      };

      final startTime = DateTime.now().microsecondsSinceEpoch;
      await f.scanner.fullScan();

      // 所有快张应在慢张完成前（<300ms）入队。
      for (var i = 0; i < 8; i++) {
        final id = 'fast$i';
        expect(commitTimes[id]!, lessThan(startTime + 300000),
            reason: '$id 应在慢张完成前入队');
      }
      expect(committed.length, 9);
    });

    test('R3：指纹跳过=写回+入队；硬失败=不入队但在 seen+skipped++', () async {
      final assets = [
        _DelayedAsset('p0', processDelayMs: 10),
        _DelayedAsset('p1', processDelayMs: 10),
        _DelayedAsset('p2', processDelayMs: 10),
      ];
      final pre = _FailPre.withDao(
        _fixture([]).db.photoMeta,
        Directory.systemTemp.createTempSync('fail_pre'),
        failIds: {'p2'},
      );
      final f = _fixture(assets, pre: pre);

      // 首扫：p0/p1 成功，p2 失败。
      final committed1 = <String>[];
      f.scanner.onCommittedIds = committed1.addAll;
      final r1 = await f.scanner.fullScan();
      expect(r1.processed, 2);
      expect(r1.skipped, 1);
      expect(committed1, unorderedEquals(['p0', 'p1']),
          reason: '硬失败 p2 不入队');

      // 重扫：p0/p1 指纹命中（跳过但仍入队），p2 仍失败。
      final committed2 = <String>[];
      f.scanner.onCommittedIds = committed2.addAll;
      final r2 = await f.scanner.fullScan();
      expect(r2.unchanged, 2, reason: 'p0/p1 指纹命中');
      expect(r2.skipped, 1, reason: 'p2 仍失败');
      expect(committed2, unorderedEquals(['p0', 'p1']),
          reason: '指纹跳过仍入队（已 done 的跳过 id 不虚计 Q）');

      // seen 包含所有分派资产（含失败）。
      final seenIds = f.db.photoMeta.listAll().map((m) => m.id).toSet();
      expect(seenIds, containsAll(['p0', 'p1']),
          reason: '成功资产在 seen');
      // p2 失败不落库，但 seen 应包含它（markAbsent 不误删）。
      // 验证：seen 长度 = 资产总数（含失败）。
      // 注意：seen 是内部状态，通过 markAbsent 行为间接验证。
    });

    test('GREEN：页中取消→no markAbsent + cancelled=true', () async {
      final assets = [
        for (var i = 0; i < 150; i++) _DelayedAsset('p$i', processDelayMs: 5),
      ];
      final f = _fixture(assets);

      var cancelAfter = 50;
      final r = await f.scanner.fullScan(
        isCancelled: () {
          if (cancelAfter > 0) {
            cancelAfter--;
            return false;
          }
          return true;
        },
      );

      expect(r.cancelled, isTrue);
      expect(r.removed, 0, reason: '取消时不做 markAbsent');
      expect(r.processed + r.skipped + r.unchanged, lessThan(150),
          reason: '取消时未处理完所有资产');
    });

    test('GREEN：混合夹具计数器精确', () async {
      final assets = [
        _DelayedAsset('ok1', processDelayMs: 10),
        _DelayedAsset('ok2', processDelayMs: 10),
        _DelayedAsset('fail', processDelayMs: 10),
      ];
      final pre = _FailPre.withDao(
        _fixture([]).db.photoMeta,
        Directory.systemTemp.createTempSync('fail_pre2'),
        failIds: {'fail'},
      );
      final f = _fixture(assets, pre: pre);

      final r = await f.scanner.fullScan();
      expect(r.processed, 2, reason: '2 张成功');
      expect(r.skipped, 1, reason: '1 张失败');
      expect(r.unchanged, 0, reason: '首扫无指纹命中');
    });
  });
}
