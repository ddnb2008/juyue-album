import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:juyue_album/ui/pages/settings_page.dart';
import 'package:juyue_album/core/config/api_keys.dart';
import 'package:juyue_album/features/pipeline/pipeline_controller.dart';

class _FakePipelineNotifier extends PipelineController {
  _FakePipelineNotifier();
  @override
  PipelineState build() => const PipelineState(phase: PipelinePhase.idle);
}

void main() {
  setUp(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    await ApiKeysStore.load();
  });

  Widget buildTestApp() {
    return ProviderScope(
      overrides: [
        pipelineControllerProvider.overrideWith(() => _FakePipelineNotifier()),
        pipelineStageProgressProvider.overrideWith((ref) => const (0, 0)),
      ],
      child: const MaterialApp(
        home: Scaffold(
          body: SettingsPage(),
        ),
      ),
    );
  }

  // S2（2026-11-26）：密钥小节下沉到开发者之后——设置页 ListView 惰性构建，
  // 断言密钥行前须先把它滚进视口。
  Future<void> scrollToJudgeKey(WidgetTester tester) async {
    await tester.scrollUntilVisible(
      find.text('qwen-vl Judge Key'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
  }

  testWidgets('S2：密钥行位于「使用自己的密钥（可选）」小节，「关于」小节已删除',
      (tester) async {
    await tester.pumpWidget(buildTestApp());
    await tester.pumpAndSettle();

    // 首屏不再以密钥开头：密钥行在首屏（含缓存区）之外，尚未构建。
    expect(find.text('qwen-vl Judge Key'), findsNothing);
    expect(find.text('使用自己的密钥（可选）'), findsNothing);

    await scrollToJudgeKey(tester);
    expect(find.text('qwen-vl Judge Key'), findsOneWidget);
    expect(find.text('使用自己的密钥（可选）'), findsOneWidget,
        reason: '密钥行挂在小节标题下');
    expect(find.text('关于'), findsNothing, reason: '空「关于」小节已删除');
  });

  testWidgets('长按已配置key项弹出确认对话框且含「清除」字样', (tester) async {
    // 先配置一个key
    await ApiKeysStore.save(judge: 'test-key-123');

    await tester.pumpWidget(buildTestApp());
    await tester.pumpAndSettle();
    await scrollToJudgeKey(tester);

    // 找到judge key的ListTile
    final judgeTile = find.text('qwen-vl Judge Key');
    expect(judgeTile, findsOneWidget);

    // 长按该tile
    await tester.longPress(judgeTile);
    await tester.pumpAndSettle();

    // 验证对话框出现且含「清除」字样
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.textContaining('清除'), findsWidgets);
    expect(find.text('取消'), findsOneWidget);
  });

  testWidgets('点取消后_current不变（subtitle仍「已自定义」）', (tester) async {
    // 先配置一个key
    await ApiKeysStore.save(judge: 'test-key-456');

    await tester.pumpWidget(buildTestApp());
    await tester.pumpAndSettle();
    await scrollToJudgeKey(tester);

    // 验证初始状态：已自定义
    expect(find.textContaining('已自定义'), findsOneWidget);

    // 长按打开对话框
    final judgeTile = find.text('qwen-vl Judge Key');
    await tester.longPress(judgeTile);
    await tester.pumpAndSettle();

    // 点取消
    final cancelBtn = find.text('取消');
    await tester.tap(cancelBtn);
    await tester.pumpAndSettle();

    // 验证对话框消失
    expect(find.byType(AlertDialog), findsNothing);

    // 验证subtitle仍为「已自定义」
    expect(find.textContaining('已自定义'), findsOneWidget);

    // 验证key仍在存储中
    final keys = await ApiKeysStore.load();
    expect(keys['judge'], equals('test-key-456'));
  });

  testWidgets('点清除后subtitle变「未配置」', (tester) async {
    // 先配置一个key
    await ApiKeysStore.save(judge: 'test-key-789');

    await tester.pumpWidget(buildTestApp());
    await tester.pumpAndSettle();
    await scrollToJudgeKey(tester);

    // 验证初始状态：已自定义
    expect(find.textContaining('已自定义'), findsOneWidget);

    // 长按打开对话框
    final judgeTile = find.text('qwen-vl Judge Key');
    await tester.longPress(judgeTile);
    await tester.pumpAndSettle();

    // 点清除按钮
    final clearBtn = find.text('清除');
    await tester.tap(clearBtn);
    await tester.pumpAndSettle();

    // 验证对话框消失
    expect(find.byType(AlertDialog), findsNothing);

    // 验证subtitle变为「未配置」
    expect(find.textContaining('未配置'), findsOneWidget);

    // 验证key已从存储清除
    final keys = await ApiKeysStore.load();
    expect(keys['judge'], equals(''));
  });

  testWidgets('保存成功SnackBar文案为「已保存，使用时验证」', (tester) async {
    await tester.pumpWidget(buildTestApp());
    await tester.pumpAndSettle();
    await scrollToJudgeKey(tester);

    // 点击judge key tile打开编辑对话框
    final judgeTile = find.text('qwen-vl Judge Key');
    await tester.tap(judgeTile);
    await tester.pumpAndSettle();

    // 在输入框输入key
    final input = find.byType(TextField);
    await tester.enterText(input, 'new-test-key');
    await tester.pump();

    // 点保存按钮
    final saveBtn = find.text('保存');
    await tester.tap(saveBtn);
    await tester.pumpAndSettle();

    // 验证SnackBar出现且文案正确
    expect(find.byType(SnackBar), findsOneWidget);
    expect(find.text('已保存，使用时验证'), findsOneWidget);
  });

}
