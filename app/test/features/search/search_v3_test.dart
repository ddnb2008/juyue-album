/// 检索链 v3 单测（图折叠版，2026-09-04 修订）。
/// 折叠单位 = B9 dedup_merge 最终组（cos≥0.95 语义组 ∪ dHash≤8 像素组，
/// s2 覆盖 s1）：窗验只送组 keep，命中整组展开（界面完整）。
/// 覆盖：单元折叠（组/单图/OCR 补充）、doc_mode 重排、窗验循环
/// （全中扩窗/非全中停/否停/首窗失败降级）、展开分=unit_cos、
/// 预算只计 judge 图。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:juyue_album/core/config/app_config.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/dedup_merge_dao.dart';
import 'package:juyue_album/core/db/ocr_meta_dao.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/data/embedding/embedding_client.dart';
import 'package:juyue_album/data/llm/no_result_judge.dart';
import 'package:juyue_album/features/search/search_service.dart';
import 'package:juyue_album/features/search/time_query.dart' show TimeWindow;
import 'package:juyue_album/features/agent/agent_tools.dart';
import 'package:juyue_album/features/agent/tool_impl_search.dart' show searchPhotos;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  late File tmp;
  late Directory thumbDir;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    tmp = File(
        '${Directory.systemTemp.path}/v3g_${DateTime.now().microsecondsSinceEpoch}.db');
    db = AppDatabase.openAt(tmp);
    thumbDir = await Directory.systemTemp.createTemp('thumbs_v3g');
  });

  tearDown(() {
    db.close();
    if (tmp.existsSync()) tmp.deleteSync();
    thumbDir.deleteSync(recursive: true);
  });

  /// 语料：组 g1(a1,a2,a3 近同向)、组 g2(b1,b2)、独立 s1/s2/s3。
  /// 组内互相 cos≥0.95（B9 语义组判据），组间近正交。
  void seedCorpus() {
    final vecs = <String, List<double>>{
      'a1': [1.0, 0.05, 0.02, 0.02, 0.02],
      'a2': [0.99, 0.05, 0.02, 0.02, 0.02],
      'a3': [0.98, 0.06, 0.02, 0.02, 0.02],
      'b1': [0.02, 0.02, 1.0, 0.02, 0.02],
      'b2': [0.02, 0.02, 0.99, 0.02, 0.02],
      's1': [0.02, 0.02, 0.02, 1.0, 0.02],
      's2': [0.02, 0.02, 0.02, 0.02, 1.0],
      's3': [0.02, 0.02, 0.02, 0.02, 0.02, 1.0],
    };
    vecs.forEach((id, comps) {
      final v = Float32List(AppConfig.embeddingDim);
      for (var k = 0; k < comps.length; k++) {
        v[k] = comps[k];
      }
      db.visualVec.upsert(id, v);
      final f = File('${thumbDir.path}/$id.jpg');
      f.writeAsBytesSync(List.filled(8, id.hashCode % 256));
      db.photoMeta.upsert(PhotoMeta(
        id: id,
        path: '/x/$id.jpg',
        sha256: 'sha_$id',
        thumbPath: f.path,
        timeSource: TimeSource.none,
        modality: MediaModality.photo,
        createdAt: DateTime.now(),
      ));
    });
  }

  /// B9 最终折叠视图：a2/a3→a1（s2），b2→b1（s1）。
  /// sim 用 s2 落库（s2 视图包含 s1 口径）。
  void seedMerges() {
    db.dedupMerge.replaceAll([
      const MergeGroup(memberId: 'a2', keepId: 'a1', stage: 's2'),
      const MergeGroup(memberId: 'a3', keepId: 'a1', stage: 's2'),
      const MergeGroup(memberId: 'b2', keepId: 'b1', stage: 's1'),
    ]);
  }

  group('v3 图折叠端到端（fake judge）', () {
    test('#355：形式类 query 的 OCR 喂入只含候选键，不回传全库映射', () async {
      seedCorpus();
      seedMerges();
      // 无向量但带 OCR 的照片：全库地图口径下必被混入，候选键口径必须缺席。
      db.ocrMeta.upsert(const OcrRow(
        photoId: 'noimg',
        text: '非候选照片的 OCR 文本——不应跨出模块边界',
        density: 0.1,
        nBlocks: 2,
        status: 'done',
        source: 'mlkit',
      ));
      // 候选照片的 OCR（窗内两单元 a1/b1 的 keep）
      db.ocrMeta.upsert(const OcrRow(
        photoId: 'a1',
        text: '候选照片 a1 的 OCR 文本',
        density: 0.1,
        nBlocks: 2,
        status: 'done',
        source: 'mlkit',
      ));
      db.ocrMeta.upsert(const OcrRow(
        photoId: 'b1',
        text: '候选照片 b1 的 OCR 文本',
        density: 0.1,
        nBlocks: 2,
        status: 'done',
        source: 'mlkit',
      ));
      final seen = <Map<String, String>>[];
      final svc = SearchService(
        db: db,
        embedder: _FakeEmbedder(),
        judge: _RecordingByPidsJudge(seen),
        budget: ImageBudget(dailyLimit: 300),
      );
      final r = await svc.search('梗图', mode: 'v3');
      expect(r.verdict, 'ok');
      expect(seen, isNotEmpty, reason: '看图判必须被走到（formFeedQ 路径）');
      final keys = <String>{for (final m in seen) ...m.keys};
      expect(keys.contains('noimg'), isFalse,
          reason: '#355：OCR 喂入不得包含非候选照片（全库披露面）');
      expect(keys, isNotEmpty, reason: '候选 OCR 仍应喂入（形式类不筛长度）');
    });

    test('图折叠：8 图 5 单元，命中 g1 整组展开（含界面完整成员）', () async {
      seedCorpus();
      seedMerges();
      final j = _HitFirstUnitJudge();
      final svc = SearchService(
        db: db,
        embedder: _FakeEmbedder(),
        judge: j,
        budget: ImageBudget(dailyLimit: 300),
      );
      final r = await svc.search('猫', mode: 'v3');
      // 单元：a1(组 a1/a2/a3)、b1(组 b1/b2)、s1、s2、s3 → 5 单元
      expect(r.mode, 'v3');
      expect(r.verdict, 'ok');
      // 全中判官：5 单元全命中 → 全部展开（组员继承 keep 判定）
      final ids = r.items.map((i) => i.photoId).toSet();
      expect(ids, containsAll(['a1', 'a2', 'a3', 'b1', 'b2', 's1', 's2', 's3']));
      // 组成员 source=group
      expect(
          r.items
              .firstWhere((i) => i.photoId == 'a2')
              .source,
          'group');
      // 批 1：窗1 6 坑（5 单元全进）→ 5 图；#293：后处理 multiStrict
      // 对 kept[1:]（7 张）逐张 strict 复核送图同样计入 → 5+7=12
      expect(r.imagesSent, 12);
      // 组内成员分数 = unit_cos（同组同分）
      final g1a = r.items.firstWhere((i) => i.photoId == 'a1').score;
      final g1b = r.items.firstWhere((i) => i.photoId == 'a3').score;
      expect(g1a, g1b);
    });

    test('SO-dedupcap：25 成员组命中展开截断至 20，keep 头恒保留', () async {
      seedCorpus();
      // 大组：keep k1 + 24 组员（25 成员 > dedupGroupCap=20），全部近同向
      // （同组判据 cos≥0.95 由 dedup_merge 表直接落库，向量只需让 k1 进
      // graphK 召回队）。
      final bigIds = <String>['k1'];
      final vecs = <String, List<double>>{
        'k1': [1.0, 0.05, 0.02, 0.02, 0.02],
      };
      for (var i = 1; i <= 24; i++) {
        final id = 'm${i.toString().padLeft(2, '0')}';
        bigIds.add(id);
        vecs[id] = [1.0 - i * 0.001, 0.05, 0.02, 0.02, 0.02];
      }
      vecs.forEach((id, comps) {
        final v = Float32List(AppConfig.embeddingDim);
        for (var k = 0; k < comps.length; k++) {
          v[k] = comps[k];
        }
        db.visualVec.upsert(id, v);
        final f = File('${thumbDir.path}/$id.jpg');
        f.writeAsBytesSync(List.filled(8, id.hashCode % 256));
        db.photoMeta.upsert(PhotoMeta(
          id: id,
          path: '/x/$id.jpg',
          sha256: 'sha_$id',
          thumbPath: f.path,
          timeSource: TimeSource.none,
          modality: MediaModality.photo,
          createdAt: DateTime.now(),
        ));
      });
      db.dedupMerge.replaceAll([
        for (final m in bigIds.skip(1))
          MergeGroup(memberId: m, keepId: 'k1', stage: 's2'),
        const MergeGroup(memberId: 'a2', keepId: 'a1', stage: 's2'),
        const MergeGroup(memberId: 'a3', keepId: 'a1', stage: 's2'),
        const MergeGroup(memberId: 'b2', keepId: 'b1', stage: 's1'),
      ]);
      final svc = SearchService(
        db: db,
        embedder: _FakeEmbedder(),
        judge: _HitFirstUnitJudge(),
        budget: ImageBudget(dailyLimit: 300),
      );
      final r = await svc.search('猫', mode: 'v3');
      expect(r.verdict, 'ok');
      // 截断面：大组 25 成员 → 候选池恰好 dedupGroupCap=20。
      final itemIds = r.items.map((i) => i.photoId).toSet();
      final bigIn = itemIds.where(bigIds.toSet().contains).toSet();
      expect(bigIn.length, AppConfig.dedupGroupCap);
      // keep 头恒保留（2026-09-19 回归硬前提：截断不吞 keep）。
      expect(bigIn, contains('k1'));
      // 无组/小组场景零变化：a 组 3 成员（≤20）全数展开。
      expect(
          itemIds.where(const {'a1', 'a2', 'a3'}.contains).toSet().length, 3);
    });

    test('窗内部分命中：命中单元展开 + 未中单元剔除（v18 无非全中停）', () async {
      seedCorpus();
      seedMerges();
      // 5 单元一窗（6 坑全进）；窗判 yes[1,2,3,4]：前 4 单元命中，s3 剔。
      final j = _SeqJudgeV3(const [
        JudgeVerdict(answer: 'yes', hitIndexes: [1, 2, 3, 4]),
      ]);
      final svc = SearchService(
        db: db,
        embedder: _FakeEmbedder(),
        judge: j,
      );
      final r = await svc.search('猫', mode: 'v3');
      expect(r.imagesSent, 11); // 一窗 5 图 + #293 后处理 multiStrict 6 张复核
      final ids = r.items.map((i) => i.photoId).toSet();
      expect(ids, containsAll(['a1', 'a2', 'a3', 'b1', 'b2', 's1', 's2']));
      expect(ids.contains('s3'), isFalse); // 窗内第 5 位未命中被剔
      expect(r.items.firstWhere((i) => i.photoId == 's1').source, 'single');
    });

    test('首窗答否 → no_result', () async {
      seedCorpus();
      seedMerges();
      final svc = SearchService(
        db: db,
        embedder: _FakeEmbedder(),
        judge: _ConstJudge(const JudgeVerdict(answer: 'no'))
      );
      final r = await svc.search('猫', mode: 'v3');
      expect(r.verdict, 'no_result');
      expect(r.items, isEmpty);
      expect(r.imagesSent, 5); // v18 窗 6 坑：5 单元一窗全进
    });

    test('N7：空语料且预算耗尽返回 no_result，助手显示空态', () async {
      // 空库快退优先（B1-2），补一张合成活行使原「未找到相关照片」断言可达。
      db.photoMeta.upsert(PhotoMeta(
        id: 'n7keep', path: '/x/n7keep.jpg', sha256: 'sha_n7keep',
        timeSource: TimeSource.none, modality: MediaModality.photo,
        createdAt: DateTime.now(),
      ));
      final svc = SearchService(
        db: db,
        embedder: _FakeEmbedder(),
        budget: ImageBudget(dailyLimit: 0),
      );
      final result = await svc.search('测试检索', mode: 'v3');
      expect(result.items, isEmpty);
      expect(result.verdict, 'no_result');
      expect(result.degraded, isTrue);
      final outcome = await searchPhotos(
        {'query': '测试检索'},
        ToolDeps(db: db, search: _V3Search(svc)),
      );
      expect(outcome.text, '未找到相关照片');
      expect(outcome.showPhotoIds, isEmpty);
    });

    test('N7：判官故障有候选时明确返回 degraded', () async {
      seedCorpus();
      final svc = SearchService(
        db: db,
        embedder: _FakeEmbedder(),
        judge: _ConstJudge(const JudgeVerdict(answer: null)),
      );
      final result = await svc.search('测试检索', mode: 'v3');
      expect(result.items, isNotEmpty);
      expect(result.verdict, 'degraded');
      expect(result.degraded, isTrue);
      expect(result.tier, 'vector_only');
    });

    test('N7：预算降级有候选时不冒称已验证命中', () async {
      seedCorpus();
      final svc = SearchService(
        db: db,
        embedder: _FakeEmbedder(),
        budget: ImageBudget(dailyLimit: 0),
      );
      final result = await svc.search('测试检索', mode: 'v3');
      expect(result.items, isNotEmpty);
      expect(result.verdict, 'degraded');
      expect(result.imagesSent, 0);
    });

    test('F8：向量降级原因进入 cause，空语料仍诚实返回 no_result', () async {
      seedCorpus();
      final emptyJudge = SearchService(
        db: db,
        embedder: _FakeEmbedder(),
        budget: ImageBudget(dailyLimit: 0),
      );
      expect((await emptyJudge.search('测试检索', mode: 'v3')).cause, 'budget');
      final failedJudge = SearchService(
        db: db,
        embedder: _FakeEmbedder(),
        judge: _ConstJudge(const JudgeVerdict(answer: null)),
      );
      final degraded = await failedJudge.search('测试检索', mode: 'v3');
      expect(degraded.verdict, 'degraded');
      expect(degraded.cause, 'judge_fail');
      final emptyDir = Directory.systemTemp.createTempSync('v3g_empty');
      final emptyDb = AppDatabase.openAt(File('${emptyDir.path}/album.db'));
      addTearDown(() {
        emptyDb.close();
        emptyDir.deleteSync(recursive: true);
      });
      final emptyResult = await SearchService(
        db: emptyDb,
        embedder: _FakeEmbedder(),
        budget: ImageBudget(dailyLimit: 0),
      ).search('测试检索', mode: 'v3');
      expect(emptyResult.verdict, 'no_result');
      expect(emptyResult.cause, 'budget');
      expect(emptyResult.items, isEmpty);
    });

    test('首窗调用失败 → fail-open 降级 vector_only', () async {
      seedCorpus();
      seedMerges();
      final svc = SearchService(
        db: db,
        embedder: _FakeEmbedder(),
        judge: _ConstJudge(const JudgeVerdict(answer: null))
      );
      final r = await svc.search('猫', mode: 'v3');
      expect(r.degraded, isTrue);
      expect(r.tier, 'vector_only');
      expect(r.items, isNotEmpty);
    });

    test('预算耗尽 → 仅向量（窗验前拦截）', () async {
      seedCorpus();
      seedMerges();
      final b = ImageBudget(dailyLimit: 5)..consume(5);
      final svc = SearchService(
        db: db,
        embedder: _FakeEmbedder(),
        judge: _ConstJudge(const JudgeVerdict(answer: 'no')),
        budget: b,
      );
      final r = await svc.search('猫', mode: 'v3');
      expect(r.degraded, isTrue);
      expect(r.imagesSent, 0);
    });

    test('#247：余量不足整窗 → 循环内跳送，imagesSent 如实为 0', () async {
      seedCorpus();
      seedMerges();
      // 余量 1 < 整窗 5 图：入口检查已过（未耗尽），循环内的预算门必须拦
      final b = ImageBudget(dailyLimit: 5)..consume(4);
      final svc = SearchService(
        db: db,
        embedder: _FakeEmbedder(),
        judge: _ConstJudge(const JudgeVerdict(answer: 'no')),
        budget: b,
      );
      final r = await svc.search('猫', mode: 'v3');
      expect(r.imagesSent, 0, reason: '整窗图量超余量：不送');
      expect(r.items, isEmpty);
    });

    test('#316：跨自然日预算自动清零（日历日键）', () {
      var day = DateTime(2026, 11, 13);
      final b = ImageBudget(dailyLimit: 5, clock: () => day);
      b.consume(5);
      expect(b.exhausted, isTrue, reason: '当日额度用尽');
      day = DateTime(2026, 11, 14);
      expect(b.used, 0, reason: '次日首次访问自动清零');
      expect(b.exhausted, isFalse);
      b.consume(2);
      expect(b.remaining, 3);
    });

    test('无合并表：全单图单元（空表边角）', () async {
      seedCorpus();
      final svc = SearchService(
        db: db,
        embedder: _FakeEmbedder(),
        judge: _FirstOnlyJudge(strictPass: true),
      );
      final r = await svc.search('猫', mode: 'v3');
      expect(r.verdict, 'ok');
      // v18 无「非全中停」：部分命中继续扩批——8 单元 → 批1 窗1[0:6]中a1
      // + 窗2[6:8] 中 s3（首位）→ kept=2（孤证双票 strict pass 保留）。
      expect(r.items.length, 2);
      expect(r.items.every((i) => i.source == 'single'), isTrue);
    });

    test('组成员被视觉召回：组只占一个单元位（去重）', () async {
      seedCorpus();
      seedMerges();
      // query 与 a1/a2/a3 都同向（组内三张全在 top50 内）→ 只折 1 单元
      final svc = SearchService(
        db: db,
        embedder: _FakeEmbedder(),
        judge: _ConstJudge(const JudgeVerdict(answer: 'no')),
      );
      final r = await svc.search('猫', mode: 'v3');
      // 窗 1 = 5 图（a1,b1,s1,s2,s3——5 单元）——若组未折叠会 8 图全进窗
      expect(r.imagesSent, 5);
    });

    test('孤证甄别：kept=1 被严格复核否决 → no_result（雪景游戏画面案例）', () async {
      seedCorpus();
      // 不建合并表 → 首单元=单图（a1 无组）；判官只中首位 → kept=1
      // → 小kept cos 门(kmax≈0.99>0.30 过) → 孤证双票 strict 均 drop。
      final svc = SearchService(
        db: db,
        embedder: _FakeEmbedder(),
        judge: _FirstOnlyJudge(strictPass: false),
      );
      final r = await svc.search('雪景', mode: 'v3');
      expect(r.verdict, 'no_result');
      expect(r.items, isEmpty);
    });

    test('孤证甄别：kept=1 strict 复核通过 → 保留', () async {
      seedCorpus();
      seedMerges();
      final svc = SearchService(
        db: db,
        embedder: _FakeEmbedder(),
        judge: _HitFirstUnitJudge(strictPass: true),
      );
      final r = await svc.search('SD卡数据', mode: 'v3');
      expect(r.verdict, 'ok');
      expect(r.items, isNotEmpty);
    });

    test('孤证甄别：成组命中（3+）不触发 strict 复核', () async {
      seedCorpus();
      seedMerges();
      // 窗全中 4 单元 → 组展开后成员 >2 → 不触发 strict
      final j = _SeqJudgeV3(const [
        JudgeVerdict(answer: 'yes', hitIndexes: [1, 2, 3, 4]),
      ]);
      final svc = SearchService(
        db: db,
        embedder: _FakeEmbedder(),
        judge: j,
      );
      final r = await svc.search('赛车游戏', mode: 'v3');
      expect(r.verdict, 'ok');
      // 4 单元全中展开（a1组3 + b1组2 + s1 + s2）
      expect(r.items.length, greaterThan(2));
    });

    test('孤证甄别：形式类 query 豁免（不触发 strict）', () async {
      seedCorpus();
      seedMerges();
      // 游戏截图 query：即使 strict 会否决也不调用（形式类豁免）
      final svc = SearchService(
        db: db,
        embedder: _FakeEmbedder(),
        judge: _HitFirstUnitJudge(strictPass: false),
      );
      final r = await svc.search('游戏截图', mode: 'v3');
      expect(r.verdict, 'ok');
      expect(r.items, isNotEmpty);
    });

    test('兄弟注入尾窗越界：队列消费尽时命中注入兄弟不崩（真机课程表回归）', () async {
      seedCorpus();
      // 兄弟资产：s3 在簇 cx；s4/s5 同簇但无 visual_vec（不在召回池，
      // 是兄弟注入的目标）。8 单元 → 窗1[0:6]=否、窗2[6:8] 命中 s2+s3
      // ——此时 pos=12 已冲过 queue.length=8（尾窗不满 +6 步进不 clamp），
      // s3 触发兄弟注入 insertAll(12) 越界抛 RangeError（真机
      // 「课程表」RangeError: Not in inclusive range 0..50: 54）。
      for (final id in ['s4', 's5']) {
        final f = File('${thumbDir.path}/$id.jpg');
        f.writeAsBytesSync(List.filled(8, id.hashCode % 256));
        db.photoMeta.upsert(PhotoMeta(
          id: id,
          path: '/x/$id.jpg',
          sha256: 'sha_$id',
          thumbPath: f.path,
          timeSource: TimeSource.none,
          modality: MediaModality.photo,
          createdAt: DateTime.now(),
        ));
      }
      for (final id in ['s3', 's4', 's5']) {
        db.db.execute(
            "INSERT INTO photo_cluster(photo_id, cluster_id, dist) VALUES ('$id', 'cx', 0.1)");
      }
      // 并发消费序（实测）：窗1主(no) → 窗2主(yes1,2→b2+s3，s3 触发
      // 兄弟注入) → 窗1单图救援(yes→a1) → 批1 [s4,s5](yes1,2)。
      final j = _SeqJudgeV3([
        const JudgeVerdict(answer: 'no'),
        const JudgeVerdict(answer: 'yes', hitIndexes: [1, 2]),
        const JudgeVerdict(answer: 'yes', hitIndexes: [1]),
        const JudgeVerdict(answer: 'yes', hitIndexes: [1, 2]),
        ...List.filled(
            5, const JudgeVerdict(answer: 'yes', hitIndexes: [1, 2])),
      ]);
      final svc = SearchService(
        db: db,
        embedder: _FakeEmbedder(),
        judge: j,
      );
      final r = await svc.search('猫', mode: 'v3');
      // 兄弟收口到队尾后仍被下轮窗验：s4/s5 与窗 2 命中的 b2/s3 全保留。
      expect(r.verdict, 'ok');
      final ids = r.items.map((i) => i.photoId).toSet();
      expect(ids, containsAll(['b2', 's3', 's4', 's5']));
    });

    test('码类 query：长 OCR 截图走看图判（真机二维码团购券回归）', () async {
      seedCorpus();
      // s1 = 团购券形态：screenshot + OCR≥60 字（模拟 1000000819——
      // 图上有大二维码但 OCR 文本是门店/价格信息）。原逻辑非 doc 模式
      // 下 docC（screenshot+长文）钉死文本判：判官读券文本判「非二维码
      // 文档」，图上的码永不被看 → 召回失败。码类 query 应走看图判。
      final f1 = File('${thumbDir.path}/s1.jpg');
      db.photoMeta.upsert(PhotoMeta(
        id: 's1',
        path: '/x/s1.jpg',
        sha256: 'sha_s1',
        thumbPath: f1.path,
        timeSource: TimeSource.none,
        modality: MediaModality.screenshot,
        createdAt: DateTime.now(),
      ));
      db.ocrMeta.upsert(OcrRow(
        photoId: 's1',
        text: 'Kisclub台球棋牌（查看所有适用门店）¥100【闲时特惠】00:00-16:00 '
            '中八3小时 随时退过期退 ×1 实付¥26.8 申请退款 待使用 11-19 23:59:59 前到店使用',
        density: 0.14,
        nBlocks: 23,
        status: 'done',
        source: 'mlkit',
      ));
      // 窗1 6 单元全走 doVis（qrQ 分流），命中第 5 位 s1；窗 2 否。
      final j = _SeqJudgeV3(const [
        JudgeVerdict(answer: 'yes', hitIndexes: [5]),
        JudgeVerdict(answer: 'no'),
      ]);
      final svc = SearchService(
        db: db,
        embedder: _FakeEmbedder(),
        judge: j,
      );
      final r = await svc.search('二维码', mode: 'v3');
      expect(r.verdict, 'ok');
      expect(r.items.map((i) => i.photoId), contains('s1'));
    });

    test('组展开补全 keep（真机课程表 722 丢失回归）', () async {
      seedCorpus();
      seedMerges();
      // 构造首见成员形态：把 a2 的向量调得比 a1 更贴 query（a2 先入视觉
      // 池 → unitMembers[a1]=[a2] 单成员形态，旧代码命中只展开 [a2]，
      // keep a1 丢失）。
      final v = Float32List(AppConfig.embeddingDim);
      for (var k = 0; k < 5; k++) {
        v[k] = k == 0 ? 1.0 : 0.06;
      }
      db.visualVec.upsert('a2', v);
      final j = _HitFirstUnitJudge();
      final svc = SearchService(
        db: db,
        embedder: _FakeEmbedder(),
        judge: j,
      );
      final r = await svc.search('猫', mode: 'v3');
      final ids = r.items.map((i) => i.photoId).toSet();
      // a2 单元命中后整组展开：keep a1 与成员 a2/a3 都必须在结果里。
      expect(ids, containsAll(['a1', 'a2', 'a3']));
    });

    test('doc 簇级复核：全代表无 OCR 文本不连坐（真机 422 回归，非 doc 路径守卫）', () async {
      seedCorpus();
      // 离线无法构造 docMode：ocrQv 依赖 TextEmbV3Client 真网络调用（无
      // 注入点），空 key 时 _embedOcrQuery 短路返回 null → intent guard
      // 强制 visual。本用例降级为「非 doc 路径回归保护」：种子 doc 资产
      // （tbv3 块/两簇/b1 OCR）+ textual 意图走 guard 分支，断言链路
      // 不抛异常、a1 靠窗验保留；docMode 下「无文本簇不连坐」（asked==0
      // 保留）由 T6 真机验证（搜「课程表」应出 422）。
      db.db.execute(
          "INSERT INTO text_block_vec3(block_id, photo_id, vec, dim, created_at) "
          "VALUES ('b1#b0', 'b1', x'0000803F', 1, 0)");
      for (final id in ['a1', 'a2', 'a3']) {
        db.db.execute(
            "INSERT INTO photo_cluster(photo_id, cluster_id, dist) VALUES ('$id', 'ca', 0.1)");
      }
      for (final id in ['b1', 'b2']) {
        db.db.execute(
            "INSERT INTO photo_cluster(photo_id, cluster_id, dist) VALUES ('$id', 'cb', 0.1)");
      }
      db.ocrMeta.upsert(const OcrRow(
        photoId: 'b1',
        text: '某课程表文本，周一语文周二数学周三英语周四物理周五化学，共二十行节次安排',
        density: 0.2, nBlocks: 10, status: 'done', source: 'mlkit',
      ));
      // judge：意图 textual（触发 guard 分支）+ 窗验/复核全 yes。
      final j = _AllYesTextJudge();
      final svc = SearchService(
        db: db,
        embedder: _FakeEmbedder(),
        judge: j,
        ocrEmbKey: '', // 空 key → ocrQv=null → guard 强制 visual（零网络）
      );
      final r = await svc.search('课程表', mode: 'v3');
      // doc 资产在场 + guard 降级 visual：非 doc 链路完整收官（修复未
      // 破坏既有路径），无文本的 a 簇自然保留。
      expect(r.mode, 'v3');
      expect(r.items.map((i) => i.photoId), contains('a1'));
    });

    test('形式类 query 无 cos 地板（真机 783 过杀回归）', () async {
      seedCorpus();
      // 2026-09-20 撤 floor：真值 783（cos 0.118）被 0.14 过杀而假阳性
      // 796/797（0.141+）地板上方逍遥——真值与假阳性 cos 完全重叠，
      // 截断不可行；判定质量交给判官条款（壁纸条款 + formQ 分流）。
      final j = _HitFirstUnitJudge();
      final svc = SearchService(
        db: db,
        embedder: _FakeEmbedder(),
        judge: j,
      );
      final r = await svc.search('壁纸', mode: 'v3');
      final ids = r.items.map((i) => i.photoId).toSet();
      expect(ids, contains('a1')); // 头部
      expect(ids, contains('b1')); // 低分（0.073）但判官命中 → 保留
      expect(ids, contains('s3')); // 同上（0.024）
    });
  });

  group('SearchItem 默认值', () {
    test('默认 source 为 v21', () {
      final item = SearchItem(photoId: 'p1', score: 0.9);
      expect(item.source, 'v21');
    });
  });

  group('isDocCandidate 纯函数（2026-09-23 契约§四）', () {
    test('isDocCandidate（契约§四：内容域替代 modality proxy）', () {
      expect(isDocCandidate(qrQ: false, formFeedQ: false, textDominant: true, ocrLen: 80), isTrue);
      expect(isDocCandidate(qrQ: false, formFeedQ: false, textDominant: false, ocrLen: 500), isFalse); // 乱码图不再文本判
      expect(isDocCandidate(qrQ: true, formFeedQ: false, textDominant: true, ocrLen: 80), isFalse);  // 码类走看图
      expect(isDocCandidate(qrQ: false, formFeedQ: true, textDominant: true, ocrLen: 80), isFalse);  // 壁纸类走看图
      expect(isDocCandidate(qrQ: false, formFeedQ: false, textDominant: true, ocrLen: 30), isFalse); // 短文本屏摄看图判
    });
  });
}

