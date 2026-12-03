/// suggest_action 工具回归锁（scanbar-ux T10）：schema 注册形态、
/// handler 校验臂、纯映射/拼行函数。集成路径（事件→entry→渲染）在
/// test/ui/pages/assistant_t10_suggest_test.dart。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/features/agent/agent_tools.dart';
import 'package:juyue_album/features/search/search_service.dart'
    show SearchResult;
import 'package:juyue_album/features/search/time_query.dart'
    show TimeWindow;
import 'package:juyue_album/features/agent/tool_suggest.dart';
import 'package:juyue_album/features/agent/assistant_controller.dart'
    show suggestRowIndices, fmtSuggestIndices, buildSuggestLine, ImagesRow;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AppDatabase db;
  late Directory tmp;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('tool_suggest_test');
    db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
  });

  tearDown(() {
    db.close();
    tmp.deleteSync(recursive: true);
  });

  ToolDeps deps() => ToolDeps(
      db: db,
      search: _NoSearchStub());

  group('suggest_action 注册与 schema', () {
    test('buildAgentTools 含 suggest_action 且 wire 形态齐四必填参', () {
      final defs = buildAgentTools();
      final def = defs.where((d) => d.name == 'suggest_action').single;
      final wire = def.toWire();
      expect(wire['type'], 'function');
      final fn = wire['function'] as Map;
      final params = fn['parameters'] as Map;
      expect(params['required'],
          ['type', 'album_name', 'photo_ids', 'reason']);
      final props = params['properties'] as Map;
      expect((props['type'] as Map)['enum'], ['merge_into_album']);
      expect((props['photo_ids'] as Map)['maxItems'], kSuggestPhotoCap);
    });
  });

  group('suggest_action handler 校验', () {
    test('合法参数→返回建议数据，正文文本提示不重复写进正文', () async {
      final out = await suggestAction({
        'type': 'merge_into_album',
        'album_name': '海边精选',
        'photo_ids': ['p1', 'p2'],
        'reason': '同一场景',
      }, deps());
      expect(out.suggestAction, isNotNull);
      expect(out.suggestAction!.albumName, '海边精选');
      expect(out.suggestAction!.photoIds, ['p1', 'p2']);
      expect(out.suggestAction!.reason, '同一场景');
      // B2-3：回执只说展示/点击注入/由 organize 建册，不再谎称「已记录」。
      expect(out.text,
          '已生成建议行（仅展示；点建议行会注入一次性事实，由 organize 完成建册）：'
          '相册「海边精选」，共 2 张照片，最多展示 2 条。');
      expect(out.text, isNot(contains('已记录建议')));
    });

    test('photo_ids 去重保序', () async {
      final out = await suggestAction({
        'type': 'merge_into_album',
        'album_name': 'x',
        'photo_ids': ['p2', 'p1', 'p2'],
        'reason': 'r',
      }, deps());
      expect(out.suggestAction!.photoIds, ['p2', 'p1']);
    });

    for (final (label, args) in [
      ('type 越枚举', <String, dynamic>{
        'type': 'delete_all',
        'album_name': 'x',
        'photo_ids': ['p1'],
        'reason': 'r',
      }),
      ('album_name 空', <String, dynamic>{
        'type': 'merge_into_album',
        'album_name': '',
        'photo_ids': ['p1'],
        'reason': 'r',
      }),
      ('reason 空', <String, dynamic>{
        'type': 'merge_into_album',
        'album_name': 'x',
        'photo_ids': ['p1'],
        'reason': '',
      }),
      ('photo_ids 空', <String, dynamic>{
        'type': 'merge_into_album',
        'album_name': 'x',
        'photo_ids': <String>[],
        'reason': 'r',
      }),
      ('photo_ids 非字符串元素', <String, dynamic>{
        'type': 'merge_into_album',
        'album_name': 'x',
        'photo_ids': [1, 2],
        'reason': 'r',
      }),
    ]) {
      test('校验错误臂：$label', () async {
        final out = await suggestAction(args, deps());
        expect(out.suggestAction, isNull);
        expect(out.text, contains('校验错误'));
      });
    }

    test('超上限运行时门：${kSuggestPhotoCap + 1} 张拒', () async {
      final out = await suggestAction({
        'type': 'merge_into_album',
        'album_name': 'x',
        'photo_ids': [
          for (var i = 0; i <= kSuggestPhotoCap; i++) 'p$i'
        ],
        'reason': 'r',
      }, deps());
      expect(out.suggestAction, isNull);
      expect(out.text, contains('上限'));
    });
  });

  group('引用映射纯函数', () {
    final row = ImagesRow(['a', 'b', 'c', 'd']);
    test('全命中→1-based 序号', () {
      expect(suggestRowIndices(['b', 'c'], row), [2, 3]);
      expect(suggestRowIndices(['a'], row), [1]);
    });
    test('任一未命中/无图行→null（整条走回退）', () {
      expect(suggestRowIndices(['b', 'x'], row), isNull);
      expect(suggestRowIndices(['a'], null), isNull);
    });
    test('连续段与离散段措辞', () {
      expect(fmtSuggestIndices([2]), '上面第 2 张');
      expect(fmtSuggestIndices([2, 3, 4]), '上面第 2-4 张');
      expect(fmtSuggestIndices([2, 5]), '上面第 2、5 张');
      expect(fmtSuggestIndices([1, 2, 5, 6, 9]), '上面第 1-2、5-6、9 张');
    });
    test('整行组装', () {
      expect(
          buildSuggestLine(
              refLabel: '上面第 1-2 张', albumName: '海边精选', reason: '同一场景'),
          '可把上面第 1-2 张合并成相册『海边精选』 · 同一场景');
    });
  });
}

class _NoSearchStub implements PhotoSearch {
  @override
  Future<SearchResult> search(String query,
      {String? seatMode, List<TimeWindow>? extraTimeWindows}) async =>
      throw UnimplementedError();

  @override
  Future<SearchResult> searchByVector(Float32List qv,
      {String space = 'visual'}) async =>
      throw UnimplementedError();
}
