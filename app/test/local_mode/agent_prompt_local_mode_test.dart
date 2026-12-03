import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:juyue_album/features/local_mode/active_mode.dart';
import 'package:juyue_album/features/agent/agent_prompt.dart';
import 'package:juyue_album/features/agent/agent_tools.dart';
import 'package:juyue_album/features/agent/tool_impl_search.dart';
import 'package:juyue_album/features/search/search_service.dart';
import 'package:juyue_album/features/search/time_query.dart' show TimeWindow;
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/domain/photo_meta.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Agent local mode prompt + empty state', () {
    late AppDatabase db;
    late Directory tmp;

    setUp(() {
      SharedPreferences.setMockInitialValues({});
      tmp = Directory.systemTemp.createTempSync('agent_prompt_local_test');
      db = AppDatabase.openAt(
          File('${tmp.path}${Platform.pathSeparator}album.db'));
    });

    tearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });

    test('本地档 prompt 含「本地模式：照片不出端」整句', () async {
      await ActiveModePrefs.setActiveMode(ActiveMode.local);
      final prompt = await buildAgentSystemPrompt();
      expect(prompt, contains('本地模式：照片不出端'));
    });

    test('云端档 prompt 不含本地模式后缀', () async {
      await ActiveModePrefs.setActiveMode(ActiveMode.cloud);
      final prompt = await buildAgentSystemPrompt();
      expect(prompt, isNot(contains('本地模式：照片不出端')));
    });

    test('本地档 search_photos 描述含「本地语义检索」', () async {
      await ActiveModePrefs.setActiveMode(ActiveMode.local);
      final mode = await ActiveModePrefs.current();
      final tools = buildAgentTools(mode: mode);
      final searchTool = tools.firstWhere((t) => t.name == 'search_photos');
      expect(searchTool.description, contains('本地语义检索'));
    });

    test('云端档 search_photos 描述不含「本地语义检索」', () async {
      await ActiveModePrefs.setActiveMode(ActiveMode.cloud);
      final mode = await ActiveModePrefs.current();
      final tools = buildAgentTools(mode: mode);
      final searchTool = tools.firstWhere((t) => t.name == 'search_photos');
      expect(searchTool.description, isNot(contains('本地语义检索')));
    });

    test('no_result verdict → 中文空态文案「未找到相关照片」', () async {
      // 空库快退优先（B1-2），补一张合成活行使原断言继续命中。
      db.photoMeta.upsert(const PhotoMeta(
        id: 'nrKeep', path: '/x/nrKeep.jpg', sha256: 'sha_nrKeep',
        modality: MediaModality.photo,
      ));
      final deps = ToolDeps(db: db, search: _NoResultSearch());
      final result = await searchPhotos({'query': '不存在的照片'}, deps);
      expect(result.text, contains('未找到相关照片'));
    });
  });
}

class _NoResultSearch implements PhotoSearch {
  @override
  Future<SearchResult> search(String query,
      {String? seatMode, List<TimeWindow>? extraTimeWindows}) async {
    return const SearchResult(
      query: 'test',
      verdict: 'no_result',
      items: [],
      imagesSent: 0,
      cacheHits: 0,
      tier: 'vector_only',
      degraded: false,
      mode: 'local',
    );
  }

  @override
  Future<SearchResult> searchByVector(Float32List qv,
          {String space = 'visual'}) async =>
      throw StateError('本测试不应触发图搜图');
}
