/// T2 模型管理页 widget 回归：确认弹窗先于下载 / 取消清理 / 退出重进回显。
///
/// 走 store 的 runner 注入口：生产 store→downloader→dio 链原样跑，
/// widget 测试的 fake-async 区不跑真实文件/网络 IO（真链由 T1 单测覆盖）。
library;

import 'dart:io';

import 'package:juyue_album/data/model_store/model_asset_store.dart';
import 'package:juyue_album/data/model_store/model_download_store.dart';
import 'package:juyue_album/data/model_store/model_manifest.dart';
import 'package:juyue_album/data/model_store/model_scope_downloader.dart';
import 'package:juyue_album/features/settings/model_manage_page.dart';
import 'package:juyue_album/ui/pages/settings_page.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

void main() {
  late Directory base;
  late ModelDownloadStore store;

  setUp(() async {
    base = await Directory.systemTemp.createTemp('model-manage-test');
  });

  tearDown(() {
    store.dispose();
    if (base.existsSync()) base.deleteSync(recursive: true);
  });

  Widget pageApp() => MaterialApp(home: ModelManagePage(store: store));

  testWidgets('点下载先出确认弹窗：逐文件+合计+建议Wi-Fi，确认前零请求', (tester) async {
    var starts = 0;
    store = ModelDownloadStore.configure(
      baseDir: base,
      runnerForTests: (group, token, emit) async => starts++,
    );
    await tester.pumpWidget(pageApp());
    await tester.pumpAndSettle();

    await tester.tap(find.text('下载').first);
    await tester.pumpAndSettle();

    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.textContaining('建议连接 Wi-Fi'), findsOneWidget);
    expect(find.text('合计 301.5 MB'), findsOneWidget);
    for (final a in assetsFor(ModelGroup.egg2)) {
      expect(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('${a.fileName} · ${formatModelBytes(a.sizeBytes)}'),
        ),
        findsOneWidget,
      );
    }
    // D4：不得承诺 store 层不做的存储空间检查。
    expect(find.textContaining('检查存储空间'), findsNothing);
    // 弹窗未确认前，任何下载都没启动。
    expect(starts, 0);

    await tester.tap(find.descendant(
        of: find.byType(AlertDialog), matching: find.text('取消')));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(starts, 0);
  });

  testWidgets('确认后才下载，取消清 .tmp 且 chip 回「未下载」', (tester) async {
    final first = assetsFor(ModelGroup.egg2).first;
    final tmp = File('${base.path}/${first.devicePath}.tmp');
    Directory(tmp.parent.path).createSync(recursive: true);
    var starts = 0;

    store = ModelDownloadStore.configure(
      baseDir: base,
      runnerForTests: (group, token, emit) async {
        starts++;
        // 模拟下载器的第一块：同目录 .tmp 已写出，进度 40%。
        tmp.writeAsStringSync('partial');
        emit(ModelDownloadProgress(
          fileName: first.fileName,
          receivedBytes: 4,
          totalBytes: 10,
        ));
        // 取消路径：删 .tmp 后以 dio 的 cancel 异常收尾（T1 :147-150 同款）。
        await token.whenCancel;
        tmp.deleteSync();
        throw DioException.requestCancelled(
          requestOptions: RequestOptions(),
          reason: '用户取消',
        );
      },
    );
    await tester.pumpWidget(pageApp());
    await tester.pumpAndSettle();

    await tester.tap(find.text('下载').first);
    await tester.pumpAndSettle();
    expect(starts, 0, reason: '确认弹窗前不得开始下载');
    await tester.tap(find.text('开始下载'));
    await tester.pump();

    expect(starts, 1);
    expect(tmp.existsSync(), isTrue, reason: '第一块已写出 .tmp');
    expect(find.text('下载中40%'), findsOneWidget);

    // 页顶「还需下载约」行把按钮行挤出 600 高首屏（U4）：小幅滚入视口再点。
    await tester.drag(find.byType(ListView).first, const Offset(0, -32));
    await tester.pump();
    await tester.tap(find.text('取消下载'));
    await tester.pumpAndSettle();

    expect(tmp.existsSync(), isFalse, reason: '取消后 .tmp 必须清理');
    expect(File('${base.path}/${first.devicePath}').existsSync(), isFalse);
    for (final dir in store.assetStore.groupDirs()) {
      if (!dir.existsSync()) continue;
      expect(dir.listSync().whereType<File>().where((f) => f.path.endsWith('.tmp')), isEmpty);
    }
    // 组 A 8 件全部回到「未下载」（组 B 卡片在 ListView 屏外未构建）。
    expect(find.text('未下载'), findsNWidgets(8));
    expect(find.text('下载'), findsOneWidget);
  });

  testWidgets('设置「本地模型」区点全本地模式 tile 进入管理页', (tester) async {
    store = ModelDownloadStore.configure(baseDir: base);
    // 独立 router 实例复用生产路由表；注入 store 让目标页不解析真机目录。
    final testRouter = GoRouter(
      initialLocation: '/settings',
      routes: [
        GoRoute(
          path: '/settings',
          builder: (context, state) => const SettingsPage(),
          routes: [
            GoRoute(
              path: 'models',
              builder: (context, state) => ModelManagePage(store: store),
            ),
          ],
        ),
      ],
    );
    await tester.pumpWidget(ProviderScope(
      child: MaterialApp.router(routerConfig: testRouter),
    ));
    await tester.pumpAndSettle();

    expect(find.text('本地模型'), findsOneWidget);
    expect(find.text('即将推出'), findsNothing, reason: '死 tile 必须复活');
    // 2026-11-13 #85：tile 改名「本地模型管理」——它只是模型管理入口，
    // 不是隐私开关，不再冒用「全本地模式」之名。
    expect(find.text('全本地模式'), findsNothing,
        reason: '「全本地模式」是隐私语义误导标题，已改为本地模型管理');
    await tester.tap(find.text('本地模型管理'));
    await tester.pumpAndSettle();

    expect(find.byType(ModelManagePage), findsOneWidget);
    expect(find.text('本地模式核心模型'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.text('本地 OCR 模型'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('本地 OCR 模型'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsNothing);
  });

  testWidgets('断网失败：当前文件显失败、已完成件保留、可重试', (tester) async {
    final assets = assetsFor(ModelGroup.paddle);
    final first = assets.first;
    // 预置已完成件（磁盘态=存在+大小命中，D3）；同步写避开 widget fake-async IO。
    final done = File('${base.path}/${first.devicePath}');
    done.parent.createSync(recursive: true);
    done.writeAsBytesSync(List<int>.filled(first.sizeBytes, 0));
    var attempts = 0;

    store = ModelDownloadStore.configure(
      baseDir: base,
      runnerForTests: (group, token, emit) async {
        attempts++;
        throw StateError('网络不可用');
      },
    );
    await tester.pumpWidget(pageApp());
    await tester.pumpAndSettle();
    // 滚到组 B 的下载钮（ListView 长卡片，标题可见不等于按钮在屏内）。
    await tester.scrollUntilVisible(
      find.text('下载').last,
      120,
      scrollable: find.byType(Scrollable).first,
    );
    expect(store.assetStore.statusOf(first).isReady, isTrue,
        reason: '预置已完成件按磁盘态恒判已就绪');

    await tester.tap(find.text('下载').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('开始下载'));
    await tester.pumpAndSettle();

    expect(find.text('失败'), findsOneWidget);
    expect(find.textContaining('下载失败'), findsOneWidget);
    expect(find.text('重试下载'), findsOneWidget);
    expect(find.text('已就绪'), findsOneWidget, reason: '失败不抹掉已完成件');
    expect(store.assetStore.statusOf(first).isReady, isTrue);

    await tester.tap(find.text('重试下载'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('开始下载'));
    await tester.pumpAndSettle();
    expect(attempts, 2, reason: '失败后可重试');
    expect(store.assetStore.statusOf(first).isReady, isTrue,
        reason: '重试不重下已完成件');
  });

  testWidgets('退出页面下载继续，重进回显下载中进度', (tester) async {
    final first = assetsFor(ModelGroup.egg2).first;
    store = ModelDownloadStore.configure(
      baseDir: base,
      runnerForTests: (group, token, emit) async {
        emit(ModelDownloadProgress(
          fileName: first.fileName,
          receivedBytes: 4,
          totalBytes: 10,
        ));
        await token.whenCancel; // 保持下载中直到取消
      },
    );
    await tester.pumpWidget(pageApp());
    await tester.pumpAndSettle();

    await tester.tap(find.text('下载').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('开始下载'));
    await tester.pumpAndSettle();

    expect(find.text('下载中40%'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);

    // 模拟退出（树卸载、下载 Future 不挂 widget 生命周期）→ 重进。
    await tester.pumpWidget(const MaterialApp(home: Text('其他页面')));
    await tester.pump();
    await tester.pumpWidget(pageApp());
    await tester.pumpAndSettle();

    expect(find.text('下载中40%'), findsOneWidget, reason: '重进应回显 live 进度');
    expect(find.textContaining('正在下载'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    expect(find.text('取消下载'), findsOneWidget);
  });

  // ===== B4 T6/T5：版本披露 + 余量不足点击提示（T6 单写手一次落笔） =====

  testWidgets('T5/T6 v1 下载位置与下载目标版本披露，暂无上一版本', (tester) async {
    store = ModelDownloadStore.configure(baseDir: base,
        runnerForTests: (group, token, emit) async {});
    await tester.pumpWidget(pageApp());
    await tester.pumpAndSettle();

    expect(find.textContaining('下载位置：${ModelGroup.egg2.deviceDir}/'), findsOneWidget);
    expect(find.textContaining('下载目标版本 v1 · 暂无上一版本'), findsOneWidget);
    expect(find.textContaining('保留上一版可回滚'), findsNothing,
        reason: 'v1 缺上一版时不得承诺可回滚');
  });

  testWidgets('T5/T6 v2 合成盘目录：下载位置显示 v2 且披露可回滚', (tester) async {
    final group = ModelGroup.egg2;
    Directory('${base.path}/${group.deviceDir}/v2').createSync(recursive: true);
    final active = await ModelAssetStore.activeVersionFromDisk(base);
    expect(active, 2);
    store = ModelDownloadStore.configure(baseDir: base, activeVersion: active,
        runnerForTests: (g, token, emit) async {});
    await tester.pumpWidget(pageApp());
    await tester.pumpAndSettle();

    expect(find.textContaining('下载位置：${group.deviceDir}/v2/'), findsOneWidget);
    expect(find.textContaining('下载目标版本 v2 · 本版保留上一版可回滚'), findsOneWidget);
  });

  testWidgets('T5/T6 部分升级：仅 paddle v2 时两卡各自显示正确下载位置与版本', (tester) async {
    final paddle = ModelGroup.paddle;
    // 仅 paddle 合成 v2 目录：从盘解析出逐组版本表（egg2 保持 v1）。
    Directory('${base.path}/${paddle.deviceDir}/v2').createSync(recursive: true);
    final versions = await ModelAssetStore.activeVersionsFromDisk(base);
    expect(versions[ModelGroup.egg2], 1);
    expect(versions[paddle], 2);
    store = ModelDownloadStore.configure(baseDir: base, activeVersions: versions,
        runnerForTests: (g, token, emit) async {});
    await tester.pumpWidget(pageApp());
    await tester.pumpAndSettle();

    // 页面为 ListView，paddle 卡在首屏之外：滚到标题处保证两卡都已构建。
    await tester.scrollUntilVisible(find.text(groupTitle(paddle)), 200,
        scrollable: find.byType(Scrollable).first);
    await tester.pumpAndSettle();

    // paddle 卡：v2 子目录 + 目标版本 v2 + 上一版 v1 保留。
    expect(find.textContaining('下载位置：${paddle.deviceDir}/v2/'), findsOneWidget);
    expect(find.textContaining('下载目标版本 v2 · 本版保留上一版可回滚'), findsOneWidget);
    // egg2 卡仍为 v1 根路径，不得被 paddle 的升级污染。
    expect(find.textContaining('下载位置：${ModelGroup.egg2.deviceDir}/（下载目标版本 v1 · 暂无上一版本）'),
        findsOneWidget);
    expect(find.text('下载位置：${paddle.deviceDir}/v2/（下载目标版本 v2 · 本版保留上一版可回滚）'),
        findsOneWidget, reason: 'paddle 卡整行文案须逐字匹配本组 v2 解析');
  });

  testWidgets('T5/T6 余量不足：按钮仍可点，点击后零 runner + 中文提示；未知余量放行', (tester) async {
    var starts = 0;
    store = ModelDownloadStore.configure(
      baseDir: base,
      availableBytesForTests: () => 1,
      runnerForTests: (group, token, emit) async => starts++,
    );
    await tester.pumpWidget(pageApp());
    await tester.pumpAndSettle();

    final button = find.text('下载').first;
    expect(tester.widget<FilledButton>(find.ancestor(
      of: button, matching: find.byType(FilledButton))).enabled, isTrue,
        reason: '空间不足不预禁用按钮，必须点击后给原因');
    await tester.tap(button);
    await tester.pumpAndSettle();
    await tester.tap(find.text('开始下载'));
    await tester.pumpAndSettle();

    expect(starts, 0, reason: '余量不足点击不得启动下载');
    expect(find.textContaining('存储空间不足'), findsWidgets,
        reason: '行内失败行披露原因（组 A/B 卡片各一处）');
    expect(store.current.failedMessage, contains('存储空间不足'));

    // -1=余量未知：仍放行下载，不伪造检查结论。
    store.dispose();
    store = ModelDownloadStore.configure(
      baseDir: base,
      availableBytesForTests: () => -1,
      runnerForTests: (group, token, emit) async => starts++,
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    await tester.pumpWidget(pageApp());
    await tester.pumpAndSettle();
    await tester.tap(find.text('下载').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('开始下载'));
    await tester.pumpAndSettle();
    expect(starts, 1, reason: '余量未知不阻止下载');
  });

  // ===== MD-df6：已就绪件长按重下 =====

  // 组 A 清单最小件（egg_anchors.bin 24KB），行在首卡屏内。
  ModelAsset forceAsset() => assetsFor(ModelGroup.egg2)[2];

  void presetReady(Directory root, ModelAsset asset, int byte) =>
      File('${root.path}/${asset.devicePath}')
        ..parent.createSync(recursive: true)
        ..writeAsBytesSync(List<int>.filled(asset.sizeBytes, byte));

  testWidgets('长按已就绪行：重下确认框明示删除本地副本，取消零动作', (tester) async {
    final asset = forceAsset();
    final target = File('${base.path}/${asset.devicePath}');
    presetReady(base, asset, 0x11);
    var starts = 0;
    store = ModelDownloadStore.configure(
      baseDir: base,
      runnerForTests: (group, token, emit) async => starts++,
    );
    await tester.pumpWidget(pageApp());
    await tester.pumpAndSettle();

    await tester.longPress(find.textContaining(asset.fileName));
    await tester.pumpAndSettle();

    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.text('重新下载'), findsOneWidget);
    expect(find.textContaining('删除'), findsWidgets,
        reason: '确认框必须明示会删除本地副本重下');
    expect(find.text('删除并重新下载'), findsOneWidget);
    expect(starts, 0, reason: '确认前零动作');

    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(target.existsSync(), isTrue, reason: '取消不得删除本地副本');
    expect(starts, 0);
  });

  testWidgets('长按确认后：删旧副本重走下载，完成恢复已就绪', (tester) async {
    final asset = forceAsset();
    final target = File('${base.path}/${asset.devicePath}');
    presetReady(base, asset, 0x11);
    var starts = 0;
    store = ModelDownloadStore.configure(
      baseDir: base,
      runnerForTests: (group, token, emit) async {
        starts++;
        // sha 门后的落位：同尺寸新内容。
        target.writeAsBytesSync(List<int>.filled(asset.sizeBytes, 0x22));
      },
    );
    await tester.pumpWidget(pageApp());
    await tester.pumpAndSettle();
    expect(find.text('已就绪'), findsOneWidget);

    await tester.longPress(find.textContaining(asset.fileName));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除并重新下载'));
    await tester.pumpAndSettle();

    expect(starts, 1);
    expect(store.isReady(asset), isTrue, reason: '重下完成新副本落盘');
    expect(target.readAsBytesSync(), everyElement(0x22), reason: '落盘的是新副本');
    expect(find.text('已就绪'), findsOneWidget, reason: 'chip 回「已就绪」');
  });

  testWidgets('下载中长按已就绪行：无确认框（动作禁用）', (tester) async {
    final asset = forceAsset();
    presetReady(base, asset, 0x11);
    final active = assetsFor(ModelGroup.egg2).first;
    store = ModelDownloadStore.configure(
      baseDir: base,
      runnerForTests: (group, token, emit) async {
        emit(ModelDownloadProgress(
          fileName: active.fileName,
          receivedBytes: 4,
          totalBytes: 10,
        )); // 4/10=40%，与既有测试同款
        await token.whenCancel; // 挂起保持下载中（既有 idiom）
      },
    );
    await tester.pumpWidget(pageApp());
    await tester.pumpAndSettle();
    await tester.tap(find.text('下载').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('开始下载'));
    await tester.pumpAndSettle();
    expect(find.text('下载中40%'), findsOneWidget, reason: '前置：组下载进行中');

    await tester.longPress(find.textContaining(asset.fileName));
    await tester.pumpAndSettle();

    expect(find.byType(AlertDialog), findsNothing,
        reason: '下载中禁用重下动作');
    expect(
        File('${base.path}/${asset.devicePath}').existsSync(), isTrue,
        reason: '下载中不动磁盘');
  });

  // ===== U4（2026-11-26）：十进制字节数 + 页顶「还需下载」行 =====

  test('formatModelBytes 十进制千进：B/KB/MB 三档', () {
    expect(formatModelBytes(999), '999 B');
    expect(formatModelBytes(1000), '1.0 KB');
    expect(formatModelBytes(1500), '1.5 KB');
    expect(formatModelBytes(totalBytesFor(ModelGroup.egg2)), '301.5 MB');
    expect(formatModelBytes(totalBytesFor(ModelGroup.paddle)), '31.1 MB');
  });

  test('pendingDownloadBytes/Line：清单合计减去已就绪件，全就绪不显示', () {
    final egg2 = assetsFor(ModelGroup.egg2);
    expect(pendingDownloadBytes(ModelGroup.egg2, (_) => false),
        totalBytesFor(ModelGroup.egg2));
    expect(pendingDownloadBytes(ModelGroup.egg2, (_) => true), 0);
    expect(pendingDownloadBytes(ModelGroup.egg2, (a) => a == egg2.first),
        totalBytesFor(ModelGroup.egg2) - egg2.first.sizeBytes);
    expect(pendingDownloadLine(0, 0), isNull);
    expect(
        pendingDownloadLine(
            totalBytesFor(ModelGroup.egg2), totalBytesFor(ModelGroup.paddle)),
        '还需下载约 332.6 MB（核心 301.5 MB + OCR 31.1 MB），建议在 Wi-Fi 下进行');
    expect(pendingDownloadLine(0, totalBytesFor(ModelGroup.paddle)),
        '还需下载约 31.1 MB（OCR 31.1 MB），建议在 Wi-Fi 下进行');
  });

  testWidgets('页顶「还需下载约」行：按未就绪件合计，全就绪后隐藏', (tester) async {
    store = ModelDownloadStore.configure(baseDir: base,
        runnerForTests: (group, token, emit) async {});
    await tester.pumpWidget(pageApp());
    await tester.pumpAndSettle();

    expect(
        find.text('还需下载约 332.6 MB（核心 301.5 MB + OCR 31.1 MB），建议在 Wi-Fi 下进行'),
        findsOneWidget);

    // 整组落盘：稀疏文件只定长不写内容（statusOf 只看存在+大小）。
    void presetAll(ModelGroup group) {
      for (final a in assetsFor(group)) {
        final f = File('${base.path}/${a.devicePath}')
          ..parent.createSync(recursive: true);
        final raf = f.openSync(mode: FileMode.write);
        raf.truncateSync(a.sizeBytes);
        raf.closeSync();
      }
    }

    // 盘态变化不经 stream 通知：退出重进重读（与用户真实路径一致）。
    Future<void> reenter() async {
      await tester.pumpWidget(const MaterialApp(home: Text('其他页面')));
      await tester.pump();
      await tester.pumpWidget(pageApp());
      await tester.pumpAndSettle();
    }

    presetAll(ModelGroup.egg2);
    await reenter();
    expect(find.text('还需下载约 31.1 MB（OCR 31.1 MB），建议在 Wi-Fi 下进行'),
        findsOneWidget);

    presetAll(ModelGroup.paddle);
    await reenter();
    expect(find.textContaining('还需下载约'), findsNothing, reason: '两组全就绪不再显示');
  });
}
