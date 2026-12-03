/// T4（审计 c06）：页内指纹命中按页合批事务——连续流早提交与取消安全点保持。
/// 事务数用 sqlite3 commit hook 真观测；不依赖实现内部计数。
library;

import 'dart:io';

import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/photo_meta_dao.dart';
import 'package:juyue_album/data/media/media_scanner.dart';
import 'package:juyue_album/data/media/preprocessor.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:photo_manager/photo_manager.dart';

class _Asset extends AssetEntity {
  _Asset(String id)
      : super(
            id: id,
            typeInt: 1,
            width: 10,
            height: 10,
            modifiedDateSecond: 1700000000);

  @override
  Future<int> get fileSize async => 1000;
}

class _Pre extends Preprocessor {
  _Pre(PhotoMetaDao dao, this.thumbs, {this.failIds = const {}})
      : super(dao: dao, thumbsDir: thumbs);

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

({AppDatabase db, _Pre pre, Directory thumbs, MediaScanner scanner}) _fixture(
  List<AssetEntity> assets, {
  Set<String> failIds = const {},
}) {
  final tmp = Directory.systemTemp.createTempSync('scan_batch_commit_test');
  final db = AppDatabase.openAt(File('${tmp.path}/album.db'));
  final thumbs = Directory('${tmp.path}/thumbs')..createSync();
  final pre = _Pre(db.photoMeta, thumbs, failIds: failIds);
  final scanner = _Scanner(db, pre, assets);
  addTearDown(() {
    db.close();
    tmp.deleteSync(recursive: true);
  });
  return (db: db, pre: pre, thumbs: thumbs, scanner: scanner);
}

Future<int> _commitsDuring(
    AppDatabase db, Future<void> Function() body, List<int> sink) async {
  final sub = db.db.commits.listen((_) => sink[0]++);
  try {
    await body();
    // commit hook 异步投递：让出一个事件循环窗口再计数（sqlite3 包契约）。
    await Future<void>.delayed(const Duration(milliseconds: 20));
  } finally {
    await sub.cancel();
  }
  return sink[0];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('① 一页 N 张指纹命中→仅 1 个事务，onCommittedIds 页尾恰 N', () async {
    final assets = List.generate(5, (i) => _Asset('p$i'));
    final f = _fixture(assets);
    await f.scanner.fullScan();
    final commits = <int>[0];
    final committed = <String>[];
    f.scanner.onCommittedIds = committed.addAll;

    final n = await _commitsDuring(f.db, () async {
      final r = await f.scanner.fullScan();
      expect(r.unchanged, 5);
    }, commits);

    expect(n, 1, reason: '页内指纹命中应合批为一个事务');
    expect(committed, unorderedEquals(assets.map((a) => a.id)),
        reason: 'id 在页尾批量入队，顺序无契约但成员完整');
    final fps = f.db.photoMeta.loadScanFingerprints(assets.map((a) => a.id));
    expect(fps.length, 5, reason: '合批不得漏写指纹');
  });

  test('② 真新照片仍逐张早提交；同页命中合批落页尾', () async {
    final assets = List.generate(4, (i) => _Asset('p$i'));
    final f = _fixture(assets);
    await f.scanner.fullScan();
    File('${f.thumbs.path}/p0.jpg').deleteSync();
    File('${f.thumbs.path}/p1.jpg').deleteSync();
    final commits = <int>[0];
    final batches = <List<String>>[];
    f.scanner.onCommittedIds = (ids) => batches.add(List.unmodifiable(ids));

    final n = await _commitsDuring(f.db, () async {
      final r = await f.scanner.fullScan();
      expect(r.unchanged, 2);
      expect(r.processed, 2);
    }, commits);

    expect(n, 3, reason: '两张新照片各一事务 + 页内命中一个事务');
    expect(batches.where((b) => b.length == 1).expand((b) => b),
        unorderedEquals(['p0', 'p1']),
        reason: '新照片仍逐张早提交');
    expect(batches.where((b) => b.length == 2).single,
        unorderedEquals(['p2', 'p3']),
        reason: '指纹命中合批在页尾一次入队');
  });

  test('③ 页中途取消丢弃整页命中批，不写半批且不做缺席软删', () async {
    final assets = List.generate(101, (i) => _Asset('p$i'));
    final f = _fixture(assets);
    await f.scanner.fullScan();
    // 第二次扫描：第一页 100 张是命中；在 worker 分派第 51 张时取消，
    // 此时前 50 个命中只在内存缓冲里——页尾不得落这半批。
    var dispatched = 0;
    final commits = <int>[0];
    final batched = <String>[];
    f.scanner.onCommittedIds = batched.addAll;
    await _commitsDuring(f.db, () async {
      final result = await f.scanner.fullScan(isCancelled: () {
        dispatched++;
        return dispatched >= 51;
      });
      expect(result.cancelled, isTrue);
      expect(result.removed, 0, reason: '取消不做缺席软删');
      expect(result.unchanged, lessThan(100));
    }, commits);

    expect(commits[0], 0, reason: '取消页零提交');
    expect(batched, isEmpty, reason: '取消页不向外发布半个命中批');
    // 首扫已给 101 行全部落下指纹；取消页即使有 50 个内存命中也不得
    // 产生任何新写——以 sha 不变作为「fp 未覆写」的等价锚（写同值也无害，
    // 但这里断言的是零事务+零入队，上面两条已经锁死）。
    final fps = f.db.photoMeta.loadScanFingerprints(assets.map((a) => a.id));
    expect(fps.length, 101, reason: '首扫指纹全部保留，取消页零新增');
  });

  test('④ syncAssetsByIds 仍逐张落库且计数不变', () async {
    final f = _fixture(const <AssetEntity>[]);
    // AssetEntity.fromId 在无平台通道时返 null（既有语义）；只锁 API 可调用
    // 与返回 0，不伪造平台行为。
    final n = await f.scanner.syncAssetsByIds(const ['missing']);
    expect(n, 0);
  });
}
