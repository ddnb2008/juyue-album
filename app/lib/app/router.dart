import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';

import '../core/db/app_database.dart';
import '../features/local_mode/onboarding_store.dart';
import '../ui/pages/album_page.dart';
import '../ui/pages/album_detail_page.dart';
import '../ui/pages/albums_list_page.dart';
import '../ui/pages/assistant_page.dart';
import '../ui/pages/classify_page.dart';
import '../ui/pages/home_shell.dart';
import '../ui/pages/onboarding_page.dart';
import '../ui/pages/photo_detail_page.dart';
import '../ui/pages/photo_grid_page.dart';
import '../ui/pages/dedup_page.dart';
import '../ui/pages/recycle_bin_page.dart';
import '../ui/widgets/photo_detail_context.dart';
import '../ui/pages/settings_page.dart';
import '../ui/pages/people_page.dart';
import '../ui/pages/map_page.dart';
import '../ui/pages/memory_events_page.dart';
import '../features/settings/model_manage_page.dart';

/// `albumGrid` 专属目标：回忆卡点进按事件语义行页；`photoGrid`（复核）仍走方格。
Widget _memoryGridBuilder(BuildContext context, GoRouterState state) {
  final args = state.extra as PhotoGridArgs?;
  if (args == null) {
    return const Scaffold(
      body: Center(child: Text('参数缺失，请返回重试')),
    );
  }
  return MemoryEventsPage(title: args.title, photoIds: args.photoIds);
}

/// PhotoGridPage 两站共享 builder（相册/助手两条 grid 子路由同参直通）。
Widget _photoGridBuilder(BuildContext context, GoRouterState state) {
  // #297：extra 缺失时优雅降级，防止深链/恢复时硬崩溃。
  final args = state.extra as PhotoGridArgs?;
  if (args == null) {
    return const Scaffold(
      body: Center(child: Text('参数缺失，请返回重试')),
    );
  }
  return PhotoGridPage(
    title: args.title,
    photoIds: args.photoIds,
    mode: args.mode,
    onConfirmDelete: args.onConfirmDelete,
    onSelectionChanged: args.onSelectionChanged,
    initialSelectedIds: args.initialSelectedIds,
  );
}

// ─── 首启引导 redirect ───────────────────────────────────────────────

/// 老用户检测缓存（每会话只查一次 DB）。
bool? _legacyUserCache;

/// 重置老用户检测缓存（测试用）。
void resetLegacyUserCache() {
  _legacyUserCache = null;
}

/// 老用户检测（可测试注入）。
///
/// 生产走 [_defaultLegacyUserCheck]（打开 DB 查 photo_meta 行数）；
/// 测试注入可控返回值。
Future<bool> Function() legacyUserChecker = _defaultLegacyUserCheck;

/// 默认老用户检测：photo_meta 表有行 = 老用户（含回收站/墓碑行，
/// 整库软删后首启引导不得重新出现）。
Future<bool> _defaultLegacyUserCheck() async {
  if (_legacyUserCache != null) return _legacyUserCache!;

  try {
    final db = await AppDatabase.open();
    final count = db.photoMeta.count(includeDeleted: true);
    db.close();
    _legacyUserCache = count > 0;
    return _legacyUserCache!;
  } catch (e) {
    // #343：DB 打开失败不缓存，防止误判为「新用户」导致重定向循环。
    // 下次调用仍会重新检测。
    return false;
  }
}

/// 首启引导 redirect 逻辑（提取为顶级函数以便测试复用）。
///
/// - 已完成引导 → 放行（手动访问 /onboarding 则重定向到 /）
/// - 未完成 + 老用户 → 写 'legacy' 并放行
/// - 未完成 + 新用户 → 重定向到 /onboarding
Future<String?> onboardingRedirect(
  BuildContext context,
  GoRouterState state,
) async {
  final store = OnboardingStore();
  final hasDone = await store.hasDoneOnboarding();

  if (hasDone) {
    if (state.matchedLocation == '/onboarding') {
      return '/';
    }
    return null;
  }

  final isLegacy = await legacyUserChecker();
  if (isLegacy) {
    // #325：写失败不吞异常，防止缓存成「新用户」导致重定向循环。
    try {
      await store.set('legacy');
    } catch (e) {
      debugPrint('[router] 老用户标记写入失败: $e');
      // 写入失败仍放行，但不缓存结果（下次仍检测）。
      return null;
    }
    return null;
  }

  if (state.matchedLocation == '/onboarding') {
    return null;
  }
  return '/onboarding';
}

// ─── 路由表 ───────────────────────────────────────────────────────────

