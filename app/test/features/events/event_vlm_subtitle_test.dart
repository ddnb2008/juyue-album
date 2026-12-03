// juyue_album/test/features/events/event_vlm_subtitle_test.dart
/// VLM 命名副标题测试（2026-09-18）：evtidx 阶段必须可见——
/// 「命名完成还在转」的根因是阶段 D 无展示。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/features/events/event_vlm_controller.dart';

void main() {
  test('evtidx 阶段：显示索引重建文案', () {
    expect(
      eventVlmSubtitle(const EventVlmState(
          phase: EventVlmPhase.running,
          stage: 'evtidx',
          done: 200,
          total: 200)),
      contains('事件索引重建中'),
    );
  });

  test('簇阶段：显示簇进度（total 未定前只显示计数）', () {
    expect(
      eventVlmSubtitle(const EventVlmState(
          phase: EventVlmPhase.running, stage: 'clusters', done: 3, total: 0)),
      '簇命名中 3',
    );
    expect(
      eventVlmSubtitle(const EventVlmState(
          phase: EventVlmPhase.running, stage: 'clusters', done: 3, total: 10)),
      '簇命名中 3/10',
    );
  });

  test('事件阶段：显示事件进度', () {
    expect(
      eventVlmSubtitle(const EventVlmState(
          phase: EventVlmPhase.running,
          stage: 'events',
          done: 15,
          total: 200)),
      '事件命名中 15/200',
    );
  });

  test('事件阶段：多主题段跳过数展示（v3 适配 2026-09-25）', () {
    expect(
      eventVlmSubtitle(const EventVlmState(
          phase: EventVlmPhase.running,
          stage: 'events',
          done: 15,
          total: 200,
          skipped: 12)),
      '事件命名中 15/200（跳过 12 多主题段）',
    );
    // skipped=0 时不带后缀（旧文案不变）。
    expect(
      eventVlmSubtitle(const EventVlmState(
          phase: EventVlmPhase.running, stage: 'events', done: 1, total: 5))
          .contains('跳过'),
      isFalse,
    );
  });

  test('运行态失败数必须可见（#314：done 含失败项，不得伪装全成）', () {
    expect(
      eventVlmSubtitle(const EventVlmState(
          phase: EventVlmPhase.running,
          stage: 'events',
          done: 100,
          total: 100,
          failed: 10)),
      '事件命名中 100/100（失败 10）',
    );
    // 失败+跳过并存。
    expect(
      eventVlmSubtitle(const EventVlmState(
          phase: EventVlmPhase.running,
          stage: 'events',
          done: 90,
          total: 100,
          failed: 10,
          skipped: 12)),
      '事件命名中 90/100（失败 10，跳过 12 多主题段）',
    );
    // 簇阶段同口径。
    expect(
      eventVlmSubtitle(const EventVlmState(
          phase: EventVlmPhase.running,
          stage: 'clusters',
          done: 8,
          total: 10,
          failed: 2)),
      '簇命名中 8/10（失败 2）',
    );
  });

  test('非运行态：显示说明文案', () {
    for (final p in [EventVlmPhase.idle, EventVlmPhase.done, EventVlmPhase.error]) {
      expect(eventVlmSubtitle(EventVlmState(phase: p)), contains('两阶段'));
    }
  });

  test('局部失败与本地档拒跑：文案分明（2026-11-13）', () {
    expect(
      eventVlmSubtitle(
          const EventVlmState(phase: EventVlmPhase.error, failed: 2)),
      contains('失败 2 项'),
    );
    expect(
      eventVlmSubtitle(
          const EventVlmState(phase: EventVlmPhase.done, failed: 1)),
      contains('可重试补名'),
    );
    final s = eventVlmSubtitle(const EventVlmState(localSkipped: true));
    expect(s, contains('本地模式不进行云端命名'));
    expect(s.contains('失败'), isFalse);
  });

}