Float32List _vec(List<double> comps) {
  final v = Float32List(AppConfig.embeddingDim);
  for (var i = 0; i < comps.length; i++) {
    v[i] = comps[i];
  }
  return v;
}

class _FakeEmbedder implements EmbeddingClient {
  @override
  Future<Float32List> embedText(String text) async =>
      _vec([1.0, 0.05, 0.05, 0.05, 0.05]);

  @override
  Future<List<Float32List>> embedTextBatch(List<String> texts) async =>
      throw UnimplementedError('embedTextBatch not needed in test');

  @override
  Future<List<String>> embedAll({
    required Iterable<({String photoId, File thumb})> items,
    required Set<String> doneIds,
    required void Function(EmbeddingResult) onResult,
    void Function(int done, int total)? onProgress,
  }) async => throw UnimplementedError('embedAll not needed in test');

  @override
  Future<Float32List> embedOne(File thumb) async =>
      throw UnimplementedError('embedOne not needed in test');
}

class _HitFirstUnitJudge implements NoResultJudge {
  _HitFirstUnitJudge({this.strictPass = true});

  final bool strictPass;

  @override
  final String apiKey = '';

  @override
  final String baseUrl = '';

  @override
  final String? model = null;

  @override
  Future<JudgeVerdict> confirmSlim({required String query, required List<String> imagesBase64}) async =>
      throw UnimplementedError('confirmSlim not needed in test');

