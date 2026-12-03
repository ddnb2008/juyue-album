// test/ui/pages/album_page_multiselect_test.dart
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:juyue_album/ui/pages/album_page.dart';

void main() {
  testWidgets('_AlbumPageState 选择模式初始关闭', (tester) async {
    SharedPreferences.setMockInitialValues({});

    await tester.pumpWidget(
      const ProviderScope(
        child: MaterialApp(home: AlbumPage()),
      ),
    );
    // 验证初始状态：AppBar 显示「相册」而非「已选 N 张」
    expect(find.text('相册'), findsOneWidget);
    expect(find.textContaining('已选'), findsNothing);
  });
}