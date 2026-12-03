import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:juyue_album/ui/pages/album_page.dart';
import 'package:juyue_album/features/scan/permission_controller.dart';

import '../../helpers/ui_kit.dart' show FakePermissionController;
import 'package:juyue_album/ui/widgets/text_tabs.dart';

void main() {
  group('相册页默认分组', () {
    testWidgets('默认选中按事件（GroupBy.events）', (tester) async {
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

      // Pump once to trigger initial frame (no pumpAndSettle to avoid timeout)
      await tester.pump();

      // 查找 TextTabs
      final textTabs = find.byType(TextTabs<GroupBy>);
      expect(textTabs, findsOneWidget, reason: '应找到分组切换标签');

      // 获取 TextTabs widget 并检查选中状态
      final widget = tester.widget<TextTabs<GroupBy>>(textTabs);

      // 断言：默认选中的是 GroupBy.events
      expect(widget.selected, equals(GroupBy.events),
          reason: '默认应选中按事件');
    });
  });
}

