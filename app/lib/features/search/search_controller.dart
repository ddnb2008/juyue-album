/// S3 检索控制器（Riverpod）。
///
/// 持有 SearchService 实例（含 LRU/语料缓存，跨 query 复用），
/// API key 注入同 vectorize（设置页/调试通道），预算日滚动
/// （SharedPreferences 持久化 used/日期）。
library;

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/config/api_keys.dart';
import '../../core/config/app_config.dart';
import '../../core/db/app_database.dart';
import '../../data/embedding/tongyi_embedding.dart';
import '../../data/llm/no_result_judge.dart';
import '../../features/local_mode/local_retrieval_factory.dart';
import '../../features/scan/ingest_controller.dart';
import 'search_service.dart';
import 'time_query.dart' show TimeWindow;

class SearchState {
  const SearchState({
    this.phase = SearchPhase.idle,
    this.result,
    this.error,
    this.budgetUsed = 0,
    this.budgetLimit = AppConfig.dailyImageBudget,
  });

  final SearchPhase phase;
  final SearchResult? result;
  final String? error;
  final int budgetUsed;
  final int budgetLimit;

  SearchState copyWith({
    SearchPhase? phase,
    SearchResult? result,
    String? error,
    int? budgetUsed,
    int? budgetLimit,
  }) =>
      SearchState(
        phase: phase ?? this.phase,
        result: result ?? this.result,
        error: error,
        budgetUsed: budgetUsed ?? this.budgetUsed,
        budgetLimit: budgetLimit ?? this.budgetLimit,
      );
}

enum SearchPhase { idle, running, done, error }

class AlbumSearchController extends Notifier<SearchState> {
  String? _judgeKey;
  SearchService? _service;
  ImageBudget? _budget;

  @override
  SearchState build() {
    // 切档失效时 Notifier 实例会复用，旧库绑定的检索服务与预算须同步清空。
    _service = null;
    _budget = null;
    return const SearchState();
  }

  void setKeys({
    String? judgeKey,
  }) {
    // 传空串 = 显式清除（回退开发档）；传 null = 不动。
    if (judgeKey != null) {
      _judgeKey = judgeKey.isEmpty ? null : judgeKey;
      _service = null;
    }
  }


  String _mode = 'v21';

  /// 检索链模式：'v21'（双通道链，默认）| 'v3'（簇折叠+代表窗验，回退）。
  /// 非法值（含旧 'v2'）归一到默认。
  void setMode(String m) => _mode = m == 'v3' ? m : 'v21';

  Future<void> search(String query,
      {String? mode, List<TimeWindow>? timeWindows}) async {
    // 零宽字符过滤（U+200B-U+200F, U+FEFF, U+202A-U+202E）
    final zeroWidth = RegExp('[\u200B-\u200F\uFEFF\u202A-\u202E]');
    final cleaned = query.replaceAll(zeroWidth, '').trim();
    if (state.phase == SearchPhase.running || cleaned.isEmpty) return;
    state = state.copyWith(phase: SearchPhase.running, result: null);
    debugPrint('[album-search] start query_len=${cleaned.length}');
    try {
      // judge key 解析优先级：设置页自定义（内存）→ SP 持久化 → 开发档。
      // #53：SP 通道死时异常必须落既有 catch → error 相位，不能在 try 外裸抛。
      if (_judgeKey == null) {
        final keys = await ApiKeysStore.load();
        _judgeKey = keys['judge']!.isNotEmpty ? keys['judge'] : null;
      }
      final db = await ref.read(appDatabaseProvider.future);
      // 预算总开关关闭时不装载（budget=null → service 预算点全跳过）。
      final budget = AppConfig.enableImageBudget ? await _loadBudget(db) : null;
      final svc = _service ??= SearchService(
        db: db,
        embedder: TongyiEmbeddingClient(),
        judge: NoResultJudge(
            apiKey: _judgeKey ?? AppConfig.defaultJudgeKey),
        budget: budget,
        // OCR v3 通道 key（此前漏传 → ocrQv 恒 null → textual 意图被
        // intent guard 强制 visual，OCR 注入/标签通道全停——真机日志
        // 「intent guard: textual but OCR empty」实证；管线链 3 处都传）。
        ocrEmbKey: AppConfig.defaultTextEmbKey,
        localRunnerFactory: buildLocalRetrievalRunner,
      );
      final r = await svc.search(query,
          mode: mode ?? _mode,
          extraTimeWindows: timeWindows);
      if (budget != null) {
        await _persistBudget(budget);
        state = state.copyWith(
          phase: SearchPhase.done,
          result: r,
          budgetUsed: budget.used,
        );
      } else {
        state = state.copyWith(phase: SearchPhase.done, result: r);
      }
      debugPrint('[album-search] done verdict=${r.verdict} '
          'kept=${r.items.length} imgs=${r.imagesSent} '
          'cacheHits=${r.cacheHits} tier=${r.tier} degraded=${r.degraded} '
          'mode=${r.mode}');
      for (final it in r.items.take(16)) {
        debugPrint('[album-kept] ${it.score.toStringAsFixed(3)} '
            '${it.photoId} src=${it.source}');
      }
    } catch (e) {
      state = state.copyWith(phase: SearchPhase.error, error: e.toString());
      // 401/网络诊断：打出错请求的完整 URI（定位是哪个服务拒绝）。
      if (e is DioException) {
        debugPrint('[album-search] failed uri=${e.requestOptions.uri}');
        debugPrint('[album-search] resp body=${e.response?.data}');
      }
      debugPrint('[album-search] error $e');
    }
  }

  Future<ImageBudget> _loadBudget(AppDatabase db) async {
    if (_budget != null) return _budget!;
    final sp = await SharedPreferences.getInstance();
    final today = DateTime.now();
    final dayKey = '${today.year}-${today.month.toString().padLeft(2, '0')}-'
        '${today.day.toString().padLeft(2, '0')}';
    final savedDay = sp.getString('search_budget_day');
    final savedUsed = sp.getInt('search_budget_used') ?? 0;
    final used = savedDay == dayKey ? savedUsed : 0;
    final b = ImageBudget(dailyLimit: AppConfig.dailyImageBudget)
      ..consume(used);
    _budget = b;
    return b;
  }

  Future<void> _persistBudget(ImageBudget b) async {
    final sp = await SharedPreferences.getInstance();
    await sp.setInt('search_budget_used', b.used);
    await sp.setString('search_budget_day',
        DateTime.now().toIso8601String().substring(0, 10));
  }
}

final albumSearchControllerProvider =
    NotifierProvider<AlbumSearchController, SearchState>(
  AlbumSearchController.new,
);