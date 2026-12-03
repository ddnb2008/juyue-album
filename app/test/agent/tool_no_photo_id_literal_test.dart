library;

// R1b-3（2026-11-26）：工具说明不得出现照片编号字面量——与提示词的编号双锁同款。
// 提示词已禁回显 pNNNN；工具描述/参数描述是模型的另一输入面，同样不能有诱饵。
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/features/agent/agent_tools.dart';
import 'package:juyue_album/features/local_mode/active_mode.dart';

final _pidLiteral = RegExp(r'p\d{4}');

/// 递归收集 parameters 树里所有 description 字符串。
void _collectDescriptions(Object? node, List<String> out) {
  if (node is Map) {
    node.forEach((k, v) {
      if (k == 'description' && v is String) out.add(v);
      _collectDescriptions(v, out);
    });
  } else if (node is Iterable) {
    for (final v in node) {
      _collectDescriptions(v, out);
    }
  }
}

void main() {
  for (final mode in ActiveMode.values) {
    test('$mode 工具描述与参数描述均不含照片编号字面量', () {
      final hits = <String>[];
      for (final tool in buildAgentTools(mode: mode)) {
        if (_pidLiteral.hasMatch(tool.description)) {
          hits.add('${tool.name}.description: ${tool.description}');
        }
        final descs = <String>[];
        _collectDescriptions(tool.parameters, descs);
        for (final d in descs) {
          if (_pidLiteral.hasMatch(d)) {
            hits.add('${tool.name}.parameters.description: $d');
          }
        }
      }
      expect(hits, isEmpty, reason: '工具说明不得出现 pNNNN 字面量（幻觉诱饵）：$hits');
    });
  }
}
