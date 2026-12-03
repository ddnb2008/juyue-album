import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:juyue_album/features/album/time_granularity.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/ui/widgets/text_tabs.dart';

void main() {
  group('TimeGranularity 视图切换', () {
    testWidgets('Day视图默认显示', (tester) async {
      SharedPreferences.setMockInitialValues({});

      final container = ProviderContainer(overrides: [
        mergedLibraryProvider.overrideWith((ref) async => [
          PhotoMeta(
            id: 'p1',
            path: '/path1',
            sha256: 'hash1',
            modality: MediaModality.photo,
            exifTime: DateTime(2026, 10, 14),
          ),
        ]),
      ]);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(
            home: Scaffold(
              body: _TestBody(),
            ),
          ),
        ),
      );

      // Wait for provider to load
      await tester.pumpAndSettle();

      // Verify TimeGranularity tabs are present
      expect(find.text('日'), findsOneWidget);
      expect(find.text('周'), findsOneWidget);
      expect(find.text('月'), findsOneWidget);
    });

    testWidgets('点击周按钮切换到周视图', (tester) async {
      SharedPreferences.setMockInitialValues({});

      final container = ProviderContainer(overrides: [
        mergedLibraryProvider.overrideWith((ref) async => [
          PhotoMeta(
            id: 'p1',
            path: '/path1',
            sha256: 'hash1',
            modality: MediaModality.photo,
            exifTime: DateTime(2026, 10, 14),
          ),
        ]),
      ]);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(
            home: Scaffold(
              body: _TestBody(),
            ),
          ),
        ),
      );

      await tester.pumpAndSettle();

      // Tap week tab
      await tester.tap(find.text('周'));
      await tester.pumpAndSettle();

      // Verify state changed
      expect(
          container.read(timeGranularityProvider), TimeGranularity.week);
    });

    testWidgets('点击月按钮切换到月视图', (tester) async {
      SharedPreferences.setMockInitialValues({});

      final container = ProviderContainer(overrides: [
        mergedLibraryProvider.overrideWith((ref) async => [
          PhotoMeta(
            id: 'p1',
            path: '/path1',
            sha256: 'hash1',
            modality: MediaModality.photo,
            exifTime: DateTime(2026, 10, 14),
          ),
        ]),
      ]);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(
            home: Scaffold(
              body: _TestBody(),
            ),
          ),
        ),
      );

      await tester.pumpAndSettle();

      // Tap month tab
      await tester.tap(find.text('月'));
      await tester.pumpAndSettle();

      // Verify state changed
      expect(
          container.read(timeGranularityProvider), TimeGranularity.month);
    });
  });
}

class _TestBody extends ConsumerWidget {
  const _TestBody();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final photos = ref.watch(mergedLibraryProvider);
    final granularity = ref.watch(timeGranularityProvider);

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
          child: TextTabs<TimeGranularity>(
            tabs: const [
              (value: TimeGranularity.day, label: '日'),
              (value: TimeGranularity.week, label: '周'),
              (value: TimeGranularity.month, label: '月'),
            ],
            selected: granularity,
            onSelected: (g) => ref.read(timeGranularityProvider.notifier).set(g),
          ),
        ),
        Expanded(
          child: photos.when(
            loading: () => const CircularProgressIndicator(),
            error: (e, _) => Text('Error: $e'),
            data: (list) => Text('Photos: ${list.length}'),
          ),
        ),
      ],
    );
  }
}