  @override
  Future<JudgeVerdict> confirm({required String query, required List<String> imagesBase64, bool strict = false}) async =>
      JudgeVerdict(answer: 'yes', hitIndexes: List.generate(imagesBase64.length, (i) => i + 1));

  @override
  Future<JudgeVerdict> confirmByPids({required String query, required List<String> pids, required Map<String, String> pidToImage, required Map<String, String> ocrTexts, bool strict = false}) async =>
      JudgeVerdict(answer: 'yes', hitIndexes: List.generate(pids.length, (i) => i + 1));

  @override
  Future<JudgeVerdict> confirmText({required String query, required List<(String, String?)> items}) async =>
      const JudgeVerdict(answer: 'no');

  @override
  Future<String> judgeIntent(String query) async => 'visual';

  @override
  Future<(int, bool)> judgeIntentScore(String query) async =>
      throw UnimplementedError('judgeIntentScore not needed in test');

  @override
  Future<bool> strictRecheck({required String query, required String imageBase64}) async =>
      strictPass;
}

/// 窗判只中首位（kept=1 场景专用）；单图调用（strict/锚定）按 strictPass。
class _FirstOnlyJudge implements NoResultJudge {
  _FirstOnlyJudge({this.strictPass = true});

  final bool strictPass;

  @override
  final String apiKey = '';

