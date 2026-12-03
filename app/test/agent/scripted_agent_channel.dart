import 'dart:async';

import 'package:juyue_album/data/llm/agent_client.dart';

/// 测试共享脚本通道（assistant/agent 测试地基）：按「批次/抛点/门」三分自由度参数化。
///
/// - `batches`：每轮 streamChat 依次 yield 一个批次（内层 list = 该轮的全部帧），
///   耗尽后恒 yield 空流。
/// - `throwOn`：从第几轮（1-based，含）起每轮抛 `throwWith`；null = 永不抛。
/// - `gateBefore`：轮号 → 该轮 yield 前先 await 的门（Completer）。
/// - `recordCallsTo`：传入外部列表时，每轮把入参 messages 追加进去（调用面断言用）。
class ScriptedAgentChannel implements AgentChannel {
  ScriptedAgentChannel({
    this.batches = const [],
    this.throwOn,
    this.throwWith,
    Map<int, Completer<void>>? gateBefore,
    List<List<WireMessage>>? recordCallsTo,
  }) : _gateBefore = gateBefore ?? const {},
       _calls = recordCallsTo;

  /// 整份脚本作单一批次：第一轮 streamChat 一次性 yield 全部事件
  /// （assistant controller 测试既有 _ScriptedChannel idiom）。
  ScriptedAgentChannel.single(List<AgentStreamEvent> script)
    : this(batches: [script]);

  final List<List<AgentStreamEvent>> batches;
  final int? throwOn;
  final Object? throwWith;
  final Map<int, Completer<void>> _gateBefore;
  final List<List<WireMessage>>? _calls;
  var _i = 0;

  @override
  Stream<AgentStreamEvent> streamChat({
    required List<WireMessage> messages,
    required List<Map<String, Object?>> tools,
  }) async* {
    _calls?.add(messages);
    final call = _i + 1; // 1-based 轮号
    _i++;
    if (throwOn != null && call >= throwOn!) {
      throw throwWith!;
    }
    final gate = _gateBefore[call];
    if (gate != null) {
      await gate.future;
    }
    if (call <= batches.length) {
      for (final ev in batches[call - 1]) {
        yield ev;
      }
    }
  }
}

/// 每事件独占一轮的批次形态（agent_loop 测试既有 _ScriptedChannel idiom：
/// 一次 streamChat 恰好 yield 一个事件）。
List<List<AgentStreamEvent>> oneEach(List<AgentStreamEvent> events) => [
  for (final e in events) [e],
];

/// done 终帧构造（agent_loop 测试既有 _resp idiom 收编：文本 + 可选工具调用）。
AgentStreamEvent resp({
  String? content,
  List<({String id, String name, String arguments})>? toolCalls,
}) => AgentStreamEvent(
  done: AgentCompletion(content, [
    if (toolCalls != null)
      for (final t in toolCalls) AgentToolCall(t.id, t.name, t.arguments),
  ]),
);
