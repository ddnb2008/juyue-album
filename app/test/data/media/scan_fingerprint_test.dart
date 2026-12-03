/// 批 C T2 重扫指纹短路真路径测试（design §7.2）：真 MediaScanner.fullScan
/// + 临时库 + fake 资产源 + 计数 Preprocessor（mass_removal_fuse_test idiom）。
/// 覆盖：首扫/重扫零 process/变更重算/NULL 无效源全量/熔断交互/取消页边界/
/// onCommittedIds 流契约/纯函数补充断言。
library;

import 'dart:io';

import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/photo_meta_dao.dart';
import 'package:juyue_album/core/db/ocr_meta_dao.dart';
import 'package:juyue_album/data/media/media_scanner.dart';
import 'package:juyue_album/data/media/preprocessor.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/enrich/enrich_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:photo_manager/photo_manager.dart';

import '../../helpers/db_kit.dart';

/// 可控 fileSize/mtime 的资产替身：继承真 AssetEntity，覆盖 fileSize getter，
/// 可模拟 0 / 通道抛错（AssetEntity 非 final class，构造器全参公开）。
class _FpAsset extends AssetEntity {
  _FpAsset(String id, {int? size, int? mtime})
      : _size = size ?? 1000,
        _throwOnSize = false,
        super(id: id, typeInt: 1, width: 10, height: 10, modifiedDateSecond: mtime);

  _FpAsset.bad(String id)
      : _size = 0,
        _throwOnSize = true,
        super(id: id, typeInt: 1, width: 10, height: 10,
            modifiedDateSecond: 1700000000);

  final int _size;
  final bool _throwOnSize;

  int get sizeValue => _size;

  @override
  Future<int> get fileSize async {
    if (_throwOnSize) throw StateError('channel fail');
    return _size;
  }
}

/// 计数 Preprocessor：process/processVideo 只生成带真实 thumb 文件的 PhotoMeta，
/// 不碰平台通道；可指定硬失败 id 与每次成功写入的 sha 前缀以观察覆写。
class _CountingPre extends Preprocessor {
  _CountingPre._({required super.dao, required Directory thumbs,
      this.failIds = const {}})
      : thumbs = thumbs,
        super(thumbsDir: thumbs);

  factory _CountingPre.withDao(PhotoMetaDao dao, Directory thumbs,
          {Set<String> failIds = const {}}) =>
      _CountingPre._(dao: dao, thumbs: thumbs, failIds: failIds);

  final Directory thumbs;
  final Set<String> failIds;
  int processCalls = 0;
  int videoCalls = 0;
  int _shaSeq = 0;

  @override
  Future<PhotoMeta> process(AssetEntity asset) async {
    processCalls++;
    if (failIds.contains(asset.id)) throw StateError('simulated fail');
    final thumb = File('${thumbs.path}/${asset.id}.jpg')
      ..writeAsBytesSync(const [0xFF, 0xD8, 0xFF, 0xD9]);
    return PhotoMeta(
      id: asset.id,
      path: '/tmp/${asset.id}.jpg',
      sha256: 'sha-${asset.id}-${++_shaSeq}',
      thumbPath: thumb.path,
      phash: 1234,
      dhash: 5678,
      modality: MediaModality.photo,
      exifTime: DateTime(2026, 7, 15),
      timeSource: TimeSource.exif,
    );
  }

  @override
  Future<PhotoMeta?> processVideo(AssetEntity asset) async {
    videoCalls++;
    return process(asset);
  }
}

/// 视频资产替身（typeInt=2 = AssetType.video），走 processVideo 分派。
class _VideoAsset extends _FpAsset {
  _VideoAsset(super.id) : super(mtime: 1700000000); // 默认 mtime=null 会走无指纹路径

  @override
  AssetType get type => AssetType.video;
}

/// 可控 processVideo null-return 的 Preprocessor：首轮模拟 getMediaUrl 空 /
/// extractor 缺失等硬失败（返 null 不抛），次轮恢复成功入库。
class _FlakyVideoPre extends _CountingPre {
  _FlakyVideoPre._({required super.dao, required Directory thumbDir})
      : super._(thumbs: thumbDir);

  factory _FlakyVideoPre.withDao(PhotoMetaDao dao, Directory thumbs) =>
      _FlakyVideoPre._(dao: dao, thumbDir: thumbs);

  bool hardFail = true;

