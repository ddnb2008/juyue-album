import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/features/agent/agent_prompt.dart';

void main() {
  test('守则 7：回复禁内部编号与行话', () {
    expect(kAgentSystemPrompt, contains('禁止出现内部编号'));
    expect(kAgentSystemPrompt, contains('p、c 开头的编号'));
    expect(kAgentSystemPrompt, contains('域/散图/载体/tier/降级'));
    expect(kAgentSystemPrompt, contains('上面第2张'));
  });

  test('守则 7：转述去括号编号（真机 n=2/2 回显 2026-10-05）', () {
    expect(kAgentSystemPrompt, contains('转述时去掉簇名后的括号编号，只说簇名'));
  });

  test('提示词无具体 id 示例（真机 2026-10-05 实证：示例 id 被当参数偷用错改簇）', () {
    expect(kAgentSystemPrompt, isNot(contains('c0030')));
    expect(kAgentSystemPrompt, isNot(contains('p0123')));
    expect(kAgentSystemPrompt, isNot(contains('p01234')));
  });

  test('编号引用限定在工具参数（删掉全局「必须原样引用」）', () {
    expect(kAgentSystemPrompt, contains('工具参数中原样引用'));
    expect(kAgentSystemPrompt, isNot(contains('必须原样引用')));
  });

  test('库结构措辞：内容三分类（不再「三域」）', () {
    expect(kAgentSystemPrompt, contains('内容三分类'));
    expect(kAgentSystemPrompt, isNot(contains('三域')));
  });

  test('show 即 view 硬门（守则 3，2026-11-16 show-view-gate 批）', () {
    expect(kAgentSystemPrompt, contains('show_photos'));
    expect(kAgentSystemPrompt, contains('展示即查看'));
    expect(kAgentSystemPrompt, contains('已看过的不重复附图'));
  });

  test('T6 守则3 短句字面契约（verbatim 锁）', () {
    const expected = <String>[
      '3. 先看结构。先用 query_photos 或 library_overview。',
      '结构答不了再看图。自己要看图判断时用 view_photos。视觉 token 贵。',
      '要文字内容时用 get_photo_details。',
      '给用户看照片用 show_photos。未查看的照片会自动附图给你。展示即查看。已看过的不重复附图。',
      '附图仅本轮有效（轮末焚毁）；跨轮引用前重新 show_photos。',
      '用户描述像文件名时用 query_photos 的 file_name 参数。文件名特征：IMG_ 开头、含扩展名、含下划线数字串。',
      '(a) 展示纪律：检索类工具会自动展示结果图片。检索类工具包括 find_duplicates、find_similar、query_photos、search_photos 等。回执会注明已展示张数。',
      '最终回答只采信其中部分时，回复前调 show_photos 展示精选子集（最终图行）。正文引用该行。',
      '全部采信时不再调 show_photos 重复展示。工具未附图时才需自己调 show_photos。',
      '受保护（文档类/信号不全）必检视，可先读文字详情；视觉类与问题无关可按类目跳过；大集分批。',
      '清理或评估候选大量时优先 find_duplicates(mode=summary) 组代表覆盖。',
      '仅当组内判定需要时逐张 view。部分查看即可提案（回执会披露覆盖比例）。用户要完整清理时先继续查看剩余候选。',
    ];
    for (final line in expected) {
      expect(kAgentSystemPrompt, contains(line), reason: '守则3 短句缺失：$line');
    }
  });

  test('T6 守则3 旧长嵌套句禁复辟（known-bad 锁）', () {
    const bad = <String>[
      '默认看结构（query_photos / library_overview 先行）',
      '检索类工具（find_duplicates/find_similar/query_photos/search_photos 等）会自动展示结果图片',
      '最终回答只采信其中部分时，回复前调 show_photos 展示精选子集（最终图行），正文引用该行；',
    ];
    for (final fragment in bad) {
      expect(kAgentSystemPrompt, isNot(contains(fragment)),
          reason: '守则3 旧长嵌套句复辟：$fragment');
    }
  });

  test('T6 守则8 短句字面契约（verbatim 锁）', () {
    const expected = <String>[
      '8. 回复措辞：分类统计用「找到 X 类 Y 张」格式。例：「找到连拍 3 组共 42 张、语义相似 5 组共 18 张」。',
      '单组展示用「上面第 N 张」指代。不报编号。',
      '看全声明用「已查看全部 X 张」。',
      '有后续动作建议时调 suggest_action。回复末尾小字展示建议内容。建议内容不写进正文。',
      '用户提出诉求时用出卡响应（守则1）。没提出的动作不口头招揽。「需要的话我可以帮你…」式散文推销句禁止。',
    ];
    for (final line in expected) {
      expect(kAgentSystemPrompt, contains(line), reason: '守则8 短句缺失：$line');
    }
  });

  test('T6 守则8 旧长嵌套句禁复辟（known-bad 锁）', () {
    const bad = <String>[
      '8. 回复措辞：(a) 分类统计用',
      '；(b) 单组展示用「上面第 N 张」指代，不报编号；(c) 看全声明用',
      '；(d) 有后续动作建议时调 suggest_action（回复末尾小字展示，建议内容不写进正文）',
    ];
    for (final fragment in bad) {
      expect(kAgentSystemPrompt, isNot(contains(fragment)),
          reason: '守则8 旧长嵌套句复辟：$fragment');
    }
  });

  test('守则 1：清理诉求直接出确认卡（2026-10-07 真机：换措辞不调清理工具）',
      () {
    expect(kAgentSystemPrompt, contains('卡即征询'));
    expect(kAgentSystemPrompt, contains('不要只口头问要不要清理'));
  });

  test('守则9：能力边界清单存在且含降级话术', () {
    expect(kAgentSystemPrompt, contains('这个功能目前不支持'));
    expect(kAgentSystemPrompt, contains('视频编辑'));
    // 人脸识别已从不支持列表移除（2026-10-18 批3）
    expect(kAgentSystemPrompt, isNot(contains('人脸识别与人脸分组')));
    // f4b8c97 锁不破：守则9 不引入示例 id
    expect(kAgentSystemPrompt, isNot(contains('p0123')));
  });

  test('守则10：人物工具指引存在', () {
    expect(kAgentSystemPrompt, contains('list_people'));
    expect(kAgentSystemPrompt, contains('name_person'));
    expect(kAgentSystemPrompt, contains('find_photos_by_person'));
  });

  test('守则13：内容性结论建立在已读内容上；同时段同域默认同组', () {
    expect(kAgentSystemPrompt, contains('13. 内容性结论必须建立在已读内容（图片或 OCR 全文）之上'));
    expect(kAgentSystemPrompt, contains('同时段、同域的候选默认属于同一组'));
    expect(kAgentSystemPrompt, contains('不得凭簇名或标签排除未读候选'));
  });

  test('守则 1 与守则 6 关键句在位', () {
    expect(kAgentSystemPrompt, contains('删除照片只走 propose_cleanup 提案，绝不直接删'));
    expect(kAgentSystemPrompt, contains('create_album/add_to_album 直接执行'));
    expect(kAgentSystemPrompt, isNot(contains('写操作只能 organize')));
    expect(kAgentSystemPrompt, contains('中文回复；工具结果被截断时明说'));
  });

  test('守则 10：未命名人物用称呼，不再写编号指代', () {
    expect(kAgentSystemPrompt, contains('未命名人物用「人物N」称呼'));
    expect(kAgentSystemPrompt, contains('或用户提到的称呼/名字'));
    expect(kAgentSystemPrompt, isNot(contains('未命名的用编号指代')));
    expect(kAgentSystemPrompt, isNot(contains('用户提到的编号')));
  });

  test('守则3 含文件名识别指引（零 id 示例）', () {
    expect(kAgentSystemPrompt, contains('文件名'));
    expect(kAgentSystemPrompt, contains('query_photos'));
    expect(kAgentSystemPrompt, isNot(contains('p0123'))); // f4b8c97 锁
  });

  test('守则9：分享/相册确认卡措辞（B3 U3，能力声明与工具面对齐）', () {
    // 旧清单句「把照片发送给他人」摘除（share_photos 工具面已补准）
    expect(kAgentSystemPrompt, isNot(contains('把照片发送给他人')));
    expect(kAgentSystemPrompt, contains('share_photos 选图出确认卡'));
    expect(kAgentSystemPrompt, contains('系统分享面板'));
    expect(kAgentSystemPrompt, contains('你不自动发送、不经网络传输照片'));
    expect(kAgentSystemPrompt, contains('删除相册、把照片移出相册走确认卡'));
  });

  test('守则6：未实际验证的事不说已验证（P2 诚实汇报词面补齐）', () {
    // 守则13 管内容结论是否建立在已读内容（证据门）；本例只锁「已验证」词面不得虚报，二者不重复。
    expect(kAgentSystemPrompt, contains('未实际验证的事不说已验证'));
  });
}
