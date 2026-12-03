import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:juyue_album/ui/pages/album_page.dart';
import 'package:juyue_album/features/scan/permission_controller.dart';

import '../../helpers/ui_kit.dart' show FakePermissionController;
import 'package:juyue_album/ui/widgets/text_tabs.dart';

void main() {
  group('相册页分组切换按钮', () {
    testWidgets('TextTabs 只有按事件和网格两个选项', (tester) async {
      // 设置必要的 mock
      SharedPreferences.setMockInitialValues({});

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            // 覆盖权限状态为已授权，以便显示分组切换按钮
            permissionControllerProvider.overrideWith(
              () => FakePermissionController(),
            ),
          ],
          child: const MaterialApp(
            home: AlbumPage(),
          ),
        ),
      );

      // Pump once to trigger initial frame
      await tester.pump();

      // 查找 TextTabs
      final textTabs = find.byType(TextTabs<GroupBy>);
      expect(textTabs, findsOneWidget, reason: '应找到分组切换标签');

      // 获取 TextTabs widget
      final widget = tester.widget<TextTabs<GroupBy>>(textTabs);

      // 断言：只有两个选项
      expect(widget.tabs.length, equals(2),
          reason: '应只有两个分组选项');

      // 断言：选项内容为按事件和网格
      final values = widget.tabs.map((t) => t.value).toList();
      expect(values, contains(GroupBy.events), reason: '应包含按事件选项');
      expect(values, contains(GroupBy.grid), reason: '应包含网格选项');

      // 断言：不包含按目录、按类型
      expect(values, isNot(contains(GroupBy.dir)),
          reason: '不应包含按目录选项');
      expect(values, isNot(contains(GroupBy.modality)),
          reason: '不应包含按类型选项');
    });
  });
}

