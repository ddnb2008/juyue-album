/// 相册页直搜快车道（无 LLM）：AppBar 搜索图标 → 底部弹层，输入词秒级出
/// 网格结果。纯 UI 消费层——检索链（search_service/search_controller）零改动，
/// 只调 AlbumSearchController.search(query, timeWindows:) 并按 SearchPhase
/// 渲染：idle 提示 / running 转圈 / error 中文重试 / done 空态或结果网格。
/// 零出网捷径（S7）：搜索历史 chips（SP 持久化）、人名精确命中直出人物
/// 照片、文件名查询走 file_name 通道并入结果——均在向量检索发起前同步算出。
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/db/app_database.dart';
import '../../features/search/search_controller.dart';
import '../../features/search/time_query.dart' show TimeWindow;
import '../../features/scan/ingest_controller.dart' show appDatabaseProvider;
import '../widgets/photo_detail_context.dart';
import '../widgets/photo_image.dart';
import '../widgets/video_badge.dart';

/// 打开直搜弹层（相册 AppBar 入口）。
Future<void> showSearchSheet(BuildContext context) {
  return showModalBottomSheet<void>(
    context: context,
    // 65% 屏高定高弹层（同会话弹层；isScrollControlled 才能超过 9/16 上限）
    isScrollControlled: true,
    enableDrag: false,
    builder: (ctx) => const SearchSheet(),
  );
}

/// 搜索历史（SharedPreferences 持久化）：最多 8 条、最新在前、去重。
class SearchHistoryStore {
  SearchHistoryStore(this._sp);

  final SharedPreferences _sp;
  static const _key = 'search_history';
  static const _max = 8;

  /// #54：SP 通道故障读返回空历史（fail-close），不把异常抛进 setState。
  List<String> load() {
    try {
      return List.of(_sp.getStringList(_key) ?? const []);
    } catch (e) {
      debugPrint('[search-history] 偏好读取失败: $e');
      return const [];
    }
  }

  /// 去重置顶后立即返回新列表（UI 同步渲染），落盘异步。
  List<String> record(String q) {
    final list = load()..remove(q)..insert(0, q);
    if (list.length > _max) list.removeRange(_max, list.length);
    try {
      final pending = _sp.setStringList(_key, list);
      pending.catchError((Object e) {
        debugPrint('[search-history] 偏好写入失败: $e');
        return true;
      });
    } catch (e) {
      debugPrint('[search-history] 偏好写入失败: $e');
    }
    return list;
  }

  Future<void> clear() async {
    try {
      await _sp.remove(_key);
    } catch (e) {
      debugPrint('[search-history] 偏好清空失败: $e');
    }
  }
}

final _fileExtRe = RegExp(r'^[^.\s]+\.[A-Za-z0-9]{1,5}$');
final _camFileRe = RegExp(r'^(?:IMG|DSC|DSCN|PXL|VID|MOV|Screenshot)[-_ ]?\d{3,}',
    caseSensitive: false);

/// 文件名启发式：带扩展名尾巴（x.yyy）或相机/截图前缀+数字串
/// （IMG_1234 / DSC09999 / PXL_2026…）。启发面从窄——误入通道只是
/// 多一次子串过滤，漏进则丢直达结果。
bool looksLikeFileName(String q) =>
    _fileExtRe.hasMatch(q) || _camFileRe.hasMatch(q);

/// 人物捷径：query 与某位在册人物名字精确相等且唯一 → (personId, 名字)。
/// 口径取 query_photos 人物参数的精确段（tool_impl_people._resolvePerson
/// 的 name==q），不认前缀模糊。
(String, String)? exactPersonMatch(AppDatabase db, String q) {
  final people = db.faceDao.livePersons().where((p) => p.name == q).toList();
  return people.length == 1 ? (people.single.id, people.single.name!) : null;
}

/// 文件名通道：photo_meta.file_name 子串匹配（query_photos file_name idiom，
/// 不区分大小写；listAll 自带 deleted=0）。
List<String> fileNameChannelHits(AppDatabase db, String q) {
  final needle = q.toLowerCase();
  return [
    for (final m in db.photoMeta.listAll())
      if ((m.fileName ?? '').toLowerCase().contains(needle)) m.id,
  ];
}

class SearchSheet extends ConsumerStatefulWidget {
  const SearchSheet({super.key});

  @override
  ConsumerState<SearchSheet> createState() => _SearchSheetState();
}

class _SearchSheetState extends ConsumerState<SearchSheet> {
  final _queryCtrl = TextEditingController();
  final _focusNode = FocusNode();
  String _lastQuery = '';
  final _selectedChips = <String>{};

  SearchHistoryStore? _historyStore;
  List<String> _history = const [];
  String? _recordedFor;
  (String, String)? _personHit;
  List<String> _personPhotoIds = const [];
  List<String> _fileNameHits = const [];

