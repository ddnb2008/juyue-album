import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/features/agent/agent_prompt.dart';

void main() {
  test('守则含 query 短关键词句', () {
    expect(
      kAgentSystemPrompt,
      contains('query 填提炼后的短关键词'),
    );
    expect(
      kAgentSystemPrompt,
      contains('不要塞用户原句'),
    );
  });
}
