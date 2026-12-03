import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/ui/widgets/photo_image.dart';

void main() {
  group('PhotoImage 异步文件检查（P1-16）', () {
    testWidgets('path 不存在时 widget 正常构建，不抛异常', (tester) async {
      // The key behavior change: no existsSync() call
      // Image.file will handle the error via errorBuilder in real environment
      // In test environment, we just verify no exception is thrown during build
      await tester.pumpWidget(MaterialApp(
          home: const Scaffold(body: PhotoImage(path: '/nonexistent/path.jpg'))));
      await tester.pumpAndSettle();
      // Verify PhotoImage widget is in the tree (no exception thrown)
      expect(find.byType(PhotoImage), findsOneWidget);
    });

    testWidgets('path 为 null 直接显示占位，零 I/O', (tester) async {
      await tester.pumpWidget(MaterialApp(
          home: const Scaffold(body: PhotoImage(path: null))));
      await tester.pumpAndSettle();
      expect(find.byIcon(Icons.image_outlined), findsOneWidget);
    });

    testWidgets('borderRadius 仍正常工作', (tester) async {
      await tester.pumpWidget(MaterialApp(
          home: const Scaffold(
              body: PhotoImage(path: null, borderRadius: 12))));
      await tester.pumpAndSettle();
      expect(find.byType(ClipRRect), findsOneWidget);
    });

    testWidgets('文件存在时正常渲染', (tester) async {
      // 创建临时文件
      final dir = Directory.systemTemp.createTempSync('photo_image_test');
      final file = File('${dir.path}/test.jpg');
      file.writeAsBytesSync(List.filled(64, 0xff));

      await tester.pumpWidget(MaterialApp(
          home: Scaffold(body: PhotoImage(path: file.path))));
      await tester.pumpAndSettle();

      // 清理
      dir.deleteSync(recursive: true);
    });
  });
}