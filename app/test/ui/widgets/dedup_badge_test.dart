// dedup 压缩角标测试（2026-09-20）：N≥2 显示、N<2 不显示、组员折叠。
// C16-1 补测（2026-10-15）：showDedupSheet 含 AnimatedSize 平滑展开。
//
// 实现侧说明：DedupBadge 返回 Positioned（角标自定位右下角），契约是
// 必须作为 Stack 子 widget 使用（真实接线两处均为 Stack 包原图 + 角标）。
// 因此：①测试宿主用 Stack 包裹（Scaffold body 是 CustomMultiChildLayout，
// 裸放 Positioned 会抛 Incorrect use of ParentDataWidget——brief 原始
// 用例的笔误）；②「N<2 不渲染」按可见产物断言（widget 常驻树内，
//  byType 恒命中自身，无法用 findsNothing 表达）。
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/dedup_merge_dao.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/ui/widgets/dedup_badge.dart';

void main() {
  testWidgets('DedupBadge N>=2 显示数字', (tester) async {
    await tester.pumpWidget(const MaterialApp(
        home: Scaffold(
            body: Stack(children: [DedupBadge(count: 3)]))));
    expect(find.text('3'), findsOneWidget);
  });

  testWidgets('DedupBadge N<2 不渲染', (tester) async {
    await tester.pumpWidget(const MaterialApp(
        home: Scaffold(
            body: Stack(children: [DedupBadge(count: 1)]))));
    // 无角标可见产物：不出现数字，也不出现 Positioned 角标本体。
    expect(find.text('1'), findsNothing);
    expect(find.byType(Positioned), findsNothing);
  });

  // C16-1 补测：showDedupSheet 展开区域含 AnimatedSize 平滑高度过渡。
  group('showDedupSheet C16-1 AnimatedSize 契约', () {
    late Directory tmp;
    late AppDatabase db;

    setUp(() {
      tmp = Directory.systemTemp.createTempSync('dedup_badge_test');
      db = AppDatabase.openAt(
          File('${tmp.path}${Platform.pathSeparator}album.db'));
      // 构造 3 个 photoMeta（keep + 2 members）供 sheet 渲染。
      for (final id in ['keep1', 'm1', 'm2']) {
        db.photoMeta.upsert(PhotoMeta(
            id: id,
            path: '/tmp/$id.jpg',
            sha256: 'sha_$id',
            modality: MediaModality.photo,
            timeSource: TimeSource.exif,
            exifTime: DateTime(2026, 7, 16)));
      }
      // 写入 dedup_merge：m1/m2 都指向 keep1。
      db.dedupMerge.replaceAll([
        const MergeGroup(memberId: 'm1', keepId: 'keep1', stage: 's1'),
        const MergeGroup(memberId: 'm2', keepId: 'keep1', stage: 's1'),
      ]);
    });

    tearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });

    testWidgets('AnimatedSize widget 存在于 sheet 内', (tester) async {
      await tester.pumpWidget(MaterialApp(
        home: Builder(builder: (ctx) => Scaffold(
              body: Center(
                child: ElevatedButton(
                  onPressed: () => showDedupSheet(ctx, db, 'keep1', (_) {}),
                  child: const Text('open'),
                ),
              ),
            )),
      ));
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      // 契约：showDedupSheet 展开区域包 AnimatedSize（kMotionStandard）。
      expect(find.byType(AnimatedSize), findsOneWidget);
    });

    testWidgets('展开后成员数正确渲染（keep + 2 members = 3 格）',
        (tester) async {
      await tester.pumpWidget(MaterialApp(
        home: Builder(builder: (ctx) => Scaffold(
              body: Center(
                child: ElevatedButton(
                  onPressed: () => showDedupSheet(ctx, db, 'keep1', (_) {}),
                  child: const Text('open'),
                ),
              ),
            )),
      ));
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      // GridView 内 itemCount = members.length = 3（keep + m1 + m2）。
      // 用 ColoredBox（thumbPath=null 时渲染 ColoredBox(Colors.black12)）计数。
      expect(find.byType(ColoredBox), findsAtLeastNWidgets(3));
      // AnimatedSize 存在不破坏成员数断言。
      expect(find.byType(AnimatedSize), findsOneWidget);
    });

    testWidgets('onLongPressGroup 回调触发并传全组成员 id', (tester) async {
      List<String>? capturedIds;
      await tester.pumpWidget(MaterialApp(
        home: Builder(builder: (ctx) => Scaffold(
              body: Center(
                child: ElevatedButton(
                  onPressed: () => showDedupSheet(
                    ctx,
                    db,
                    'keep1',
                    (_) {},
                    onLongPressGroup: (ids) => capturedIds = ids,
                  ),
                  child: const Text('open'),
                ),
              ),
            )),
      ));
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      // sheet 已打开，GridView 已渲染
      expect(find.byType(GridView), findsOneWidget);
      // 找到 GridView 内的 ColoredBox（thumbPath=null 时渲染的占位符）
      final coloredBoxes = find.descendant(
        of: find.byType(GridView),
        matching: find.byType(ColoredBox),
      );
      expect(tester.widgetList(coloredBoxes).length, greaterThanOrEqualTo(3));
      // 长按第一个 ColoredBox（触发其父 GestureDetector 的 onLongPress）
      await tester.longPress(coloredBoxes.first, warnIfMissed: false);
      await tester.pumpAndSettle();
      // 契约：回调触发，传入全部成员 id（keep + m1 + m2 = 3 个）
      expect(capturedIds, isNotNull);
      expect(capturedIds!.length, 3);
      expect(capturedIds, containsAll(['keep1', 'm1', 'm2']));
      // sheet 已关闭（AnimatedSize 消失）
      expect(find.byType(AnimatedSize), findsNothing);
    });

    testWidgets('onLongPressGroup 为 null 时长按无反应', (tester) async {
      await tester.pumpWidget(MaterialApp(
        home: Builder(builder: (ctx) => Scaffold(
              body: Center(
                child: ElevatedButton(
                  onPressed: () => showDedupSheet(ctx, db, 'keep1', (_) {}),
                  child: const Text('open'),
                ),
              ),
            )),
      ));
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      expect(find.byType(GridView), findsOneWidget);
      final coloredBoxes = find.descendant(
        of: find.byType(GridView),
        matching: find.byType(ColoredBox),
      );
      expect(tester.widgetList(coloredBoxes).length, greaterThanOrEqualTo(3));
      await tester.longPress(coloredBoxes.first, warnIfMissed: false);
      await tester.pumpAndSettle();
      // sheet 仍在（未关闭）
      expect(find.byType(AnimatedSize), findsOneWidget);
    });
  });
}
