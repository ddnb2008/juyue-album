/// A4（2026-11-22）：首扫流式 dedup1-before-enrich 门。
///
/// 门放在队列的单一写手（ingest 页提交回调）里，48 个 worker 槽位不改：
/// pHash 近重复（H≤AppConfig.dedupPhashMax，复用 hammingDistance 真源）
/// 成员 DEFER 出队，keeper 仍立即 enrich；会话收尾按 keeper 完成/跳过
/// 状态解析——能解析的成员走既有 applyDedupMemberCopies 拷贝，解析不出
/// 的成员回队由 DB todo 自愈，绝不静默丢照片。零 schema、零跨会话状态。
library;

import 'package:juyue_album/core/config/app_config.dart';
import 'package:juyue_album/core/utils/math_ext.dart';

class StreamDedupGate {
  StreamDedupGate({int? phashMax})
      : _phashMax = phashMax ?? AppConfig.dedupPhashMax;

  final int _phashMax;
  final Map<String, int> _seenHashes = <String, int>{};
  final Map<String, String> _deferredKeepers = <String, String>{};

  /// 已延期待 keeper 结算的 id（按页提交顺序）。
  List<String> get deferredIds => _deferredKeepers.keys.toList(growable: false);

  /// 增量判定一个新 id。nearDup=true ⇒ 成员延期，keeperId 指向已见代表；
  /// 否则把自身登记为 keeper 并立即入队。
  ({String keeperId, bool nearDup}) judge(String id, int? phash) {
    if (phash == null) return (keeperId: id, nearDup: false);
    for (final entry in _seenHashes.entries) {
      if (hammingDistance(entry.value, phash) <= _phashMax) {
        _deferredKeepers[id] = entry.key;
        return (keeperId: entry.key, nearDup: true);
      }
    }
    _seenHashes[id] = phash;
    return (keeperId: id, nearDup: false);
  }

  /// 收尾解析：keeper 已完成或在 skip 映射中 ⇒ 成员走拷贝路径；
  /// 否则回队（DB todo 自愈），保证 starvation 不成永久吞片。
  ({List<String> copyMemberIds, List<String> requeueIds}) resolve(
    Set<String> doneIds,
    Map<String, String> skipMap,
  ) {
    final copy = <String>[];
    final requeue = <String>[];
    for (final entry in _deferredKeepers.entries) {
      final keeper = entry.value;
      final root = skipMap[keeper] ?? keeper;
      if (doneIds.contains(root) || skipMap.containsKey(entry.key)) {
        copy.add(entry.key);
      } else {
        requeue.add(entry.key);
      }
    }
    return (copyMemberIds: copy, requeueIds: requeue);
  }

  void clear() {
    _seenHashes.clear();
    _deferredKeepers.clear();
  }
}