  @override
  Future<PhotoMeta?> processVideo(AssetEntity asset) async {
    videoCalls++;
    if (hardFail) return null; // processVideo 契约：硬失败返 null 不抛
    final thumb = File('${thumbsDir.path}/${asset.id}.jpg')
      ..writeAsBytesSync(const [0xFF, 0xD8, 0xFF, 0xD9]);
    return PhotoMeta(
      id: asset.id,
      path: asset.id,
      sha256: 'video:${asset.id}',
      thumbPath: thumb.path,
      modality: MediaModality.photo,
      kind: 'video',
      exifTime: DateTime(2026, 7, 15),
      timeSource: TimeSource.mtime,
    );
  }
}

class _Scanner extends MediaScanner {
  _Scanner(AppDatabase db, Preprocessor pre, this.assets)
      : super(db: db, preprocessor: pre);

  final List<AssetEntity> assets;

  @override
  Future<List<AssetEntity>> fetchAllAssets() async => assets;
}

AssetEntity asset(String id, {int size = 1000, int mtime = 1700000000}) =>
    _FpAsset(id, size: size, mtime: mtime);

({AppDatabase db, Preprocessor pre, Directory thumbs, MediaScanner scanner, Directory tmp})
    _fixture(List<AssetEntity> assets, {Set<String> failIds = const {}}) {
  final tmp = Directory.systemTemp.createTempSync('scan_fp_test');
  final db = AppDatabase.openAt(File('${tmp.path}/album.db'));
  final thumbs = Directory('${tmp.path}/thumbs')..createSync();
  final pre = _CountingPre.withDao(db.photoMeta, thumbs, failIds: failIds);
  final scanner = _Scanner(db, pre, assets);
  addTearDown(() {
    db.close();
    tmp.deleteSync(recursive: true);
  });
  return (db: db, pre: pre, thumbs: thumbs, scanner: scanner, tmp: tmp);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('纯函数补充断言', () {
    test('scanFingerprintMatches：NULL 不命中 / 相等命中 / 单字段不等不命中', () {
      final now = (size: 1000, mtimeSec: 1700);
      expect(scanFingerprintMatches(null, now), isFalse);
      expect(scanFingerprintMatches((size: null, mtimeSec: 1700), now), isFalse);
      expect(scanFingerprintMatches((size: 1000, mtimeSec: null), now), isFalse);
      expect(scanFingerprintMatches((size: 1000, mtimeSec: 1700), now), isTrue);
      expect(scanFingerprintMatches((size: 1001, mtimeSec: 1700), now), isFalse);
      expect(scanFingerprintMatches((size: 1000, mtimeSec: 1701), now), isFalse);
    });
  });

  test('首扫：3 张 → 3 process、unchanged=0、fp 三行写实', () async {
    final f = _fixture([asset('p0'), asset('p1'), asset('p2')]);
    final r = await f.scanner.fullScan();
    expect((f.pre as _CountingPre).processCalls, 3);
    expect(r.unchanged, 0);
    expect(r.processed, 3);
    final fps = f.db.photoMeta.loadScanFingerprints(['p0', 'p1', 'p2']);
    expect(fps.length, 3);
    for (final fp in fps.values) {
      expect(fp.size, 1000);
      expect(fp.mtimeSec, 1700000000);
    }
  });

  test('重扫同指纹：process 增量 0、unchanged=3、DB 字段逐位不变、seen 3、markAbsent 无误伤',
      () async {
    final assets = [asset('p0'), asset('p1'), asset('p2')];
    final f = _fixture(assets);
    await f.scanner.fullScan();
    final before = f.db.photoMeta
        .listAll()
        .map((m) => (m.id, m.sha256, m.thumbPath, m.phash, m.dhash, m.deleted))
        .toList()
      ..sort((a, b) => a.$1.compareTo(b.$1));
    final second = _Scanner(f.db, f.pre, assets);
    final r = await second.fullScan();
    expect((f.pre as _CountingPre).processCalls, 3, reason: '第二扫零增量 process');
    expect(r.unchanged, 3);
    expect(r.processed, 0);
    expect(r.removed, 0);
    final after = f.db.photoMeta
        .listAll()
        .map((m) => (m.id, m.sha256, m.thumbPath, m.phash, m.dhash, m.deleted))
        .toList()
      ..sort((a, b) => a.$1.compareTo(b.$1));
    expect(after, before, reason: 'DB sha/phash/thumb/deleted 字段逐位不变');
    expect(f.db.photoMeta.listAll().length, 3);
  });

  test('变更检测：size 变 / mtime 变 / thumb 删 → 恰好对应张重算', () async {
    final assets = [asset('p0'), asset('p1'), asset('p2')];
    final f = _fixture(assets);
    await f.scanner.fullScan();
    expect((f.pre as _CountingPre).processCalls, 3);

    final sizeChanged = asset('p0', size: 2000);
    final mtimeChanged = asset('p1', mtime: 1700000001);
    final thumbLost = asset('p2');
    File('${f.thumbs.path}/p2.jpg').deleteSync();
    final r = await _Scanner(f.db, f.pre, [sizeChanged, mtimeChanged, thumbLost])
        .fullScan();
    expect((f.pre as _CountingPre).processCalls, 6, reason: '三张全部重算');
    expect(r.unchanged, 0);
    expect(r.processed, 3);
    final fps = f.db.photoMeta.loadScanFingerprints(['p0', 'p1', 'p2']);
    expect(fps['p0']!.size, 2000);
    expect(fps['p1']!.mtimeSec, 1700000001);
    expect(File('${f.thumbs.path}/p2.jpg').existsSync(), isTrue,
        reason: 'thumb 缺失触发重建');
  });

  test('无效源：fp NULL 行 / fileSize==0 / mtime=null / 通道抛错 → 全量且不写坏 fp',
      () async {
    final f = _fixture([
      asset('p0'),
      _FpAsset('p1', size: 0),
      _FpAsset('p2'), // mtime=null（构造器未给 modifiedDateSecond）
      _FpAsset.bad('p3'),
    ]);
    // p0 行存在但 fp 保持 NULL（模拟 T1 升级后未回填行）。
    f.db.photoMeta.upsert(testPhotoMeta('p0'));
    final r = await f.scanner.fullScan();
    expect((f.pre as _CountingPre).processCalls, 4, reason: '四张全量路径');
    expect(r.unchanged, 0);
    final fps = f.db.photoMeta.loadScanFingerprints(['p0', 'p1', 'p2', 'p3']);
    expect(fps['p0']!.size, 1000, reason: 'NULL 行扫后回填好 fp');
    expect(fps['p1']!.size, isNull, reason: 'size=0 不写坏 fp');
    expect(fps['p2']!.mtimeSec, isNull, reason: 'mtime=null 不写坏 fp');
    expect(fps['p3']!.size, isNull, reason: '通道抛错不写 fp');
  });

  test('熔断交互：10 张活照片 9 张 fp 命中、本轮只枚举 1 张 → fused=true、removed=0、全存活',
      () async {
    final all = [for (var i = 0; i < 10; i++) asset('p$i')];
    final f = _fixture(all);
    await f.scanner.fullScan(); // 首扫全部 10 张写 fp
    expect((f.pre as _CountingPre).processCalls, 10);

    // 本轮枚举只有 1 张（模拟枚举退化），其余 9 张本可跳过——必须仍算缺席。
    final r = await _Scanner(f.db, f.pre, [asset('p0')]).fullScan();
    expect(r.fused, isTrue);
    expect(r.removed, 0);
    expect(r.unchanged, 1);
    expect(f.db.photoMeta.listAll().length, 10);
  });

  test('取消在页边界：第一次部分处理，第二轮回填，removed==0', () async {
    // 101 张 → 2 页（pageSize=100），中途取消。
    final assets = [for (var i = 0; i < 101; i++) asset('p${i.toString().padLeft(3, '0')}')];
    final f = _fixture(assets);

    // 第一次扫描：在 50 次取消检查后取消
    // 注意：连续流设计中 8 个 worker 并行，每个 worker 独立检查取消，
    // 所以实际处理的资产数可能少于预期（worker 并行检查导致更快触发取消）
    var cancelAfter = 50;
    final first = await f.scanner.fullScan(
      isCancelled: () {
        cancelAfter--;
        return cancelAfter < 0;
      },
    );
    expect(first.cancelled, isTrue);
    expect(first.removed, 0);
    final fpsAfter = f.db.photoMeta.loadScanFingerprints(assets.map((a) => a.id));
    expect(fpsAfter.length, greaterThan(0),
        reason: '取消前处理了部分资产');
    expect(fpsAfter.length, lessThan(101),
        reason: '未处理完所有资产');
    final firstProcessCount = (f.pre as _CountingPre).processCalls;
    expect(firstProcessCount, greaterThan(0));
    expect(firstProcessCount, lessThan(101));

    // 第二次扫描：创建新的 scanner 实例，不取消，处理完所有资产
    final scanner2 = _Scanner(f.db, f.pre, assets);
    final second = await scanner2.fullScan(isCancelled: () => false);
    expect(second.removed, 0);
    expect(second.cancelled, isFalse);

    // 验证所有资产都有指纹（两轮合计处理完）
    final allFps = f.db.photoMeta.loadScanFingerprints(assets.map((a) => a.id));
    expect(allFps.length, 101, reason: '两轮合计处理完所有资产');
  });

  test('onCommittedIds：跳过 id 入列、硬失败 id 不入列', () async {
    final f = _fixture([asset('p0'), asset('p1'), asset('p2')],
        failIds: {'p2'});
    await f.scanner.fullScan();
    final committed = <String>[];
    f.scanner.onCommittedIds = committed.addAll;
    final r = await f.scanner.fullScan();
    expect(r.unchanged, 2);
    expect(r.skipped, 1);
    expect(committed, unorderedEquals(['p0', 'p1']),
        reason: '跳过 id 入列，硬失败 id 不入列');
  });

  test('视频硬失败（processVideo 返 null）不写 fp，已有行+thumb 下轮仍全量重试', () async {
    final tmp = Directory.systemTemp.createTempSync('scan_fp_video_test');
    final db = AppDatabase.openAt(File('${tmp.path}/album.db'));
    final thumbs = Directory('${tmp.path}/thumbs')..createSync();
    final thumb = File('${thumbs.path}/v0.jpg')
      ..writeAsBytesSync(const [0xFF, 0xD8, 0xFF, 0xD9]);
    final pre = _FlakyVideoPre.withDao(db.photoMeta, thumbs);
    final scanner = _Scanner(db, pre, [_VideoAsset('v0')]);
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });
    // 已有旧行 + 真实 thumb（模拟之前成功入库的视频本次 getMediaUrl 失败）。
    db.photoMeta.upsert(testPhotoMeta('v0', thumbPath: thumb.path));

    final first = await scanner.fullScan();
    expect(pre.videoCalls, 1);
    expect(first.skipped, 1);
    expect(first.unchanged, 0);
    expect(first.processed, 0);
    final afterFail = db.photoMeta.loadScanFingerprints(['v0']);
    expect(afterFail['v0']!.size, isNull,
        reason: 'null-return 硬失败不写 fp（行在但 fp_size NULL）');
    expect(afterFail['v0']!.mtimeSec, isNull);

    // 下轮同 (size,mtime) + thumb 仍在：若上轮误写 fp 会被短路，必须仍全量。
    pre.hardFail = false;
    final second = await scanner.fullScan();
    expect(pre.videoCalls, 2, reason: '硬失败行下轮仍走 processVideo');
    expect(second.unchanged, 0);
    expect(second.processed, 1);
    final afterOk = db.photoMeta.loadScanFingerprints(['v0']);
    expect(afterOk['v0']!.size, 1000, reason: '成功后照常写 fp');
  });

  test('流接线：已 done 跳过 id 不虚计 Q，todo 跳过 id 仍被批 worker 接手', () async {
    // 用 StreamEnrichQueue + 批 worker 的真实工作量判据验证两条契约。
    final f = _fixture([asset('p0'), asset('p1')]);
    await f.scanner.fullScan();
    // p0 已 done，p1 仍是 todo（上次 failed 的现实形态）。
    f.db.ocrMeta.upsert(const OcrRow(
        photoId: 'p0', text: '', density: 0, nBlocks: 0,
        status: 'done', source: 'test'));
    final doneBefore = f.db.ocrMeta.donePhotoIds();
    final skipIds = f.db.dedupMerge.loadSkipMap().keys.toSet();
    final q = StreamEnrichQueue();
    f.scanner.onCommittedIds = (ids) => q.enqueue(ids);
    final r = await f.scanner.fullScan();
    expect(r.unchanged, 2);
    final batch = q.takeBatch();
    expect(batch, unorderedEquals(['p0', 'p1']),
        reason: '跳过 id 全入队（批 B 契约）');
    final accountable = batch
        .where((id) => !doneBefore.contains(id) && !skipIds.contains(id))
        .length;
    expect(accountable, 1, reason: '已 done 跳过 id 不虚计 Q；todo 跳过 id 仍算工作量');
  });
}
