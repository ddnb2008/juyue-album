import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:juyue_album/ui/widgets/albums_strip.dart';
import 'package:juyue_album/features/album/user_albums_provider.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show libraryVersionProvider;

void main() {
  testWidgets('AlbumsStrip 无相册时隐藏', (tester) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          userAlbumsProvider.overrideWith((ref) async => []),
        ],
        child: const MaterialApp(home: Scaffold(body: AlbumsStrip())),
      ),
    );

    await tester.pumpAndSettle();

    expect(find.byType(AlbumsStrip), findsOneWidget);
    expect(find.byType(ListView), findsNothing);
  });

  testWidgets('AlbumsStrip 有相册时显示横滑列表', (tester) async {
    final albums = [
      ('ua_001', '旅行', '/path/cover1.jpg', 10),
      ('ua_002', '美食', '/path/cover2.jpg', 5),
    ];

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          userAlbumsProvider.overrideWith((ref) async => albums),
        ],
        child: const MaterialApp(home: Scaffold(body: AlbumsStrip())),
      ),
    );

    await tester.pumpAndSettle();

    expect(find.byType(AlbumsStrip), findsOneWidget);
    expect(find.byType(ListView), findsOneWidget);
    expect(find.text('旅行'), findsOneWidget);
    expect(find.text('美食'), findsOneWidget);
    expect(find.text('10 张'), findsOneWidget);
    expect(find.text('5 张'), findsOneWidget);
    expect(find.text('查看全部 →'), findsOneWidget);
  });

  testWidgets('后台重查期间旧内容原位保留（skipLoadingOnReload）', (tester) async {
    var slow = false;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          userAlbumsProvider.overrideWith((ref) async {
            // 生产接线：user_albums_provider 里 watch libraryVersionProvider，
            // bump 触发重查。这里复用真版本 provider，模拟后台整理 bump。
            ref.watch(libraryVersionProvider);
            if (slow) {
              await Future<void>.delayed(const Duration(milliseconds: 500));
            }
            return [('ua_001', slow ? '新相册' : '旅行', '/path/cover.jpg', 1)];
          }),
        ],
        child: const MaterialApp(home: Scaffold(body: AlbumsStrip())),
      ),
    );

    await tester.pumpAndSettle();
    expect(find.text('旅行'), findsOneWidget);

    slow = true;
    final container = ProviderScope.containerOf(
      tester.element(find.byType(AlbumsStrip)),
    );
    container.read(libraryVersionProvider.notifier).bump();
    await tester.pump(); // 重查启动（慢速 500ms）

    // 重查期间旧内容原位保留：不闪空、不闪骨架。
    expect(find.text('旅行'), findsOneWidget);
    expect(find.byType(ListView), findsOneWidget);

    // pumpAndSettle 不会推进 fake clock（无待定帧时立即返回），
    // 显式 pump 越过 500ms 延迟让新数据落地。
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump();
    // 新数据到位后原位换新。
    expect(find.text('新相册'), findsOneWidget);
    expect(find.text('旅行'), findsNothing);
  });
}
