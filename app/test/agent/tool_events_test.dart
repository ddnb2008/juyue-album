/// T5（2026-11-14）：list_events / list_memories 只读工具。
/// 假 DB 测格式、空态、注册计数（16→18；T6 起 19，计数锁随注册版本化）。
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/event_dao.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/agent/agent_tools.dart';

import 'tool_query_test_helpers.dart' as h;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  late Directory tmp;
  late ToolDeps deps;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    tmp = Directory.systemTemp.createTempSync('tool_events_test');
    db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    deps = ToolDeps(db: db, search: h.noSearch());
  });

  tearDown(() {
    db.close();
    tmp.deleteSync(recursive: true);
  });

  Future<ToolOutcome> call(String name) {
    final def = buildAgentTools().firstWhere((t) => t.name == name);
    return def.handler({}, deps);
  }

  PhotoMeta photo(String id, DateTime exif) => PhotoMeta(
        id: id,
        path: '/tmp/$id.jpg',
        sha256: 'sha-$id',
        modality: MediaModality.photo,
        timeSource: TimeSource.exif,
        exifTime: exif,
      );

  test('list_events：事件与旅行行格式（编号|名称|张数|起止|命名来源）', () async {
    db.eventDao.replaceAll([
      EventRow(
          eventKey: 'seg_2026_05',
          clusterId: 'c1',
          name: '海边',
          category: 'daily',
          n: 45,
          startMs: DateTime(2026, 5, 1).millisecondsSinceEpoch,
          endMs: DateTime(2026, 5, 3).millisecondsSinceEpoch,
          spanHours: 48,
          nameSrc: 'vlm'),
      EventRow(
          eventKey: 'seg_2026_06',
          clusterId: 'c2',
          category: 'daily',
          n: 8,
          startMs: DateTime(2026, 6, 1).millisecondsSinceEpoch,
          endMs: DateTime(2026, 6, 1).millisecondsSinceEpoch,
          spanHours: 2),
    ], [], [
      TravelRow(
          travelId: 'travel_20260501_海边',
          name: '青岛之行',
          n: 45,
          startMs: DateTime(2026, 5, 1).millisecondsSinceEpoch,
          endMs: DateTime(2026, 5, 3).millisecondsSinceEpoch,
          memberKeys: 'seg_2026_05'),
    ]);
    final out = await call('list_events');
    expect(out.text, contains('共 2 个事件'));
    expect(out.text, contains('seg_2026_05 | 海边 | 45 张 | 2026-05-01 ~ 2026-05-03 | 看图命名'));
    // 无名事件：未命名 + 兜底命名标签。
    expect(out.text, contains('seg_2026_06 | 未命名 | 8 张 | 2026-06-01 ~ 2026-06-01 | 兜底命名'));
    expect(out.text, contains('共 1 次旅行'));
    expect(out.text, contains('travel_20260501_海边 | 青岛之行 | 45 张 | 2026-05-01 ~ 2026-05-03'));
  });

  test('list_events：空库友好提示（对齐 list_people 空态措辞）', () async {
    final out = await call('list_events');
    expect(out.text, contains('还没有达到聚合门槛的事件：每天至少 4 张照片才会形成事件'));
    expect(out.text, contains('相册页扫描入库或继续积累照片'));
    expect(out.text, isNot(contains('设置里')));
  });

  test('list_memories：N 年前的今天分组与抽样缩略图', () async {
    final now = DateTime.now();
    final anchor2 = DateTime(now.year - 2, now.month, now.day);
    final anchor1 = DateTime(now.year - 1, now.month, now.day);
    db.photoMeta.upsert(photo('m1', anchor2));
    db.photoMeta.upsert(photo('m2', anchor2));
    db.photoMeta.upsert(photo('m3', anchor2));
    db.photoMeta.upsert(photo('m4', anchor2));
    db.photoMeta.upsert(photo('m5', anchor1));
    // 窗口外（今天/上月）不入组。
    db.photoMeta.upsert(photo('m6', now));
    final out = await call('list_memories');
    expect(out.text, contains('2 年前的今天 · 4 张'));
    expect(out.text, contains('1 年前的今天 · 1 张'));
    expect(out.text, isNot(contains('0 年前的今天')));
    // 抽样=每卡 3 张惯例：4 张组出 3，1 张组出 1；组序=1 年前在前。
    expect(out.showPhotoIds, ['m5', 'm1', 'm2', 'm3']);
  });

  test('list_memories：空态友好提示', () async {
    final out = await call('list_memories');
    expect(out.text, contains('今日回忆'));
    expect(out.text, contains('暂无'));
    expect(out.text, contains(
        '暂无「今日回忆」：最近三年还没有同一天的照片；至少一年前的同日照片才会形成回忆。'));
  });

  test('注册计数 21（16→18→T6 起 +1→B3 U1 +share_photos→T10 +suggest_action）且两只工具在册', () {
    final tools = buildAgentTools();
    expect(tools.length, 21);
    expect(tools.where((t) => t.name == 'list_events'), hasLength(1));
    expect(tools.where((t) => t.name == 'list_memories'), hasLength(1));
    // 只读工具：无参数、无提案通道。
    for (final name in ['list_events', 'list_memories']) {
      final t = tools.firstWhere((t) => t.name == name);
      expect(t.parameters['properties'], isEmpty);
    }
  });
}