/// 路由表：底部导航三页（相册 / 分类 / 助手）+ 相册子路由照片详情 + 顶层工具页（设置 / 相册管理 / 地图）。
///
/// 使用 StatefulShellRoute.indexedStack 保证切换 Tab 时各页状态不丢
/// （相册网格滚动位置等）。
final router = GoRouter(
  initialLocation: '/',
  redirect: onboardingRedirect,
  routes: [
    // 首启引导页（独立顶层路由，无底栏）。
    GoRoute(
      path: '/onboarding',
      name: 'onboarding',
      builder: (context, state) => const OnboardingPage(),
    ),
    StatefulShellRoute.indexedStack(
      builder: (context, state, navigationShell) =>
          HomeShell(navigationShell: navigationShell),
      branches: [
        StatefulShellBranch(
          routes: [
            GoRoute(
              path: '/',
              name: 'album',
              builder: (context, state) => const AlbumPage(),
              routes: [
                GoRoute(
                  path: 'photo/:id',
                  name: 'photoDetail',
                  builder: (context, state) {
                    final ctx = state.extra as PhotoDetailContext?;
                    // #345：pathParameters 缺失时优雅降级，防止深链格式错误硬崩溃。
                    final id = state.pathParameters['id'];
                    if (id == null || id.isEmpty) {
                      return const Scaffold(
                        body: Center(child: Text('照片 ID 缺失')),
                      );
                    }
                    return PhotoDetailPage(
                      photoId: id,
                      context: ctx,
                    );
                  },
                ),
                GoRoute(
                  path: 'grid',
                  name: 'albumGrid',
                  builder: _memoryGridBuilder,
                ),
              ],
            ),
          ],
        ),
        StatefulShellBranch(
          routes: [
            GoRoute(
              path: '/classify',
              name: 'classify',
              builder: (context, state) => const ClassifyPage(),
              routes: [
                // 分类页 Sheet 内看大图：挂在分类 branch 下，
                // 返回时回到分类页（而不是被顶层 /photo 踢到相册）。
                GoRoute(
                  path: 'photo/:id',
                  name: 'classifyPhotoDetail',
                  builder: (context, state) {
                    // R2-3：分类页入口点图带 PhotoDetailContext（成员 sheet/
                    // dedup 组/收藏 sheet 统一在此消费），左右滑在本列表内循环。
                    final ctx = state.extra as PhotoDetailContext?;
                    // #345：pathParameters 缺失时优雅降级。
                    final id = state.pathParameters['id'];
                    if (id == null || id.isEmpty) {
                      return const Scaffold(
                        body: Center(child: Text('照片 ID 缺失')),
                      );
                    }
                    return PhotoDetailPage(photoId: id, context: ctx);
                  },
                ),
                GoRoute(
                  path: 'people',
                  name: 'classifyPeople',
                  builder: (context, state) => const PeoplePage(),
                ),
              ],
            ),
          ],
        ),
        StatefulShellBranch(
          routes: [
            GoRoute(
              path: '/assistant',
              name: 'assistant',
              builder: (context, state) => const AssistantPage(),
              routes: [
                // extra 携带会话内回调（不可深链/恢复，会话内复核操作属预期）。
                GoRoute(
                  path: 'grid',
                  name: 'photoGrid',
                  builder: _photoGridBuilder,
                ),
              ],
            ),
          ],
        ),
      ],
    ),
    // 顶层无底栏详情（供 shell 外/跨分支入口 push，back 原路返回；branch 内入口仍走 photoDetail/classifyPhotoDetail）。
    GoRoute(
      path: '/photo-view/:id',
      name: 'photoView',
      builder: (context, state) {
        final ctx = state.extra as PhotoDetailContext?;
        // #345：pathParameters 缺失时优雅降级，防止深链格式错误硬崩溃。
        final id = state.pathParameters['id'];
        if (id == null || id.isEmpty) {
          return const Scaffold(
            body: Center(child: Text('照片 ID 缺失')),
          );
        }
        return PhotoDetailPage(photoId: id, context: ctx);
      },
    ),
    // 相册管理（独立路由，无底栏）
    GoRoute(
      path: '/albums',
      builder: (context, state) => const AlbumsListPage(),
      routes: [
        GoRoute(
          path: ':id',
          builder: (context, state) {
            // #345：pathParameters 缺失时优雅降级。
            final id = state.pathParameters['id'];
            if (id == null || id.isEmpty) {
              return const Scaffold(
                body: Center(child: Text('相册 ID 缺失')),
              );
            }
            return AlbumDetailPage(id);
          },
        ),
      ],
    ),
    // 地图视图（F6）
    GoRoute(
      path: '/map',
      name: 'map',
      builder: (context, state) => const MapPage(),
    ),
    // 设置页（2026-11-07 撤出底栏，改相册页顶栏齿轮进入；子路由随迁）
    GoRoute(
      path: '/settings',
      name: 'settings',
      builder: (context, state) => const SettingsPage(),
      routes: [
        GoRoute(
          path: 'dedup',
          name: 'dedup',
          builder: (context, state) => const DedupPage(),
        ),
        GoRoute(
          path: 'trash',
          name: 'trash',
          builder: (context, state) => const RecycleBinPage(),
        ),
        GoRoute(
          path: 'models',
          name: 'models',
          builder: (context, state) => const ModelManagePage(),
        ),
      ],
    ),
  ],
);
