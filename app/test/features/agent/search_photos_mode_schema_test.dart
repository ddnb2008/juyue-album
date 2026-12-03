import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/features/agent/tool_impl_search.dart';
import 'package:juyue_album/features/local_mode/active_mode.dart';

void main() {
  test('search_photos schema 含 mode 参数+四枚举+例子', () {
    final tool = searchAndDupToolsForMode(ActiveMode.cloud).firstWhere((t) => t.name == 'search_photos');
    final props = tool.parameters['properties'] as Map<String, dynamic>;
    expect(props.containsKey('mode'), isTrue, reason: 'schema 必须有 mode 参数');
    final modeDef = props['mode'] as Map<String, dynamic>;
    expect(modeDef['enum'], containsAll(['auto', 'text', 'visual', 'balanced']));
    final desc = modeDef['description'] as String;
    expect(desc, contains('auto'));
    expect(desc, contains('text'));
    expect(desc, contains('visual'));
    expect(desc, contains('balanced'));
  });

  test('search_photos query 描述提示用内容名词，勿用任务词', () {
    final tool = searchAndDupToolsForMode(ActiveMode.cloud).firstWhere((t) => t.name == 'search_photos');
    final props = tool.parameters['properties'] as Map<String, dynamic>;
    final desc = (props['query'] as Map<String, dynamic>)['description'] as String;
    expect(desc, contains('内容名词'));
    expect(desc, contains('勿用任务词'));
  });
}