  @override
  final String baseUrl = '';

  @override
  final String? model = null;

  @override
  Future<JudgeVerdict> confirmSlim({required String query, required List<String> imagesBase64}) async =>
      throw UnimplementedError('confirmSlim not needed in test');

  @override
  Future<JudgeVerdict> confirm({required String query, required List<String> imagesBase64, bool strict = false}) async =>
      const JudgeVerdict(answer: 'yes', hitIndexes: [1]);

  @override
  Future<JudgeVerdict> confirmByPids({required String query, required List<String> pids, required Map<String, String> pidToImage, required Map<String, String> ocrTexts, bool strict = false}) async =>
      const JudgeVerdict(answer: 'yes', hitIndexes: [1]);

  @override
  Future<JudgeVerdict> confirmText({required String query, required List<(String, String?)> items}) async =>
      const JudgeVerdict(answer: 'no');

  @override
  Future<String> judgeIntent(String query) async => 'visual';

  @override
  Future<(int, bool)> judgeIntentScore(String query) async =>
      throw UnimplementedError('judgeIntentScore not needed in test');

  @override
  Future<bool> strictRecheck({required String query, required String imageBase64}) async =>
      strictPass;
}

class _ConstJudge implements NoResultJudge {
  _ConstJudge(this.v);
  final JudgeVerdict v;

