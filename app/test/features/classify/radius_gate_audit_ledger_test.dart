/// RadiusGateAuditLedger 单测（R3-F2）：
/// 五值 reason 逐条 JSONL 落盘回读 1:1，零真实簇名；写失败不阻断。
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/cluster_dao.dart';
import 'package:juyue_album/features/classify/radius_gate_audit_ledger.dart';

void main() {
  test('appendAll 五值各一行，字段逐项相等且零真实簇名', () async {
    final dir = Directory.systemTemp.createTempSync('radius_ledger_test');
    addTearDown(() => dir.deleteSync(recursive: true));
    final ledger = RadiusGateAuditLedger(documentsDir: () async => dir);

    // 合成名（仅长度参与账目；下文断言账目不含任何名字字符串）。
    final syntheticNames = ['合成甲', '合成乙丙', '合成丁', '合成戊己', '合成庚'];
    final events = [
      for (var i = 0; i < kNameLossReasons.length; i++)
        NameLossEvent(
          cid: 'd${(i + 1).toString().padLeft(4, '0')}',
          nameLength: syntheticNames[i].length,
          reason: kNameLossReasons[i],
          prefix: 'd',
        ),
    ];
    await ledger.appendAll(events, 'run-001');
    await ledger.appendAll(events.sublist(0, 2), 'run-002');

    final file = File('${dir.path}${Platform.pathSeparator}'
        'radius_gate_audit${Platform.pathSeparator}name_loss.jsonl');
    final lines = file.readAsLinesSync().where((l) => l.isNotEmpty).toList();
    expect(lines.length, 7, reason: '每条事件恰一行，追加模式不清空');

    final all = <Map<String, Object?>>[];
    for (final line in lines) {
      final obj = jsonDecode(line) as Map<String, dynamic>;
      expect(obj.keys.toSet(), {
        'cid', 'nameLength', 'reason', 'prefix', 'runId', 'timestamp'
      });
      expect(kNameLossReasons, contains(obj['reason']));
      all.add(obj);
    }
    for (var i = 0; i < events.length; i++) {
      final row = all[i];
      expect(row['cid'], events[i].cid);
      expect(row['nameLength'], events[i].nameLength);
      expect(row['reason'], events[i].reason);
      expect(row['prefix'], events[i].prefix);
      expect(row['runId'], 'run-001');
    }
    expect(all[5]['runId'], 'run-002');
    expect(all[6]['runId'], 'run-002');
    final content = file.readAsStringSync();
    for (final name in syntheticNames) {
      expect(content.contains(name), isFalse, reason: '账目不得写入真实名/合成名原文');
    }
  });

  test('目录解析失败不抛（写失败不阻断聚类）', () async {
    final ledger = RadiusGateAuditLedger(
      documentsDir: () => throw StateError('no plugin binding'),
    );
    await ledger.appendAll([
      const NameLossEvent(
          cid: 'c0001', nameLength: 2, reason: 'name-taken', prefix: 'c')
    ], 'run-x');
    // 不抛即通过（失败只记 debugPrint）。
  });
}
