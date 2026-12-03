/// 半径门丢名审计账目（b3-cluster-radius-gate T6 / R3-F2）：
/// 每次全量重聚把 DAO 的 [NameLossEvent] 逐条追加成一行 JSONL，
/// 落在应用文档目录 `radius_gate_audit/name_loss.jsonl`。
///
/// 账目只写 cid/名字长度/五值 reason/域前缀/runId/时间戳，
/// **绝不写真实簇名、照片内容、文件名或 OCR 原文**（红线13 风控）。
/// 写失败只记日志，绝不阻断聚类落库。
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../../core/db/cluster_dao.dart';

/// 丢名原因五值枚举（与 [NameLossEvent.reason] 同口径）。
/// 第五值 conflict-retention-loser 为 T3 修环期新增（严格低留存冲突输家）。
const List<String> kNameLossReasons = [
  'ambiguous-retention-tie',
  'ambiguous-name-conflict',
  'conflict-retention-loser',
  'no-eligible-target',
  'name-taken',
];

class RadiusGateAuditLedger {
  const RadiusGateAuditLedger({
    Future<Directory> Function()? documentsDir,
  }) : _documentsDir = documentsDir ?? getApplicationDocumentsDirectory;

  final Future<Directory> Function() _documentsDir;

  static const String relativePath = 'radius_gate_audit/name_loss.jsonl';

  /// 每条事件独立一行追加；写失败 debugPrint 日志但不抛、不阻断聚类。
  Future<void> appendAll(List<NameLossEvent> events, String runId) async {
    if (events.isEmpty) return;
    try {
      final dir = await _documentsDir();
      final file = File('${dir.path}${Platform.pathSeparator}'
          'radius_gate_audit${Platform.pathSeparator}name_loss.jsonl');
      await file.parent.create(recursive: true);
      final sink = file.openWrite(mode: FileMode.append);
      try {
        final timestamp = DateTime.now().toIso8601String();
        for (final event in events) {
          sink.writeln(jsonEncode({
            ...event.toJson(),
            'runId': runId,
            'timestamp': timestamp,
          }));
        }
        await sink.flush();
      } finally {
        await sink.close();
      }
    } catch (e) {
      debugPrint('[album-cluster-radius] name-loss ledger 写入失败（不阻断聚类）: $e');
    }
  }
}