  @override
  final String apiKey = '';

  @override
  final String baseUrl = '';

  @override
  final String? model = null;

  @override
  Future<JudgeVerdict> confirmSlim({required String query, required List<String> imagesBase64}) async =>
      throw UnimplementedError('confirmSlim not needed in test');

  @override
  Future<JudgeVerdict> confirm({required String query, required List<String> imagesBase64, bool strict = false}) async =>
      v;

  @override
  Future<JudgeVerdict> confirmByPids({required String query, required List<String> pids, required Map<String, String> pidToImage, required Map<String, String> ocrTexts, bool strict = false}) async =>
      v;

  @override
  Future<JudgeVerdict> confirmText({required String query, required List<(String, String?)> items}) async =>
      const JudgeVerdict(answer: 'no');

  @override
  Future<String> judgeIntent(String query) async => 'visual';

  @override
  Future<(int, bool)> judgeIntentScore(String query) async =>
      throw UnimplementedError('judgeIntentScore not needed in test');

  @override
  Future<bool> strictRecheck({required String query, required String imageBase64}) async =>
      true;
}

class _SeqJudgeV3 implements NoResultJudge {
  _SeqJudgeV3(this.seq);
  final List<JudgeVerdict> seq;
  var i = 0;

  @override
  final String apiKey = '';

