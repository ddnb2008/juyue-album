import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/features/agent/agent_prompt.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });
  test('kAgentSystemPrompt 包含展示纪律条款', () async {
    final prompt = await buildAgentSystemPrompt();
    expect(prompt, contains('展示纪律'));
    // A4 终版：3(a) 改「会自动展示」（回执注明张数），删「已自动展示」矛盾措辞
    expect(prompt, contains('检索类工具会自动展示结果图片'));
    // 锁死子串（收窄为「全部采信时…」形态，展示纪律锚不得移除）
    expect(prompt, contains('全部采信时不再调 show_photos 重复展示。'));
    expect(prompt, contains('看全策略'));
  });

  test('kAgentSystemPrompt 包含回复措辞规范', () async {
    final prompt = await buildAgentSystemPrompt();
    expect(prompt, contains('找到 X 类 Y 张'));
    expect(prompt, contains('已查看全部 X 张'));
  });

  test('kAgentSystemPrompt 包含精选子集展示与建议工具化条款', () async {
    final prompt = await buildAgentSystemPrompt();
    expect(prompt, contains('精选子集'));
    // T10（2026-11-15 用户改令）：守则8(d) 散文禁令降级为引流守卫——
    // 建议走 suggest_action 工具（回复末尾小字），正文不写建议内容。
    expect(prompt, contains('suggest_action'));
    expect(prompt, contains('回复末尾小字'));
    expect(prompt, contains('散文推销句禁止'));
    // 锁定子串守卫：3(a) 修订不得动原有展示纪律锚（2026-11-16 show 即 view 批：
    // 旧锚「缩略图只给用户」随守则3 改版迁至新锚）
    expect(prompt, contains('展示即查看'));
    expect(prompt, contains('不再调 show_photos 重复展示'));
  });

  test('kAgentSystemPrompt 零 (名,id) 配对', () async {
    final prompt = await buildAgentSystemPrompt();
    // f4b8c97 教训：禁止 prompt 内出现「(簇名, c123)」类配对
    expect(prompt, isNot(contains(RegExp(r'\([^\)]+,\s*c\d+\)'))));
    expect(prompt, isNot(contains(RegExp(r'\([^\)]+,\s*p\d+\)'))));
  });

  test('kAgentSystemPrompt 包含标准表述示例', () async {
    final prompt = await buildAgentSystemPrompt();
    expect(prompt, contains('查重结果：连拍带'));
    expect(prompt, contains('先展示'));
    expect(prompt, contains('调 show_photos'));
  });

  test('守则 10 包含 merge/remove/split 三动词引导', () async {
    final prompt = await buildAgentSystemPrompt();
    expect(prompt, contains('merge_persons'));
    expect(prompt, contains('remove_photo_from_person'));
    expect(prompt, contains('split_person'));
  });

  test('A3 日期锚行：每次重建现算（now 测试缝确定化）', () async {
    final prompt =
        await buildAgentSystemPrompt(now: DateTime(2026, 11, 15, 10, 30));
    expect(prompt, contains('今天是 2026-11-15 周日（设备本地时区）'));
    // 日期行在守则 5 之前——「以上方日期行为准」指向成立。
    expect(prompt.indexOf('今天是 2026-11-15'),
        lessThan(prompt.indexOf('以上方日期行为准')));
    // 换日期即翻新（无按天缓存，也无任何 memoization）。
    final p2 = await buildAgentSystemPrompt(now: DateTime(2026, 1, 1));
    expect(p2, contains('今天是 2026-01-01 周四（设备本地时区）'));
    expect(p2, isNot(contains('2026-11-15')));
  });

  test('A4 守则3(a) 重写：决策规则可观测、删内部字段名', () async {
    final prompt = await buildAgentSystemPrompt();
    expect(prompt, contains('回复前调 show_photos 展示精选子集'));
    expect(prompt, isNot(contains('showPhotoIds')),
        reason: '内部字段名不进 prompt');
    expect(prompt, isNot(contains('禁止部分查看即提案')),
        reason: '3(b) 与 propose_cleanup 注入行同口径，删绝对禁令');
  });

  test('A8 附图生存期句+守则3(b)/5 口径锁', () async {
    final prompt = await buildAgentSystemPrompt();
    expect(prompt, contains('附图仅本轮有效（轮末焚毁）；跨轮引用前重新 show_photos。'));
    expect(prompt, isNot(contains('图行默认折叠')),
        reason: 'A1 保轮内末图行展开，prompt 写折叠声明=假话');
    expect(prompt, contains('部分查看即可提案（回执会披露覆盖比例）'));
    expect(prompt, contains('用户要完整清理时先继续查看剩余候选'));
    expect(prompt, contains('相对时间换算以上方日期行为准'));
  });

  test('T6 守则3/8 短句字面契约 + 旧长嵌套句禁复辟（双锁）', () async {
    final prompt = await buildAgentSystemPrompt();
    const expected = <String>[
      '3. 先看结构。先用 query_photos 或 library_overview。',
      '结构答不了再看图。自己要看图判断时用 view_photos。视觉 token 贵。',
      '要文字内容时用 get_photo_details。',
      '给用户看照片用 show_photos。未查看的照片会自动附图给你。展示即查看。已看过的不重复附图。',
      '用户描述像文件名时用 query_photos 的 file_name 参数。文件名特征：IMG_ 开头、含扩展名、含下划线数字串。',
      '(a) 展示纪律：检索类工具会自动展示结果图片。检索类工具包括 find_duplicates、find_similar、query_photos、search_photos 等。回执会注明已展示张数。',
      '最终回答只采信其中部分时，回复前调 show_photos 展示精选子集（最终图行）。正文引用该行。',
      '受保护（文档类/信号不全）必检视，可先读文字详情；视觉类与问题无关可按类目跳过；大集分批。',
      '8. 回复措辞：分类统计用「找到 X 类 Y 张」格式。例：「找到连拍 3 组共 42 张、语义相似 5 组共 18 张」。',
      '单组展示用「上面第 N 张」指代。不报编号。',
      '有后续动作建议时调 suggest_action。回复末尾小字展示建议内容。建议内容不写进正文。',
    ];
    for (final line in expected) {
      expect(prompt, contains(line), reason: 'T6 短句缺失：$line');
    }
    const bad = <String>[
      '3. 默认看结构（query_photos / library_overview 先行）',
      '检索类工具（find_duplicates/find_similar/query_photos/search_photos 等）会自动展示结果图片',
      '最终回答只采信其中部分时，回复前调 show_photos 展示精选子集（最终图行），正文引用该行；',
      '8. 回复措辞：(a) 分类统计用',
      '；(b) 单组展示用「上面第 N 张」指代，不报编号；(c) 看全声明用',
      '；(d) 有后续动作建议时调 suggest_action（回复末尾小字展示，建议内容不写进正文）',
    ];
    for (final fragment in bad) {
      expect(prompt, isNot(contains(fragment)),
          reason: 'T6 旧长嵌套句复辟：$fragment');
    }
  });

}
