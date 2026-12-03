import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:juyue_album/ui/pages/album_page.dart';
import 'package:juyue_album/features/scan/permission_controller.dart';

import '../../helpers/ui_kit.dart' show FakePermissionController;
import 'package:juyue_album/ui/widgets/text_tabs.dart';

void main() {
  group('高级分组开关', () {
    testWidgets('开关开启时相册页有四个选项（按事件/网格/按目录/按类型）', (tester) async {
      // 设置高级分组开关开启
      SharedPreferences.setMockInitialValues({
        'advanced_grouping': true,
      });

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            permissionControllerProvider.overrideWith(
              () => FakePermissionController(),
            ),
          ],
          child: const MaterialApp(
            home: AlbumPage(),
          ),
        ),
      );

      await tester.pump();

      // 查找 TextTabs
      final textTabs = find.byType(TextTabs<GroupBy>);
      expect(textTabs, findsOneWidget);

      final widget = tester.widget<TextTabs<GroupBy>>(textTabs);

      // 断言：有四个选项
      expect(widget.tabs.length, equals(4),
          reason: '开关开启时应由四个分组选项');

      final values = widget.tabs.map((t) => t.value).toList();
      expect(values, contains(GroupBy.events));
      expect(values, contains(GroupBy.grid));
      expect(values, contains(GroupBy.dir));
      expect(values, contains(GroupBy.modality));
    });
  });
}

