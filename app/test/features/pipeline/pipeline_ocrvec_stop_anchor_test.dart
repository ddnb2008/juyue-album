// Plan C T1 锚锁（docs/internal-notes/plans/2026-11-09-pipeline-consolidation.md）：
// ocrvec 块级嵌入 stop-not-delete 的「复活即响亮失败」锁面。
//
// 两锁联合语义（实施者/复审不得拆开或放宽）：复活块级检索有两条路——
// ① 新增直接读 db.textBlockVec3 的生产消费点 → 死消费者锚锁白名单变红；
// ② 在 UI/agent 新增 setMode('v3') 分发入口（死链本体不动）→ v21 接线锁变红。
// 二者合起来才等价于「任何复活路径都响亮失败」。
//
// v3 非生产入口说明（计划 FACTS-2 白名单登记）：所有已发布 UI/agent 路径恒
// v21（search_controller._mode='v21' 默认，setMode 全 lib 仅定义零调用）；
// v3 仅剩 debugSearch --es mode rerank 调试通道与 test/ 单测两个非生产入口。
// 故 mode:'v3' 字面量按派发简报 A3 ALLOWED=7 行/2 文件锁死（含 search_service
// 内 SearchResult 结果字段与判官降级字段值——它们不是分发入参，按旧正则
// 当 FORBIDDEN 会基线恒红）。
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/features/pipeline/pipeline_controller.dart';

/// 命中数（朴素子串计数，与行数无关）。
int _count(String src, String needle) => src.split(needle).length - 1;

List<File> _dartFiles(Directory dir) => dir
    .listSync(recursive: true)
    .whereType<File>()
    .where((f) => f.path.endsWith('.dart'))
    .toList()
  ..sort((a, b) => a.path.compareTo(b.path));

void main() {
  test('生产序列锁：ocrvec 写点/_runOcrVec 全删，补嵌 seam 两 lane 各一笔', () {
    final source =
        File('lib/features/pipeline/pipeline_controller.dart').readAsStringSync();
    // 双负断言（派发简报 A2）：旧 `stage: 'ocrvec'` 字面断言在 _beginStage
    // 形态下恒绿零检出力，改锁写点形态本身。
    expect(source.contains("_beginStage('ocrvec')"), isFalse,
        reason: "ocrvec 阶段写点已退役（stop-not-delete），不得复活 _beginStage('ocrvec')");
    expect(source.contains('_runOcrVec('), isFalse,
        reason: '_runOcrVec 已替换为 _backfillOcrFullVecs（R9 provider seam）');
    // 补嵌 seam 精确计数：旧流程退役后只剩云档 lane 一笔；少=补嵌被静默
    // 删除，多=新 lane 未经裁决复活。
    expect(_count(source, 'await _backfillOcrFullVecs();'), 1,
        reason: '补嵌调用须恰一处（云档 lane，legacy 已下线），防静默删除');
    final marker = 'Future<void> _backfillOcrFullVecs() async {';
    final m0 = source.indexOf(marker);
    expect(m0, greaterThanOrEqualTo(0), reason: '补嵌 helper 须存在');
    final helperBody =
        source.substring(m0, source.indexOf('\n  }', m0));
    expect(_count(helperBody, 'start(backfillOnly: true)'), 1);
    // 块表零写入的源码级证据：helper 体内不得触碰 text_block_vec3。
    expect(helperBody.contains('textBlockVec3'), isFalse,
        reason: '补嵌 helper 不得读写块表（D5：只补 ocr_full_vec）');
    expect(helperBody.contains('upsertBlock'), isFalse);
  });

  test('死消费者锚锁：textBlockVec3 消费点白名单恰 2 文件（复活即响亮失败）', () {
    final hits = <String>{};
    for (final f in _dartFiles(Directory('lib'))) {
      final src = f.readAsStringSync();
      if (src.contains('db.textBlockVec3') || src.contains('textBlockVec3.')) {
        hits.add(f.path);
      }
    }
    expect(hits, equals(<String>{
      'lib/features/search/search_service.dart',
      'lib/features/ocr/ocr_vec_controller.dart',
    }), reason: 'text_block_vec3 出现新生产消费点：v3 检索链已复活但 ocrvec '
        '已停跑。禁止只改本白名单——先按 '
        'docs/internal-notes/plans/2026-11-09-pipeline-consolidation.md 裁决记录 '
        'D2 裁决块向量供给（FC 合并或端侧重启），再连本锚锁一起更新。');
  });

  test('v21 接线锁：无 v3 分发入口，v3 字面量恒 7 处/2 文件（R8+简报 A3）', () {
    final sc =
        File('lib/features/search/search_controller.dart').readAsStringSync();
    expect(sc.contains("String _mode = 'v21'"), isTrue, reason: 'v21 默认链不动');
    var setModeCount = 0;
    var setModeV3Count = 0;
    var v3Files = <String>{};
    var v3Total = 0;
    for (final f in _dartFiles(Directory('lib'))) {
      final src = f.readAsStringSync();
      setModeCount += _count(src, 'setMode(');
      setModeV3Count += _count(src, "setMode('v3')");
      final n = _count(src, "'v3'");
      if (n > 0) {
        v3Files.add(f.path);
        v3Total += n;
      }
    }
    expect(setModeCount, 1, reason: 'setMode 全 lib 恰定义一处，不得新增调用');
    expect(setModeV3Count, 0,
        reason: 'UI/agent 不得新增 v3 分发入口（复活路径②）；处理诉求先读 D2 裁决记录');
    expect(v3Files, equals(<String>{
      'lib/features/search/search_service.dart',
      'lib/features/search/search_controller.dart',
    }), reason: "'v3' 字面量文件集合漂移——先按计划裁决记录 D2 处理复活诉求，"
        '再连本锁一起更新（禁止静默放宽白名单）');
    expect(v3Total, 7,
        reason: '简报 A3 ALLOWED=7 处（search_service 注释×2/SearchResult 字段/'
            '判官降级字段值/ponytail 注释 + search_controller 注释/三元归一；'
            '2026-11-14 实测锚，行号漂移按符号重定位）');
    final ss = File('lib/features/search/search_service.dart').readAsStringSync();
    expect(ss.contains("if (mode == 'v21')"), isTrue,
        reason: 'v21 主链早退分支须在（v3 死链只可经落穿/调试通道到达）');
  });

  test('阶段表逆锁：ocrvec 已出 kStageLabels/kPipelineStageOrder（简报 A5）', () {
    expect(kStageLabels.containsKey('ocrvec'), isFalse,
        reason: '派发简报 A5（对计划 D1 keep 的 amend，冲突处以简报为准）：'
            'kStageLabels ocrvec 行删除；复活须按计划裁决记录 D2 并连本锁一起改');
    expect(kPipelineStageOrder, isNot(contains('ocrvec')));
    expect(kPipelineStageOrder.length, 12);
    expect(kPipelineStageCount, 12);
    expect(pipelineStageLabel('ocrvec'), isNull);
  });

  test('debugOcrVec 调试通道存续锁（D1 keep-list 测试面化）', () {
    final main = File('lib/main.dart').readAsStringSync();
    expect(main.contains('debugOcrVec'), isTrue,
        reason: 'D1：调试通道=conscious escape hatch，保留不得顺手删');
    expect(main.contains('ocrvec dispatched'), isTrue);
  });
}