  @override
  final String baseUrl = '';

  @override
  final String? model = null;

  @override
  Future<JudgeVerdict> confirmSlim({required String query, required List<String> imagesBase64}) async =>
      throw UnimplementedError('confirmSlim not needed in test');

  @override
  Future<JudgeVerdict> confirm({required String query, required List<String> imagesBase64, bool strict = false}) async =>
      seq[i++ % seq.length];

  @override
  Future<JudgeVerdict> confirmByPids({required String query, required List<String> pids, required Map<String, String> pidToImage, required Map<String, String> ocrTexts, bool strict = false}) async =>
      seq[i++ % seq.length];

  @override
  Future<JudgeVerdict> confirmText({required String query, required List<(String, String?)> items}) async =>
      const JudgeVerdict(answer: 'no');

  @override
  Future<String> judgeIntent(String query) async => 'visual';

  @override
  Future<(int, bool)> judgeIntentScore(String query) async =>
      throw UnimplementedError('judgeIntentScore not needed in test');

  @override
  Future<bool> strictRecheck({required String query, required String imageBase64}) async =>
      true;
}

/// doc 意图判官：judgeIntent 返 textual（触发 intent guard 分支）、
/// 窗验/文本判/strict 全 yes（doc 簇级复核用例的资产形态）。
class _AllYesTextJudge implements NoResultJudge {
  @override
  final String apiKey = '';

