import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/face_dao.dart' show PersonRow;
import 'package:juyue_album/core/db/ocr_meta_dao.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/agent/agent_tools.dart';
import 'package:juyue_album/features/agent/tool_impl_query.dart';

import 'tool_query_test_helpers.dart' as h;

void main() {
  late AppDatabase db;
  late Directory tmp;
  late ToolDeps deps;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('tool_query_test');
    db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    deps = ToolDeps(db: db, search: h.noSearch());
    void add(String id, MediaModality mod, DateTime t,
            {String? dir, double? lat, String? fileName}) =>
        db.photoMeta.upsert(PhotoMeta(
            id: id,
            path: '/tmp/$id.jpg',
            sha256: 's-$id',
            modality: mod,
            timeSource: TimeSource.exif,
            exifTime: t,
            dirName: dir,
            gpsLat: lat,
            fileName: fileName));
    add('p1', MediaModality.photo, DateTime(2026, 7, 16, 10), lat: 39.9);
    add('p2', MediaModality.photo, DateTime(2026, 7, 16, 18), dir: 'Camera');
    add('p3', MediaModality.screenshot, DateTime(2026, 7, 20));
    db.db.execute(
        "INSERT INTO cluster (cluster_id, name, size, centroid, named, created_at) "
        "VALUES ('c1', NULL, 2, X'', 0, 0)");
    db.db.execute(
        "INSERT INTO photo_cluster (photo_id, cluster_id, dist) VALUES ('p1','c1',0.1)");
    db.db.execute(
        "INSERT INTO photo_cluster (photo_id, cluster_id, dist) VALUES ('p2','c1',0.2)");
  });

  tearDown(() {
    db.close();
    tmp.deleteSync(recursive: true);
  });

  test('按日期窗过滤（含起止当天）', () async {
    final out = await queryPhotos(
        {'time_start': '2026-07-16', 'time_end': '2026-07-16'}, deps);
    expect(out.text, contains('p1'));
    expect(out.text, contains('p2'));
    expect(out.text, isNot(contains('p3')));
  });

  test('按域过滤', () async {
    final out = await queryPhotos({'domain': 'screenshot'}, deps);
    expect(out.text, contains('p3'));
    expect(out.text, isNot(contains('p1')));
  });

  test('tag 过滤走 user_tag', () async {
    db.userAlbum.addTags(['p1'], ['青岛']);
    final out = await queryPhotos({'tag': '青岛'}, deps);
    expect(out.text, contains('p1'));
    expect(out.text, isNot(contains('p2')));
  });

  test('cluster_id 过滤', () async {
    final out = await queryPhotos({'cluster_id': 'c1'}, deps);
    expect(out.text, contains('p1'));
    expect(out.text, contains('p2'));
    expect(out.text, isNot(contains('p3')));
  });

  test('limit 截断注明总数', () async {
    final out = await queryPhotos({'limit': 1}, deps);
    expect(out.text, contains('共 3'));
    expect(out.text, contains('显示前 1'));
  });

  test('library_overview 汇总', () async {
    final out = await libraryOverview(const {}, deps);
    expect(out.text, contains('照片 2'));
    expect(out.text, contains('截图 1'));
    expect(out.text, contains('簇 1'));
    expect(out.text, contains('散图 1'));
    expect(out.text, contains('其中多张分类 1 个、单张待归类 0 个'));
    expect(out.text, contains('已合并重复 0 条（含已清理的历史记录）'));
  });

  test('B1-4：library_overview 多张/单张按活成员计数 + 历史合并括注', () async {
    // 新增 c2 仅 1 个活成员 → K=1（c1 两成员）、S=1；软删 c2 成员后 S=0。
    db.db.execute(
        "INSERT INTO cluster (cluster_id, name, size, centroid, named, created_at) "
        "VALUES ('c2', '单人簇', 1, X'', 1, 0)");
    db.db.execute(
        "INSERT INTO photo_cluster (photo_id, cluster_id, dist) VALUES ('p3','c2',0.1)");
    db.db.execute(
        "INSERT INTO dedup_merge(member_id, keep_id, stage, created_at) "
        "VALUES ('p3','p1','s1',0)");
    final out = await libraryOverview(const {}, deps);
    expect(out.text, contains('簇 2 个（其中多张分类 1 个、单张待归类 1 个；已命名 1）'));
    expect(out.text, contains('已合并重复 1 条（含已清理的历史记录）'));
    db.photoMeta.markDeleted(['p3']);
    final after = await libraryOverview(const {}, deps);
    expect(after.text, contains('簇 1 个（其中多张分类 1 个、单张待归类 0 个；已命名 0）'));
    expect(after.text, contains('已合并重复 1 条（含已清理的历史记录）'));
  });

  test('行格式人性化：中文媒介/来源标签 + 未命名簇带 id', () async {
    final out = await queryPhotos(const {}, deps);
    // p1/p2：photo + 默认来源 saved（在簇 c1，未命名）；p3：screenshot 散图
    expect(out.text, contains('照片 | 保存图'));
    expect(out.text, contains('截图 | 保存图'));
    expect(out.text, contains('未命名簇(c1)'));
    expect(out.text, contains('散图'));
    // 旧机器词不再出现
    expect(out.text, isNot(contains('未名簇')));
    expect(out.text, isNot(contains('camera')));
    expect(out.text, isNot(contains('saved')));
  });

  test('_lines 簇列带 cid（rename 寻址锚点，守则7）', () async {
    // 给 c1 起名 → 验证命名簇也带 (cid)
    db.db.execute("UPDATE cluster SET named=1, name='测试簇' WHERE cluster_id='c1'");
    final out = await queryPhotos(const {}, deps);
    // 命名簇：簇名(cid)
    expect(out.text, contains('测试簇(c1)'));
    // 散图不变
    expect(out.text, contains('散图'));
  });

  test('query schema 无具体 id 示例（幻觉诱饵，2026-10-05 真机错改簇事故）', () {
    for (final t in queryAndOverviewTools) {
      expect(t.parameters.toString(), isNot(contains('c0030')));
    }
    // cluster_id 描述改为「取自工具结果」引流
    final q = queryAndOverviewTools.firstWhere((t) => t.name == 'query_photos');
    expect(q.parameters.toString(), contains('取自工具结果'));
  });

  test('B1-8：parseDate 放宽——不补零/斜线/点号/紧凑/时间后缀均认，历法错位仍 null', () {
    const accepted = [
      '2026-5-3', '2026/05/03', '2026.5.3', '20260503',
      '2026-05-03T00:00:00Z', '2026-05-03 08:00', ' 2026-5-3 ',
    ];
    for (final raw in accepted) {
      final d = parseDate(raw);
      expect(d, DateTime(2026, 5, 3), reason: '应认出：$raw');
    }
    const rejected = [
      '2026-02-30', '2026-05', '05-03', '去年', '2026-05/03', '',
    ];
    for (final raw in rejected) {
      expect(parseDate(raw), isNull, reason: '应认不出：$raw');
    }
  });

  test('非法日期不被静默规整：02-30 视为无该过滤（A7）', () async {
    db.photoMeta.upsert(PhotoMeta(
        id: 'pd1',
        path: '/tmp/pd1.jpg',
        sha256: 's-pd1',
        modality: MediaModality.photo,
        timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 1, 5)));
    final out = await queryPhotos({'time_start': '2026-02-30'}, deps);
    // 修复前：02-30 被 DateTime 规整成 3 月初 → pd1(1 月) 被悄悄排除
    expect(out.text, contains('pd1'));
    // 对照：合法日期边界正常过滤（判别式）
    final out2 = await queryPhotos({'time_start': '2026-02-28'}, deps);
    expect(out2.text, isNot(contains('pd1')));
    expect(out.dateFilterDropped, isTrue);
    expect(out2.dateFilterDropped, isFalse);
  });

  test('event_key 过滤走点查（A14③/T17）', () async {
    db.db.execute(
        "INSERT INTO event (event_key, cluster_id, name, category, n, start_t, end_t, span_h) "
        "VALUES ('e1', 'c1', '海边行', 'daily', 2, 0, 0, 1.0)");
    db.db.execute(
        "INSERT INTO photo_event (photo_id, event_key, time_src) "
        "VALUES ('p1','e1','exif')");
    final out = await queryPhotos({'event_key': 'e1'}, deps);
    expect(out.text, contains('p1'));
    expect(out.text, isNot(contains('p2')));
  });

  test('existingIds 批量存在性点查（A14②/T18）', () {
    expect(db.photoMeta.existingIds(['p1', 'p2', 'ghost']), {'p1', 'p2'});
    expect(db.photoMeta.existingIds(const []), isEmpty);
    db.photoMeta.markDeleted(['p1']);
    expect(db.photoMeta.existingIds(['p1', 'p2']), {'p2'}); // 软删=不存在（listAll 口径）
  });

  test('query_photos/library_overview description 含计数引流', () {
    final q = queryAndOverviewTools.firstWhere((d) => d.name == 'query_photos');
    final lo = queryAndOverviewTools.firstWhere((d) => d.name == 'library_overview');
    expect(q.description, contains('计数'));
    expect(lo.description, contains('计数'));
  });

  test('file_name 包含匹配（不区分大小写、含扩展名）', () async {
    db.photoMeta.upsert(PhotoMeta(
        id: 'fn1',
        path: '/tmp/fn1.jpg',
        sha256: 's-fn1',
        modality: MediaModality.photo,
        timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 7, 16, 10),
        fileName: 'IMG_20240716_101.jpg'));
    db.photoMeta.upsert(PhotoMeta(
        id: 'fn2',
        path: '/tmp/fn2.jpg',
        sha256: 's-fn2',
        modality: MediaModality.photo,
        timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 7, 16, 18),
        fileName: 'invoice_2024.PDF'));
    db.photoMeta.upsert(PhotoMeta(
        id: 'fn3',
        path: '/tmp/fn3.jpg',
        sha256: 's-fn3',
        modality: MediaModality.screenshot,
        timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 7, 20))); // fileName=null
    db.photoMeta.upsert(PhotoMeta(
        id: 'fn4',
        path: '/tmp/fn4.jpg',
        sha256: 's-fn4',
        modality: MediaModality.screenshot,
        timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 7, 21),
        fileName: 'note.txt'));
    final r1 = await queryPhotos({'file_name': 'img_2024'}, deps);
    expect(r1.text, contains('IMG_20240716_101.jpg'));
    expect(r1.text, isNot(contains('invoice')));
    final r2 = await queryPhotos({'file_name': '.pdf'}, deps);
    expect(r2.text, contains('invoice_2024.PDF'));
    expect(r2.text, isNot(contains('note.txt')));
    final r3 = await queryPhotos({'file_name': 'invoice'}, deps);
    expect(r3.text, isNot(contains('fn3'))); // fileName=null 不匹配
  });

  test('#83：未带 file_name 过滤时结果不回传文件名（数据最小化）', () async {
    db.photoMeta.upsert(PhotoMeta(
        id: 'fn7',
        path: '/tmp/fn7.jpg',
        sha256: 's-fn7',
        modality: MediaModality.photo,
        timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 7, 16, 10),
        fileName: 'secret_name_2024.jpg'));
    // 无 file_name 过滤的普通查询：存储文件名不出工具结果（结果照常按 id 行返回）
    final r = await queryPhotos({'domain': 'photo'}, deps);
    expect(r.text, contains('fn7'));
    expect(r.text, isNot(contains('secret_name_2024')),
        reason: '未按文件名查询时，设备侧文件名不得出口（#83）');
    // 带 file_name 过滤：回显合法（查询条件本身就是该文件名）
    final r2 = await queryPhotos({'file_name': 'secret'}, deps);
    expect(r2.text, contains('secret_name_2024.jpg'));
  });

  test('file_name 与其它过滤参数可组合', () async {
    db.photoMeta.upsert(PhotoMeta(
        id: 'fn5',
        path: '/tmp/fn5.jpg',
        sha256: 's-fn5',
        modality: MediaModality.photo,
        timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 7, 16, 10),
        fileName: 'IMG_001.jpg',
        dirName: 'Camera'));
    db.photoMeta.upsert(PhotoMeta(
        id: 'fn6',
        path: '/tmp/fn6.jpg',
        sha256: 's-fn6',
        modality: MediaModality.photo,
        timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 7, 16, 18),
        fileName: 'IMG_002.jpg',
        dirName: 'Pictures'));
    final r = await queryPhotos({'file_name': 'img_', 'dir_name': 'Camera'}, deps);
    expect(r.text, contains('IMG_001'));
    expect(r.text, isNot(contains('IMG_002')));
  });

  test('无法识别的日期参数提示未按日期过滤（A5；#71 只报字段名不回显原值）', () async {
    // setUp 已种 p1/p2/p3 三张
    final out = await queryPhotos({'time_start': '2026-02-30'}, deps);
    // 日期非法→过滤不生效，全部照片仍返回
    expect(out.text, contains('未按日期过滤'));
    // #71：原值是注入面，回显只到字段名
    expect(out.text, contains('time_start'));
    expect(out.text, isNot(contains('"2026-02-30"')));
    expect(out.text, contains('p1'));
    expect(out.text, contains('p2'));
    expect(out.text, contains('p3'));
    expect(out.dateFilterDropped, isTrue);
  });

  test('文档域候选内联 OCR 全文（2026-11-17 从源数据治漏看）', () async {
    // 种 6 张文档照片，分 3 簇（含误导簇名），带 OCR
    db.photoMeta.upsert(PhotoMeta(
        id: 'doc1', path: '/tmp/doc1.jpg', sha256: 's-doc1',
        modality: MediaModality.document, timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 11, 16, 13, 2)));
    db.photoMeta.upsert(PhotoMeta(
        id: 'doc2', path: '/tmp/doc2.jpg', sha256: 's-doc2',
        modality: MediaModality.document, timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 11, 16, 13, 3)));
    db.photoMeta.upsert(PhotoMeta(
        id: 'doc3', path: '/tmp/doc3.jpg', sha256: 's-doc3',
        modality: MediaModality.document, timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 11, 16, 13, 4)));
    db.photoMeta.upsert(PhotoMeta(
        id: 'doc4', path: '/tmp/doc4.jpg', sha256: 's-doc4',
        modality: MediaModality.document, timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 11, 16, 13, 5)));
    db.photoMeta.upsert(PhotoMeta(
        id: 'doc5', path: '/tmp/doc5.jpg', sha256: 's-doc5',
        modality: MediaModality.document, timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 11, 16, 13, 6)));
    db.photoMeta.upsert(PhotoMeta(
        id: 'doc6', path: '/tmp/doc6.jpg', sha256: 's-doc6',
        modality: MediaModality.document, timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 11, 16, 13, 7)));
    // 3 簇：cA/cB 误导名，cC 正常
    db.db.execute("INSERT INTO cluster (cluster_id, name, size, centroid, named, created_at) "
        "VALUES ('cA', 'WPS英语单词文档', 2, X'', 1, 0)");
    db.db.execute("INSERT INTO cluster (cluster_id, name, size, centroid, named, created_at) "
        "VALUES ('cB', '校园消防隐患汇总', 2, X'', 1, 0)");
    db.db.execute("INSERT INTO cluster (cluster_id, name, size, centroid, named, created_at) "
        "VALUES ('cC', '租房合同', 2, X'', 1, 0)");
    db.db.execute("INSERT INTO photo_cluster (photo_id, cluster_id, dist) VALUES ('doc1','cA',0.1)");
    db.db.execute("INSERT INTO photo_cluster (photo_id, cluster_id, dist) VALUES ('doc2','cA',0.2)");
    db.db.execute("INSERT INTO photo_cluster (photo_id, cluster_id, dist) VALUES ('doc3','cB',0.1)");
    db.db.execute("INSERT INTO photo_cluster (photo_id, cluster_id, dist) VALUES ('doc4','cB',0.2)");
    db.db.execute("INSERT INTO photo_cluster (photo_id, cluster_id, dist) VALUES ('doc5','cC',0.1)");
    db.db.execute("INSERT INTO photo_cluster (photo_id, cluster_id, dist) VALUES ('doc6','cC',0.2)");
    // OCR 全文
    db.ocrMeta.upsert(OcrRow(photoId: 'doc1', text: '第一份词汇文档前半屏内容', density: 0.5, nBlocks: 3, status: 'done', source: 'test'));
    db.ocrMeta.upsert(OcrRow(photoId: 'doc2', text: '第二份词汇文档后半屏内容', density: 0.5, nBlocks: 3, status: 'done', source: 'test'));
    db.ocrMeta.upsert(OcrRow(photoId: 'doc3', text: '第三份消防安全文档', density: 0.5, nBlocks: 2, status: 'done', source: 'test'));
    db.ocrMeta.upsert(OcrRow(photoId: 'doc4', text: '第四份消防安全文档', density: 0.5, nBlocks: 2, status: 'done', source: 'test'));
    db.ocrMeta.upsert(OcrRow(photoId: 'doc5', text: '租房合同第十条争议解决条款', density: 0.8, nBlocks: 5, status: 'done', source: 'test'));
    db.ocrMeta.upsert(OcrRow(photoId: 'doc6', text: '租房合同签字页', density: 0.6, nBlocks: 4, status: 'done', source: 'test'));

    final out = await queryPhotos({'domain': 'document'}, deps);
    // 6 张文档照片的 OCR 全文全部内联
    expect(out.text, contains('第一份词汇文档前半屏内容'));
    expect(out.text, contains('第二份词汇文档后半屏内容'));
    expect(out.text, contains('第三份消防安全文档'));
    expect(out.text, contains('第四份消防安全文档'));
    expect(out.text, contains('租房合同第十条争议解决条款'));
    expect(out.text, contains('租房合同签字页'));
    // 每张照片有 OCR 分隔行
    expect(out.text, contains('--- doc1 OCR ---'));
    expect(out.text, contains('--- doc2 OCR ---'));
    expect(out.text, contains('--- doc3 OCR ---'));
    expect(out.text, contains('--- doc4 OCR ---'));
    expect(out.text, contains('--- doc5 OCR ---'));
    expect(out.text, contains('--- doc6 OCR ---'));
    // 元数据清单已砍
    expect(out.text, isNot(contains('候选元数据')));
  });

  test('文档域 OCR 内联预算上限 6000 字符（2026-11-30）', () async {
    // 种 3 张文档照片，OCR 文本长度分别为 5000/5000/500 字符
    // 第一条内联后，第二条超过剩余预算被拒绝，第三条仍可内联
    db.photoMeta.upsert(PhotoMeta(
        id: 'big1', path: '/tmp/big1.jpg', sha256: 's-big1',
        modality: MediaModality.document, timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 11, 16, 13, 4)));
    db.photoMeta.upsert(PhotoMeta(
        id: 'big2', path: '/tmp/big2.jpg', sha256: 's-big2',
        modality: MediaModality.document, timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 11, 16, 13, 3)));
    db.photoMeta.upsert(PhotoMeta(
        id: 'small', path: '/tmp/small.jpg', sha256: 's-small',
        modality: MediaModality.document, timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 11, 16, 13, 2)));
    final bigText1 = 'A' * 5000;
    final bigText2 = 'B' * 5000;
    final smallText = 'C' * 500;
    db.ocrMeta.upsert(OcrRow(photoId: 'big1', text: bigText1, density: 0.5, nBlocks: 10, status: 'done', source: 'test'));
    db.ocrMeta.upsert(OcrRow(photoId: 'big2', text: bigText2, density: 0.5, nBlocks: 10, status: 'done', source: 'test'));
    db.ocrMeta.upsert(OcrRow(photoId: 'small', text: smallText, density: 0.5, nBlocks: 5, status: 'done', source: 'test'));

    final out = await queryPhotos({'domain': 'document'}, deps);
    // 第一张大文本内联
    expect(out.text, contains('--- big1 OCR ---'));
    expect(out.text, contains(bigText1));
    // 第二张大文本超过剩余预算，降级为字数提示
    expect(out.text, isNot(contains('--- big2 OCR ---')));
    expect(out.text, contains('big2 ocr:5000字（get_photo_details 读全文）'));
    // 第三张小文本仍可内联（在剩余预算内）
    expect(out.text, contains('--- small OCR ---'));
    expect(out.text, contains(smallText));
  });

  test('非文档域不内联 OCR（2026-11-17）', () async {
    // setUp 已种 p1/p2（photo）+ p3（screenshot）
    db.ocrMeta.upsert(OcrRow(photoId: 'p1', text: '照片 OCR 文本', density: 0.3, nBlocks: 2, status: 'done', source: 'test'));
    db.ocrMeta.upsert(OcrRow(photoId: 'p3', text: '截图 OCR 文本', density: 0.4, nBlocks: 3, status: 'done', source: 'test'));

    final outPhoto = await queryPhotos({'domain': 'photo'}, deps);
    // photo 域：不内联 OCR
    expect(outPhoto.text, isNot(contains('--- p1 OCR ---')));
    expect(outPhoto.text, isNot(contains('照片 OCR 文本')));

    final outScreenshot = await queryPhotos({'domain': 'screenshot'}, deps);
    // screenshot 域：不内联 OCR
    expect(outScreenshot.text, isNot(contains('--- p3 OCR ---')));
    expect(outScreenshot.text, isNot(contains('截图 OCR 文本')));
  });

  test('文档域 OCR 未完成时标注（2026-11-17）', () async {
    db.photoMeta.upsert(PhotoMeta(
        id: 'pending_doc', path: '/tmp/pending_doc.jpg', sha256: 's-pending',
        modality: MediaModality.document, timeSource: TimeSource.exif,
        exifTime: DateTime(2026, 11, 16, 13, 2)));
    db.ocrMeta.upsert(OcrRow(photoId: 'pending_doc', text: '', density: 0, nBlocks: 0, status: 'pending', source: 'test'));

    final out = await queryPhotos({'domain': 'document'}, deps);
    expect(out.text, contains('pending_doc ocr:未完成'));
    expect(out.text, isNot(contains('--- pending_doc OCR ---')));
  });

  // T4：参数时间窗回显作为决策点
  test('T4：query_photos 参数窗回显——有效日期显示过滤窗', () async {
    final out = await queryPhotos(
        {'time_start': '2026-07-16', 'time_end': '2026-07-16'}, deps);
    // 回显行在结果头部，用「过滤窗」措辞（非「照片日期」）
    expect(out.text.split('\n').first, contains('本次过滤窗：2026-07-16~2026-07-16（含当天）'));
    expect(out.text, isNot(contains('照片日期')));
  });

  test('T4：query_photos 单边 start 回显——止端为…', () async {
    final out = await queryPhotos({'time_start': '2026-07-16'}, deps);
    expect(out.text.split('\n').first, contains('本次过滤窗：2026-07-16~…（含当天）'));
  });

  test('T4：query_photos 单边 end 回显——起端为…', () async {
    final out = await queryPhotos({'time_end': '2026-07-20'}, deps);
    expect(out.text.split('\n').first, contains('本次过滤窗：…~2026-07-20（含当天）'));
  });

  test('T4：query_photos 畸形日期无回显行——droppedDates 单独报', () async {
    final out = await queryPhotos({'time_start': '2026-02-30'}, deps);
    // 畸形日期：无过滤窗回显行（避免与 droppedDates 重复报错）
    expect(out.text, isNot(contains('本次过滤窗')));
    // droppedDates 仍按 #71 报告
    expect(out.text, contains('注意：日期参数 time_start 无法识别'));
    expect(out.dateFilterDropped, isTrue);
  });

  test('T4：query_photos 无时间参数无回显行', () async {
    final out = await queryPhotos({'domain': 'photo'}, deps);
    expect(out.text, isNot(contains('本次过滤窗')));
  });
  test('B1-8：不补零日期生效，过滤窗回显规整为 YYYY-MM-DD', () async {
    final out = await queryPhotos({'time_start': '2026-5-3'}, deps);
    expect(out.text, contains('本次过滤窗：2026-05-03~'));
    expect(out.dateFilterDropped, isFalse);
  });

  test('B1-8：只认出一个边界——上界生效、下界丢弃仍带标记', () async {
    final out = await queryPhotos(
        {'time_start': '2026-02-30', 'time_end': '2026-12-31'}, deps);
    expect(out.text.split('\n').first,
        contains('本次过滤窗：…~2026-12-31（含当天）'));
    expect(out.text, contains('time_start'));
    expect(out.text, isNot(contains('2026-02-30')));
    expect(out.dateFilterDropped, isTrue);
  });

  test('B1-8：人物重名提前返回也带日期丢弃标记', () async {
    db.faceDao.insertPerson(PersonRow(
        id: 'p0001', name: '同名', centroid: Float32List(512), size: 1));
    db.faceDao.insertPerson(PersonRow(
        id: 'p0002', name: '同名', centroid: Float32List(512), size: 1));
    db.faceDao.insertFaces([h.makeFace('f1', 'p1', 'p0001')], photoId: 'p1');
    db.faceDao.insertFaces([h.makeFace('f2', 'p2', 'p0002')], photoId: 'p2');
    final out = await queryPhotos(
        {'person': '同名', 'time_start': '2026-02-30'}, deps);
    expect(out.text, contains('匹配到 2 位'));
    expect(out.dateFilterDropped, isTrue);
  });

  test('B1-8：人物没找到提前返回也带日期丢弃标记', () async {
    final out = await queryPhotos(
        {'person': '不存在的人', 'time_end': '2026-02-30'}, deps);
    expect(out.text, contains('没找到人物'));
    expect(out.dateFilterDropped, isTrue);
  });

  test('query_photos 的 person 参数说明用「人物2」，不出现 p0002 编号示例', () {
    final def = queryAndOverviewTools.firstWhere((t) => t.name == 'query_photos');
    final properties = (def.parameters['properties'] as Map).cast<String, Object?>();
    final person = (properties['person'] as Map).cast<String, Object?>();
    final description = person['description'] as String;
    expect(description, contains('人物2'));
    expect(description, contains('list_people 里的称呼'));
    expect(description, isNot(matches(RegExp(r'p\d{4}'))));
  });

  test('B1-2：零命中分清库空/在跑/真没有三态文案', () async {
    final emptyDb = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}empty.db'));
    addTearDown(emptyDb.close);
    final emptyDeps = ToolDeps(db: emptyDb, search: h.noSearch());
    final emptyOut = await queryPhotos({'domain': 'photo'}, emptyDeps);
    expect(emptyOut.text, '库内还没有照片，请先到相册页扫描入库或等待扫描完成。');
    expect(emptyOut.candidateIds, isEmpty);

    final busyDeps = ToolDeps(db: db, search: h.noSearch())
      ..libraryState = const LibraryStateFact(
          readiness: LibraryReadiness.ingesting, livePhotos: 3);
    final busyOut = await queryPhotos({'tag': '不存在的用户标签'}, busyDeps);
    expect(busyOut.text, contains('库内还在入库/识别，当前只查到已落库的照片（3 张）；可稍后再问。'));

    final noneOut = await queryPhotos({'tag': '不存在的用户标签'}, deps);
    expect(noneOut.text, contains('命中 0 张（可放宽条件重试）'));
    expect(noneOut.text, isNot(contains('库内还没有照片')));
    expect(noneOut.text, isNot(contains('入库/识别')));
  });

  test('B3-9：命中数恰好等于 limit 仍报本次已展示数，零命中不加', () async {
    final exact = await queryPhotos({'limit': 3}, deps);
    expect(exact.text, contains('（本次已展示 3 张）'));
    expect(exact.text, isNot(contains('显示前 3')),
        reason: '恰好上限时不该出截断披露');

    final limited = await queryPhotos({'limit': 2}, deps);
    expect(limited.text, contains('（本次已展示 2 张）'));
    expect(limited.text, contains('显示前 2'));

    db.photoMeta.upsert(PhotoMeta(
        id: 'future', path: '/tmp/future.jpg', sha256: 's-future',
        modality: MediaModality.photo, timeSource: TimeSource.exif,
        exifTime: DateTime(2099, 1, 1)));
    final zero = await queryPhotos(
        {'time_start': '2000-01-01', 'time_end': '2000-01-02'}, deps);
    expect(zero.text, isNot(contains('本次已展示')));
  });

}