  @override
  void initState() {
    super.initState();
    // 首帧后取焦点：弹出动画期间直接 requestFocus 会被弹层焦点抢夺覆盖。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _focusNode.requestFocus();
    });
    // #54：getInstance 自身也可能抛（SP 通道死），整条链都要兜。
    () async {
      try {
        final sp = await SharedPreferences.getInstance();
        if (!mounted) return;
        _historyStore = SearchHistoryStore(sp);
        setState(() => _history = _historyStore!.load());
      } catch (e) {
        debugPrint('[search-history] 偏好通道不可用: $e');
      }
    }();
  }

  static const _chipDefs = <String, Duration>{
    '近一周': Duration(days: 7),
    '近一月': Duration(days: 30),
    '近90天': Duration(days: 90),
  };

  /// 选中 chip → 检索链时间窗（与 controller.search(timeWindows:) 对齐）。
  List<TimeWindow> _windows() {
    final n = DateTime.now();
    final windows = <TimeWindow>[
      for (final e in _chipDefs.entries)
        if (_selectedChips.contains(e.key))
          TimeWindow(n.subtract(e.value), n, e.key),
    ];
    if (_selectedChips.contains('今年')) {
      windows.add(TimeWindow(DateTime(n.year, 1, 1), n, '今年'));
    }
    return windows;
  }

  void _runSearch() {
    final q = _queryCtrl.text.trim();
    if (q.isEmpty) return; // 空词不搜
    // 零出网捷径先算（同步 DB 查询，不等向量检索）：人物精确命中 + 文件名通道。
    final db = ref.read(appDatabaseProvider).valueOrNull;
    final person = db == null ? null : exactPersonMatch(db, q);
    final personIds = <String>[];
    if (person != null) {
      personIds.addAll(db!.faceDao.photoIdsOfPerson(person.$1));
      personIds.sort();
    }
    final fileHits = (db == null || !looksLikeFileName(q))
        ? const <String>[]
        : fileNameChannelHits(db, q);
    setState(() {
      _lastQuery = q;
      _personHit = person;
      _personPhotoIds = personIds;
      _fileNameHits = fileHits;
    });
    FocusScope.of(context).unfocus();
    ref.read(albumSearchControllerProvider.notifier).search(q,
        timeWindows: _selectedChips.isEmpty ? null : _windows());
  }

  /// 检索链正常收尾（done）才记历史，失败不记。build 期只改字段不 setState
  /// （历史区由输入框 ValueListenable 驱动重建，无当前帧依赖）。
  void _maybeRecordHistory(SearchState st) {
    final store = _historyStore;
    final q = _lastQuery;
    if (st.phase != SearchPhase.done || store == null) return;
    if (q.isEmpty || _recordedFor == q) return;
    _recordedFor = q;
    _history = store.record(q);
  }

  void _onChipTap(String label) {
    setState(() {
      if (!_selectedChips.remove(label)) _selectedChips.add(label);
    });
    // 已有搜索词时 chip 变更即时生效（带新窗重跑）。
    if (_lastQuery.isNotEmpty) {
      ref.read(albumSearchControllerProvider.notifier).search(_lastQuery,
          timeWindows: _selectedChips.isEmpty ? null : _windows());
    }
  }

  @override
  void dispose() {
    _focusNode.dispose();
    _queryCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: SizedBox(
        height: MediaQuery.sizeOf(context).height * 0.65,
        child: Column(children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 12, 12, 4),
            child: TextField(
              controller: _queryCtrl,
              focusNode: _focusNode,
              textInputAction: TextInputAction.search,
              onSubmitted: (_) => _runSearch(),
              decoration: InputDecoration(
                hintText: '猫、发票、海边',
                prefixIcon: const Icon(Icons.search),
                suffixIcon: IconButton(
                  icon: const Icon(Icons.search),
                  tooltip: '搜索',
                  onPressed: _runSearch,
                ),
                border: const OutlineInputBorder(),
                isDense: true,
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Align(
              alignment: Alignment.centerRight,
              child: TextButton(
                onPressed: _runSearch,
                child: const Text('搜索'),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Wrap(
              spacing: 8,
              children: [
                for (final label in [..._chipDefs.keys, '今年'])
                  FilterChip(
                    label: Text(label),
                    selected: _selectedChips.contains(label),
                    onSelected: (_) => _onChipTap(label),
                  ),
              ],
            ),
          ),
          // 搜索历史：输入为空时显示最近成功词，点词即搜。
          ValueListenableBuilder<TextEditingValue>(
            valueListenable: _queryCtrl,
            builder: (ctx, te, _) {
              if (te.text.isNotEmpty || _history.isEmpty) {
                return const SizedBox.shrink();
              }
              return Padding(
                padding: const EdgeInsets.fromLTRB(12, 4, 12, 0),
                child: Wrap(
                  spacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    for (final q in _history)
                      ActionChip(
                        label: Text(q),
                        onPressed: () {
                          _queryCtrl.text = q;
                          _runSearch();
                        },
                      ),
                    ActionChip(
                      label: const Text('清空历史'),
                      onPressed: () {
                        _historyStore?.clear();
                        setState(() => _history = const []);
                      },
                    ),
                  ],
                ),
              );
            },
          ),
          const SizedBox(height: 8),
          Expanded(child: Consumer(builder: (ctx, ref, _) {
            final st = ref.watch(albumSearchControllerProvider);
            _maybeRecordHistory(st);
            final db = ref.watch(appDatabaseProvider).valueOrNull;
            final body = switch (st.phase) {
              SearchPhase.idle => const Center(
                  child: Text('输入关键词搜索照片',
                      style: TextStyle(color: Colors.grey))),
              SearchPhase.running =>
                const Center(child: CircularProgressIndicator()),
              SearchPhase.error => Center(
                  child: Column(mainAxisSize: MainAxisSize.min, children: [
                    const Text('搜索失败，请重试'),
                    TextButton(onPressed: _runSearch, child: const Text('重试')),
                  ]),
                ),
              SearchPhase.done => _doneBody(st, db),
            };
            // 零出网捷径即时渲染（不等向量检索）：人物区恒显；文件名通道
            // 结果在非 done 相即时呈现，done 相并入结果网格（按 id 去重）。
            final parts = <Widget>[
              if (_personHit != null) _personSection(db),
              if (_fileNameHits.isNotEmpty && st.phase != SearchPhase.done)
                Expanded(child: _thumbGrid(db, _fileNameHits)),
            ];
            if (parts.isEmpty) return body;
            return Column(children: [...parts, Expanded(child: body)]);
          })),
        ]),
      ),
    );
  }

  Widget _doneBody(SearchState st, AppDatabase? db) {
    final r = st.result;
    if (r == null || r.items.isEmpty) {
      if (_fileNameHits.isEmpty) {
        return const Center(child: Text('没有找到相关照片'));
      }
    }
    if (db == null) {
      return const Center(child: Text('资料库不可用，无法显示照片'));
    }
    // 文件名通道命中置前（精确名直达），向量结果按 id 去重并入。
    final ids = [
      ..._fileNameHits,
      if (r != null)
        for (final it in r.items)
          if (!_fileNameHits.contains(it.photoId)) it.photoId,
    ];
    // 判官故障降级（degraded=true）：候选未经验证，弹层明示不再静默
    //（agent 通道同款语义，tool_impl_search 结果行「降级模式」）。
    return Column(children: [
      if (r?.degraded ?? false)
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
          child: Text(
            '网络波动，结果未验证',
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: Theme.of(context).colorScheme.onSurfaceVariant),
          ),
        ),
      Expanded(child: _thumbGrid(db, ids)),
    ]);
  }

  Widget _thumbGrid(AppDatabase? db, List<String> ids) => GridView.builder(
        padding: const EdgeInsets.all(8),
        gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: 3,
          mainAxisSpacing: 4,
          crossAxisSpacing: 4,
        ),
        itemCount: ids.length,
        itemBuilder: (ctx, i) {
          final m = db?.photoMeta.findById(ids[i]);
          return InkWell(
            onTap: () => ctx.pushNamed('photoDetail',
                pathParameters: {'id': ids[i]},
                extra: PhotoDetailContext(ids: ids, initialIndex: i)),
            child: Stack(fit: StackFit.expand, children: [
              PhotoImage(path: m?.thumbPath, cacheWidth: 256),
              if (m != null) VideoBadge(kind: m.kind, durationMs: m.durationMs),
            ]),
          );
        },
      );

  /// 人物捷径区：命中人名直出该人物全部存活照片（横向缩略条）。
  Widget _personSection(AppDatabase? db) {
    final hit = _personHit!;
    final ids = _personPhotoIds;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 6, 12, 2),
          child: Text('人物：${hit.$2} · ${ids.length} 张',
              style: const TextStyle(fontWeight: FontWeight.bold)),
        ),
        SizedBox(
          height: 96,
          child: ListView.builder(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 8),
            itemCount: ids.length,
            itemBuilder: (ctx, i) => Padding(
              padding: const EdgeInsets.symmetric(horizontal: 2),
              child: InkWell(
                onTap: () => ctx.pushNamed('photoDetail',
                    pathParameters: {'id': ids[i]},
                    extra: PhotoDetailContext(ids: ids, initialIndex: i)),
                child: SizedBox(
                  width: 72,
                  child: PhotoImage(
                      path: db?.photoMeta.findById(ids[i])?.thumbPath,
                      cacheWidth: 256),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}
