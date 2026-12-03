import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/agent/agent_tools.dart';
import 'package:juyue_album/features/agent/tool_share.dart';

import 'tool_query_test_helpers.dart' as h;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  late Directory tmp;
  late ToolDeps deps;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    tmp = Directory.systemTemp.createTempSync('tool_share_test');
    db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    deps = ToolDeps(db: db, search: h.noSearch());
    for (final id in ['p1', 'p2']) {
      db.photoMeta.upsert(PhotoMeta(
          id: id,
          path: '/tmp/$id.jpg',
          sha256: 's-$id',
          modality: MediaModality.photo,
          timeSource: TimeSource.exif,
          exifTime: DateTime(2026, 7, 16)));
    }
  });

  tearDown(() {
    db.close();
    tmp.deleteSync(recursive: true);
  });

  test('提案产出：shareProposal 带 id/mode，回执只含计数+固定中文', () async {
    final out = await sharePhotos({'photo_ids': ['p1', 'p2']}, deps);
    expect(out.shareProposal, isNotNull);
    expect(out.shareProposal!.photoIds, ['p1', 'p2']);
    expect(out.shareProposal!.mode, 'original');
    expect(out.shareProposal!.id, isNotEmpty);
    // 风控红线：回执只出现计数与固定中文，不回显真实路径
    expect(out.text, contains('2 张'));
    expect(out.text, isNot(contains('/tmp')));
  });

  test('重复 id 去重保序（卡面计数不虚增）', () async {
    final out = await sharePhotos({'photo_ids': ['p1', 'p1', 'p2']}, deps);
    expect(out.shareProposal!.photoIds, ['p1', 'p2']);
  });

  test('空 ids/非数组/非字符串元素 → 校验错误', () async {
    expect((await sharePhotos({'photo_ids': <String>[]}, deps)).text,
        contains('校验错误'));
    expect((await sharePhotos({'photo_ids': 'p1'}, deps)).text,
        contains('校验错误'));
    expect((await sharePhotos({'photo_ids': [1]}, deps)).text,
        contains('校验错误'));
    expect((await sharePhotos({}, deps)).text, contains('校验错误'));
  });

  test('编造 id → 校验错误列出（禁止编造）', () async {
    final out = await sharePhotos({'photo_ids': ['p1', 'px']}, deps);
    expect(out.text, contains('校验错误'));
    expect(out.shareProposal, isNull);
  });

  test('上限=校验错误非截断（m2：20+1 整单拒绝）', () async {
    final ids = [for (var i = 0; i < kShareCap + 1; i++) 'x$i'];
    final out = await sharePhotos({'photo_ids': ids}, deps);
    expect(out.text, contains('上限 $kShareCap'));
    expect(out.shareProposal, isNull);
  });

  test('恰在上限内通过上限门（不存在的 id 落到存在性门）', () async {
    final ids = [for (var i = 0; i < kShareCap; i++) 'x$i'];
    final out = await sharePhotos({'photo_ids': ids}, deps);
    expect(out.text, contains('校验错误：以下 photo_id 不存在'));
  });

  test('注册面：schema maxItems=kShareCap 且 statusLabel 无「正在」包装', () {
    final def = buildAgentTools().firstWhere((t) => t.name == 'share_photos');
    final props = def.parameters['properties'] as Map<String, Object?>;
    final ids = props['photo_ids'] as Map<String, Object?>;
    expect(ids['maxItems'], kShareCap);
    expect(def.statusLabel, '选图分享');
  });
}