  @override
  final String baseUrl = '';

  @override
  final String? model = null;

  @override
  Future<JudgeVerdict> confirmSlim({required String query, required List<String> imagesBase64}) async =>
      throw UnimplementedError('confirmSlim not needed in test');

  @override
  Future<JudgeVerdict> confirm({required String query, required List<String> imagesBase64, bool strict = false}) async =>
      JudgeVerdict(answer: 'yes', hitIndexes: List.generate(imagesBase64.length, (i) => i + 1));

  @override
  Future<JudgeVerdict> confirmByPids({required String query, required List<String> pids, required Map<String, String> pidToImage, required Map<String, String> ocrTexts, bool strict = false}) async =>
      JudgeVerdict(answer: 'yes', hitIndexes: List.generate(pids.length, (i) => i + 1));

  @override
  Future<JudgeVerdict> confirmText({required String query, required List<(String, String?)> items}) async =>
      const JudgeVerdict(answer: 'yes', hitIndexes: [1]);

  @override
  Future<String> judgeIntent(String query) async => 'textual';

  @override
  Future<(int, bool)> judgeIntentScore(String query) async =>
      throw UnimplementedError('judgeIntentScore not needed in test');

  @override
  Future<bool> strictRecheck({required String query, required String imageBase64}) async =>
      true;
}

