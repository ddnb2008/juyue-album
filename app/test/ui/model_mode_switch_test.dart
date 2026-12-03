/// T3 模式切换接线：manifest 8 件门 + 双确认 + 云↔本地互切。
library;

import 'dart:io';

import 'package:juyue_album/data/model_store/local_mode_gate.dart';
import 'package:juyue_album/data/model_store/model_download_store.dart';
import 'package:juyue_album/data/model_store/model_manifest.dart';
import 'package:juyue_album/features/local_mode/active_mode.dart';
import 'package:juyue_album/features/settings/model_manage_page.dart';
import 'package:juyue_album/features/settings/model_mode_switch.dart';
import 'package:juyue_album/features/agent/assistant_controller.dart';
import '../agent/scripted_agent_channel.dart' as scripted;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/event_dao.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart' show appDatabaseProvider;
import 'package:juyue_album/features/search/search_controller.dart' show albumSearchControllerProvider, SearchPhase;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory base;
  ActiveMode mode = ActiveMode.cloud;
  final written = <ActiveMode>[];

  setUp(() async {
    base = await Directory.systemTemp.createTemp('mode-switch-test');
    mode = ActiveMode.cloud;
    written.clear();
  });

  tearDown(() {
    if (base.existsSync()) base.deleteSync(recursive: true);
  });

  void stageEgg2({Set<String> skip = const {}}) {
    final dir = Directory(p.join(base.path, ModelGroup.egg2.deviceDir))
      ..createSync(recursive: true);
    for (final a in assetsFor(ModelGroup.egg2)) {
      if (skip.contains(a.fileName)) continue;
      File(p.join(dir.path, a.fileName))
          .writeAsBytesSync(List<int>.filled(a.sizeBytes, 0));
    }
  }

  ModeSwitchController controller() => ModeSwitchController(
        current: () async => mode,
        missingNames: () async => missingLocalModeAssets(baseDir: base),
        setActiveMode: (m) async {
          written.add(m);
          mode = m;
        },
      );

  Widget tileApp(ModeSwitchController c, {List<String>? missing}) => MaterialApp(
        home: Scaffold(
          body: ModeSwitchTile(controller: c, missingNamesOverride: missing),
        ),
      );

  test('门控用 manifest 8 件：只齐 4 门禁件仍缺两塔伴件', () async {
    // 复刻 checkLocalModeFiles 的 4 件旧门：存在即可通过；T3 门必须追加两塔 4 件。
    // 4 门禁件按清单精确大小落盘（store 磁盘态=存在+大小），两塔 4 件故意缺。
    final dir = Directory(p.join(base.path, ModelGroup.egg2.deviceDir))
      ..createSync(recursive: true);
    for (final a in assetsFor(ModelGroup.egg2).take(4)) {
      File(p.join(dir.path, a.fileName))
          .writeAsBytesSync(List<int>.filled(a.sizeBytes, 0));
    }
    final missing = await missingLocalModeAssets(baseDir: base);
    expect(missing, [
      'model_q4f16.onnx',
      'model_q4f16.onnx_data',
      'egg_vision_encoder_q4f16.onnx',
      'vision_encoder_q4f16.onnx_data',
    ]);
    stageEgg2();
    expect(await missingLocalModeAssets(baseDir: base), isEmpty);
  });

  testWidgets('缺塔件：「切换到本地模式」禁用且原因列出缺失件名', (tester) async {
    stageEgg2(skip: const {'vision_encoder_q4f16.onnx_data'});
    final c = controller();
    await tester.pumpWidget(tileApp(c));
    await tester.pumpAndSettle();

    expect(find.text('切换到本地模式'), findsOneWidget);
    expect(
      tester.widget<FilledButton>(find.widgetWithText(FilledButton, '切换到本地模式')).onPressed,
      isNull,
    );
    expect(find.textContaining('缺少：'), findsOneWidget);
    expect(find.textContaining('vision_encoder_q4f16.onnx_data'), findsOneWidget);
    expect(written, isEmpty);
  });

  testWidgets('组 A 齐全：按钮亮起，双确认后 setActiveMode(local)', (tester) async {
    stageEgg2();
    final c = controller();
    await tester.pumpWidget(tileApp(c));
    await tester.pumpAndSettle();

    final button = find.widgetWithText(FilledButton, '切换到本地模式');
    expect(tester.widget<FilledButton>(button).onPressed, isNotNull);
    await tester.tap(button);
    await tester.pumpAndSettle();

    expect(find.text('切换到本地模式？'), findsOneWidget);
    expect(find.textContaining('云端功能将停用'), findsOneWidget);
    expect(written, isEmpty, reason: '第一确认不得落盘');
    await tester.tap(find.text('继续'));
    await tester.pumpAndSettle();

    expect(find.text('请再次确认'), findsOneWidget);
    expect(find.textContaining('需自行放好两份 fp16 模型文件'), findsOneWidget);
    expect(find.textContaining('云端档助手会把提问、历史、检索词、检索到的文字与库内名称发给模型'),
        findsOneWidget);
    expect(written, isEmpty, reason: '第二确认前不得落盘');
    await tester.tap(find.text('确认切换'));
    await tester.pumpAndSettle();

    expect(written, [ActiveMode.local]);
    expect(find.text('当前模式：本地模式'), findsOneWidget);
    expect(find.text('切回云端模式'), findsOneWidget);
  });

  testWidgets('切换成功后弹出重启披露（含「重启」「生效」）', (tester) async {
    stageEgg2();
    final c = controller();
    await tester.pumpWidget(tileApp(c));
    await tester.pumpAndSettle();

    // 切本地：披露文案必须含「重启」+「生效」，且明示本地模式。
    // 验证完整消息出现，不是部分显示。
    await tester.tap(find.text('切换到本地模式'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('继续'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认切换'));
    await tester.pumpAndSettle();

    // 关键断言：完整消息必须出现（含「重启」和「生效」两个关键词）
    expect(find.textContaining('已切换为本地模式，重启 App 后生效'), findsOneWidget);
    // 验证此时没有云端模式的消息（捕获叠加显示 bug）
    expect(find.textContaining('已切换为云端模式'), findsNothing);

    // 验证消息持久性（跨帧不消失，捕获时序 bug）
    await tester.pump();
    expect(find.textContaining('已切换为本地模式，重启 App 后生效'), findsOneWidget);

    // 切回云端同样披露，且旧本地模式披露被替换（不是叠加显示）。
    // 这个断言捕获的 bug：如果实现错误导致两条消息同时显示，此行会失败。
    await tester.tap(find.text('切回云端模式'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认切换'));
    await tester.pumpAndSettle();

    // 新消息必须出现
    expect(find.textContaining('已切换为云端模式，重启 App 后生效'), findsOneWidget);
    // 旧消息必须消失（findsNothing 是关键，验证消息被替换而非叠加）
    expect(find.textContaining('已切换为本地模式，重启 App 后生效'), findsNothing);
  });

  testWidgets('N2：切档后失效云库缓存，下一次读取打开独立本地库', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final cloud = _SearchCacheProbeDb('云库', 'album.db');
    final local = _SearchCacheProbeDb('本地库', 'album_local_egg2.db');
    var opens = 0;
    final assistantDir = Directory.systemTemp.createTempSync('mode_switch_n2_db');
    final assistantDb = AppDatabase.openAt(
        File('${assistantDir.path}${Platform.pathSeparator}album.db'));
    addTearDown(assistantDb.close);
    final container = ProviderContainer(overrides: [
      assistantControllerProvider.overrideWith((ref) =>
          AssistantController.forTest(assistantDb,
              scripted.ScriptedAgentChannel(batches: const []))),
      appDatabaseProvider.overrideWith((ref) async {
        opens++;
        return mode == ActiveMode.cloud ? cloud : local;
      }),
    ]);
    addTearDown(container.dispose);
    expect(await container.read(appDatabaseProvider.future), same(cloud));
    final searchController = container.read(albumSearchControllerProvider.notifier);
    searchController.setKeys(judgeKey: 'fixture');
    // 旅程读取处抛错：真实检索服务已绑定云库，但尚未到网络边界。
    await tester.runAsync(() => searchController.search('缓存探针', mode: 'v3'));
    expect(container.read(albumSearchControllerProvider).error, contains('云库'));
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: tileApp(controller(), missing: const []),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('切换到本地模式'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('继续'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认切换'));
    await tester.pumpAndSettle();

    expect(mode, ActiveMode.local);
    expect(await container.read(appDatabaseProvider.future), same(local),
        reason: '共享 tile 在设置页与管理页都必须作废旧模式库缓存');
    expect(opens, 2);
    final search = container.read(albumSearchControllerProvider);
    expect(search.phase, SearchPhase.idle,
        reason: '长存检索服务绑定旧库，必须随模式失效');
    expect(search.error, isNull);
    expect(search.result, isNull);
    // 再跑真实检索，错误标签必须来自新库，锁住 Notifier 复用时的服务缓存清理。
    await tester.runAsync(() => container.read(albumSearchControllerProvider.notifier)
        .search('缓存探针', mode: 'v3'));
    expect(container.read(albumSearchControllerProvider).error, contains('本地库'));

    expect(find.textContaining('重启'), findsOneWidget,
        reason: '原生处理引擎仍需重启，不能承诺完整热切换');
  });

  testWidgets('任一确认取消：档位不变', (tester) async {
    stageEgg2();
    final c = controller();
    await tester.pumpWidget(tileApp(c));
    await tester.pumpAndSettle();

    await tester.tap(find.text('切换到本地模式'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(written, isEmpty);

    await tester.tap(find.text('切换到本地模式'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('继续'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(written, isEmpty);
    expect(find.text('当前模式：云端模式'), findsOneWidget);
  });

  testWidgets('本地→云端：一次确认即可切回，缺件不阻断', (tester) async {
    mode = ActiveMode.local;
    final c = controller();
    await tester.pumpWidget(tileApp(c));
    await tester.pumpAndSettle();

    final button = find.widgetWithText(FilledButton, '切回云端模式');
    expect(tester.widget<FilledButton>(button).onPressed, isNotNull);
    await tester.tap(button);
    await tester.pumpAndSettle();

    expect(find.text('切回云端模式？'), findsOneWidget);
    expect(find.textContaining('云端功能将恢复'), findsOneWidget);
    await tester.tap(find.text('确认切换'));
    await tester.pumpAndSettle();

    expect(written, [ActiveMode.cloud]);
    expect(find.text('当前模式：云端模式'), findsOneWidget);
  });

  testWidgets('管理页按 store 磁盘态透传缺件名（下载完成即点亮）', (tester) async {
    stageEgg2();
    final c = controller();
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: ModeSwitchTile(
          controller: c,
          missingNamesOverride: const ['model_q4f16.onnx'],
        ),
      ),
    ));
    await tester.pumpAndSettle();

    expect(
      tester.widget<FilledButton>(find.widgetWithText(FilledButton, '切换到本地模式')).onPressed,
      isNull,
    );
    expect(find.text('缺少：model_q4f16.onnx'), findsOneWidget);

    // 模拟下载完成：页面逐帧重算（store 磁盘态）→ 按钮即时点亮。
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: ModeSwitchTile(
          controller: c,
          missingNamesOverride: const <String>[],
        ),
      ),
    ));
    await tester.pumpAndSettle();
    expect(
      tester.widget<FilledButton>(find.widgetWithText(FilledButton, '切换到本地模式')).onPressed,
      isNotNull,
    );
  });

  testWidgets('模型管理页内切换 tile 与两组卡片共存', (tester) async {
    stageEgg2();
    final c = controller();
    final store = ModelDownloadStore.configure(baseDir: base);
    addTearDown(store.dispose);
    await tester.pumpWidget(MaterialApp(
        home: ModelManagePage(store: store, modeController: c)));
    await tester.pumpAndSettle();

    // 切档区在两组卡片之后（下载完成后才出现），需滚入视口。
    await tester.scrollUntilVisible(
      find.byType(ModeSwitchTile),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.byType(ModeSwitchTile), findsOneWidget);
    expect(find.text('切换到本地模式'), findsOneWidget);
    expect(
      tester.widget<FilledButton>(find.widgetWithText(FilledButton, '切换到本地模式')).onPressed,
      isNotNull,
    );
    expect(find.text('本地模式核心模型'), findsOneWidget);
  });

  testWidgets('成功切换后失败切换：错误替换成功消息', (tester) async {
    stageEgg2();
    var callCount = 0;
    final c = ModeSwitchController(
      current: () async => mode,
      missingNames: () async => <String>[],
      setActiveMode: (m) async {
        callCount++;
        if (callCount == 1) {
          // First switch succeeds
          written.add(m);
          mode = m;
        } else {
          // Second switch fails
          throw Exception('模拟切换失败');
        }
      },
    );
    await tester.pumpWidget(tileApp(c));
    await tester.pumpAndSettle();

    // First switch: cloud → local (success)
    await tester.tap(find.text('切换到本地模式'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('继续'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认切换'));
    await tester.pumpAndSettle();

    // Success message should be visible
    expect(find.textContaining('已切换为本地模式'), findsOneWidget);

    // Second switch: local → cloud (fail)
    await tester.tap(find.text('切回云端模式'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认切换'));
    await tester.pumpAndSettle();

    // Error message should show, success message should be gone
    expect(find.textContaining('切换失败'), findsOneWidget);
    expect(find.textContaining('已切换为本地模式'), findsNothing);
  });
  testWidgets('助手忙时切档：第二屏多停止说明，确认后先 cancelRound 再切档', (tester) async {
    stageEgg2();
    final dir = Directory.systemTemp.createTempSync('mode_switch_cancel_db');
    final db = AppDatabase.openAt(
        File('${dir.path}${Platform.pathSeparator}album.db'));
    addTearDown(db.close);
    final events = <String>[];
    final c = ModeSwitchController(
      current: () async => mode,
      missingNames: () async => const [],
      setActiveMode: (m) async {
        events.add('setActiveMode');
        written.add(m);
        mode = m;
      },
    );
    final container = ProviderContainer(overrides: [
      assistantControllerProvider.overrideWith((ref) {
        final ctrl = AssistantController.forTest(
            db, scripted.ScriptedAgentChannel(batches: const []));
        // 订阅一次以初始化 notifier；busy 由下面 debugSetBusy 置位。
        return ctrl;
      }),
    ]);
    addTearDown(container.dispose);
    // autoDispose：无监听者时 notifier 会被回收、busy 丢失；保持一个监听。
    final sub = container.listen(assistantControllerProvider, (_, _) {});
    addTearDown(sub.close);
    container.read(assistantControllerProvider.notifier).debugSetBusy(true);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: tileApp(c, missing: const []),
    ));
    await tester.pumpAndSettle();

    await tester.tap(find.text('切换到本地模式'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('继续'));
    await tester.pumpAndSettle();
    expect(find.textContaining('切换后会立即停止本轮'), findsOneWidget,
        reason: '第二屏必须披露停止本轮');

    await tester.tap(find.text('确认切换'));
    await tester.pumpAndSettle();

    expect(container.read(assistantControllerProvider.notifier).debugCancelRoundCalls,
        1, reason: '确认后先停本轮');
    expect(events, ['setActiveMode'], reason: '停止后仍完成切档');
    expect(written, [ActiveMode.local]);
  });
}

/// 在数据库读取边界中止检索，观测服务持有哪一档，且不创建任何出站请求。
class _SearchCacheProbeDb implements AppDatabase {
  _SearchCacheProbeDb(this.label, this.fileName);
  final String label;
  @override
  final String fileName;

  @override
  EventDao get eventDao => throw StateError('$label 读库探针');

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
