/// 事件 DAO 测试（v15 name_src + VLM 名继承匹配）。
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/event_dao.dart';

EventRow _row(String key, String cid,
    {String? name, String nameSrc = 'fallback', int n = 1}) {
  return EventRow(
    eventKey: key,
    clusterId: cid,
    name: name,
    nameSrc: nameSrc,
    category: '其他',
    n: n,
    startMs: 0,
    endMs: 0,
    spanHours: 0,
  );
}

void main() {
  late File dbFile;
  Directory? tmpDir;
  late AppDatabase db;

  setUp(() {
    tmpDir = Directory.systemTemp.createTempSync('event_dao_test');
    dbFile = File('${tmpDir!.path}/album.db');
    db = AppDatabase.openAt(dbFile);
  });

  tearDown(() {
    db.close();
    tmpDir?.deleteSync(recursive: true);
  });

  test('schema：event.name_src 列存在 + user_version 最新', () {
    final cols = db.db
        .select('PRAGMA table_info(event)')
        .map((r) => r['name'] as String)
        .toSet();
    expect(cols, contains('name_src'));
    final uv = db.db.select('PRAGMA user_version').first.values.first as int;
    expect(uv, AppDatabase.schemaVersion);
  });

  test('replaceAll 落 name_src；updateName 标记 vlm 且不动其他列', () {
    db.eventDao.replaceAll(
      [_row('c1_e0', 'c1', name: '簇名兜底'), _row('c1_e1', 'c1', name: 'x')],
      [('p1', 'c1_e0', 'exif'), ('p2', 'c1_e1', 'exif')],
      [],
    );
    db.eventDao.updateName('c1_e0', '青岛海边之旅');
    final rows = {for (final r in db.eventDao.listEvents()) r.eventKey: r};
    expect(rows['c1_e0']!.name, '青岛海边之旅');
    expect(rows['c1_e0']!.nameSrc, 'vlm');
    // 只动 name/name_src：其余列原样。
    expect(rows['c1_e0']!.clusterId, 'c1');
    expect(rows['c1_e0']!.category, '其他');
    expect(rows['c1_e0']!.n, 1);
    // 未改名的行保持 fallback。
    expect(rows['c1_e1']!.nameSrc, 'fallback');
  });

  test('loadVlmEvents：只取 vlm 行且带成员集', () {
    db.eventDao.replaceAll(
      [_row('c1_e0', 'c1', name: '旧名'), _row('c2_e0', 'c2', name: '簇名')],
      [('p1', 'c1_e0', 'exif'), ('p2', 'c1_e0', 'fn_ts'), ('p3', 'c2_e0', 'exif')],
      [],
    );
    db.eventDao.updateName('c1_e0', 'VLM名');
    final vlm = db.eventDao.loadVlmEvents();
    expect(vlm.length, 1);
    expect(vlm.single.name, 'VLM名');
    expect(vlm.single.clusterId, 'c1');
    expect(vlm.single.members, {'p1', 'p2'});
  });

  group('inheritVlmNames', () {
    test('成员不变（key 移位）→ 继承：核心场景', () {
      // 簇内新增更早的事件导致 e0→e1 移位，成员集不变。
      final m = EventDao.inheritVlmNames(
        oldVlm: [
          const VlmEventRecord(
              eventKey: 'c1_e0', clusterId: 'c1', name: 'VLM名',
              members: {'p1', 'p2', 'p3'}),
        ],
        newEvents: [
          ('c1_e0', 'c1', {'p9'}),
          ('c1_e1', 'c1', {'p1', 'p2', 'p3'}),
        ],
      );
      expect(m, {'c1_e1': 'VLM名'});
    });

    test('增员（超集）→ 继承', () {
      final m = EventDao.inheritVlmNames(
        oldVlm: [
          const VlmEventRecord(
              eventKey: 'c1_e0', clusterId: 'c1', name: 'VLM名',
              members: {'p1', 'p2'}),
        ],
        newEvents: [
          ('c1_e0', 'c1', {'p1', 'p2', 'p3', 'p4'}),
        ],
      );
      expect(m, {'c1_e0': 'VLM名'});
    });

    test('减员过半 → 不继承（本体变化回退兜底）', () {
      final m = EventDao.inheritVlmNames(
        oldVlm: [
          const VlmEventRecord(
              eventKey: 'c1_e0', clusterId: 'c1', name: 'VLM名',
              members: {'p1', 'p2', 'p3', 'p4'}),
        ],
        newEvents: [
          ('c1_e0', 'c1', {'p1'}),
        ],
      );
      expect(m, isEmpty);
    });

    test('减员未过半 → 继承（M5 软删个别成员不丢名）', () {
      final m = EventDao.inheritVlmNames(
        oldVlm: [
          const VlmEventRecord(
              eventKey: 'c1_e0', clusterId: 'c1', name: 'VLM名',
              members: {'p1', 'p2', 'p3', 'p4'}),
        ],
        newEvents: [
          ('c1_e0', 'c1', {'p1', 'p2', 'p3'}),
        ],
      );
      expect(m, {'c1_e0': 'VLM名'});
    });

    test('不同簇 → 不继承（换簇=语义变化）', () {
      final m = EventDao.inheritVlmNames(
        oldVlm: [
          const VlmEventRecord(
              eventKey: 'c1_e0', clusterId: 'c1', name: 'VLM名',
              members: {'p1', 'p2'}),
        ],
        newEvents: [
          ('c2_e0', 'c2', {'p1', 'p2'}),
        ],
      );
      expect(m, isEmpty);
    });

    test('两旧并一新 → 取旧成员多者', () {
      final m = EventDao.inheritVlmNames(
        oldVlm: [
          const VlmEventRecord(
              eventKey: 'c1_e0', clusterId: 'c1', name: '小旧名',
              members: {'p1', 'p2'}),
          const VlmEventRecord(
              eventKey: 'c1_e1', clusterId: 'c1', name: '大旧名',
              members: {'p3', 'p4', 'p5', 'p6'}),
        ],
        newEvents: [
          ('c1_e0', 'c1', {'p1', 'p2', 'p3', 'p4', 'p5', 'p6'}),
        ],
      );
      expect(m, {'c1_e0': '大旧名'});
    });

    test('一旧拆两新 → 仅交集过半那侧继承', () {
      final m = EventDao.inheritVlmNames(
        oldVlm: [
          const VlmEventRecord(
              eventKey: 'c1_e0', clusterId: 'c1', name: 'VLM名',
              members: {'p1', 'p2', 'p3', 'p4', 'p5'}),
        ],
        newEvents: [
          ('c1_e0', 'c1', {'p1', 'p2', 'p3', 'p9'}),
          ('c1_e1', 'c1', {'p4', 'p5'}),
        ],
      );
      expect(m, {'c1_e0': 'VLM名'});
    });
  });
}
