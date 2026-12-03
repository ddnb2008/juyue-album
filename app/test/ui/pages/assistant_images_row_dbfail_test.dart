/// fix-round1 MAJOR 回归锁（2026-11-10）：助手页 ImagesRow 臂旧代码 `db!`
/// 在 appDatabaseProvider 失败时炸 build，全局 ErrorWidget 接管成
/// 「启动时遇到问题，请重启应用」——既误导（会话流还在）且重启治不了。
/// 修后：db 为 null 时渲染一行内联提示，不抛、不接管全屏。
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/data/llm/agent_client.dart';
import 'package:juyue_album/features/agent/assistant_controller.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart';
import 'package:juyue_album/ui/pages/assistant_page.dart';
import 'package:juyue_album/ui/widgets/images_row_widget.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 只在读取时抛错的 DB provider：模拟库文件损坏/打开失败。
final _failingDbProvider = appDatabaseProvider.overrideWith(
  (ref) async => throw DatabaseOpenException(
    Exception('probe injected'),
    '探针注入：库打不开',
  ),
);

class _OfflineChannelForTest implements AgentChannel {
  @override
  Stream<AgentStreamEvent> streamChat({
    required List<WireMessage> messages,
    required List<Map<String, Object?>> tools,
  }) async* {
    throw StateError('offline test channel');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets('库打开失败 + 会话含 ImagesRow → build 不抛、出内联提示', (tester) async {
    // controller 用独立真库（不受失败 provider 影响），页面级
    // appDatabaseProvider 用抛错 provider——复现「会话流在、库不可用」。
    final tmp = Directory.systemTemp.createTempSync('assistant_dbfail_');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final controllerDb = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(controllerDb.close);

    final container = ProviderContainer(overrides: [
      _failingDbProvider,
      assistantControllerProvider.overrideWith(
        (ref) => AssistantController.forTest(controllerDb, _OfflineChannelForTest())
          ..state = AssistantState(
              entries: [ImagesRow(['probe_p1', 'probe_p2'])]),
      ),
    ]);
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: AssistantPage()),
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));

    // 关键断言一：build 期间零异常（旧代码此处是 null check 抛错）。
    final ex = tester.takeException();
    expect(ex, isNull, reason: '库打不开时 ImagesRow 臂不得炸 build，实际: $ex');

    // 关键断言二：内联中文提示在屏（而非全局错误页/裸 ErrorWidget）。
    expect(find.text('资料库不可用，无法显示照片'), findsOneWidget);
    // 旧路径产物不该出现：ImagesRowWidget 未构建、强制解包错误不存在。
    expect(find.byType(ImagesRowWidget), findsNothing);
  });
}
