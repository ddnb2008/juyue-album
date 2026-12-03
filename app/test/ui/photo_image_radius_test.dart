import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/ui/tokens.dart';
import 'package:juyue_album/ui/widgets/photo_image.dart';

void main() {
  testWidgets('borderRadius=null 维持现状：不包 ClipRRect', (tester) async {
    await tester.pumpWidget(MaterialApp(
        home: const Scaffold(body: PhotoImage(path: null))));
    expect(find.byType(ClipRRect), findsNothing);
  });

  testWidgets('borderRadius 设值：placeholder 路径也包 ClipRRect 且半径正确', (tester) async {
    await tester.pumpWidget(MaterialApp(
        home: const Scaffold(
            body: PhotoImage(path: null, borderRadius: AppRadius.s))));
    final clip = tester.widget<ClipRRect>(find.byType(ClipRRect));
    expect(clip.borderRadius, BorderRadius.circular(AppRadius.s));
  });

  testWidgets('无效路径回退 placeholder 且应用 borderRadius', (tester) async {
    await tester.pumpWidget(MaterialApp(
        home: const Scaffold(
            body: PhotoImage(path: '/nonexistent.jpg', borderRadius: AppRadius.m))));
    // ClipRRect 应立即存在（borderRadius 设值即包裹）
    expect(find.byType(ClipRRect), findsOneWidget);
    final clip = tester.widget<ClipRRect>(find.byType(ClipRRect));
    expect(clip.borderRadius, BorderRadius.circular(AppRadius.m));
  });
}