/// 记录 confirmByPids 收到的 ocrTexts 键集（#355 喂入范围断言的观测点）。
class _RecordingByPidsJudge implements NoResultJudge {
  _RecordingByPidsJudge(this.seen);
  final List<Map<String, String>> seen;

  @override
  final String apiKey = '';

  @override
  final String baseUrl = '';

  @override
  final String? model = null;

  @override
  Future<JudgeVerdict> confirmSlim({required String query, required List<String> imagesBase64}) async =>
      throw UnimplementedError('confirmSlim not needed in test');

  @override
  Future<JudgeVerdict> confirm({required String query, required List<String> imagesBase64, bool strict = false}) async =>
      JudgeVerdict(answer: 'yes', hitIndexes: List.generate(imagesBase64.length, (i) => i + 1));

  @override
  Future<JudgeVerdict> confirmByPids({required String query, required List<String> pids, required Map<String, String> pidToImage, required Map<String, String> ocrTexts, bool strict = false}) async {
    seen.add(ocrTexts);
    return JudgeVerdict(answer: 'yes', hitIndexes: List.generate(pids.length, (i) => i + 1));
  }

  @override
  Future<JudgeVerdict> confirmText({required String query, required List<(String, String?)> items}) async =>
      const JudgeVerdict(answer: 'no');

  @override
  Future<String> judgeIntent(String query) async => 'visual';

  @override
  Future<(int, bool)> judgeIntentScore(String query) async =>
      throw UnimplementedError('judgeIntentScore not needed in test');

  @override
  Future<bool> strictRecheck({required String query, required String imageBase64}) async =>
      true;
}

/// 真实 v3 检索到助手工具的适配，固定链路以避开云端 v21。
class _V3Search implements PhotoSearch {
  _V3Search(this.service);
  final SearchService service;

  @override
  Future<SearchResult> search(String query,
      {String? seatMode, List<TimeWindow>? extraTimeWindows}) async =>
      service.search(query, mode: 'v3');

  @override
  Future<SearchResult> searchByVector(Float32List qv,
          {String space = 'visual'}) async =>
      throw StateError('本测试不应触发图搜图');
}
