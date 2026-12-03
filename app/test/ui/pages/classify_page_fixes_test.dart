// B1/B2 批 discretionary fix round 判别测试：
// 1. s9 人物头像空白——封面缺失/解码中显示占位（不再整格空白）；
//    existsSync 逐帧 IO 移除后缺文件由 errorBuilder 兜底。
// 2. 簇卡「更多操作」钮不再叠在缩略图/CountPill 上（宽窄两布局）。
// 3. 重命名分组对话框空输入禁用确定钮（实时随输入变化）。
// 4. 分类页错误态=友好文案+显式重试（裸异常不上屏）。
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/features/classify/classify_data.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show appDatabaseProvider;
import 'package:juyue_album/ui/pages/classify_page.dart';
import 'package:juyue_album/ui/widgets/photo_image.dart';

import '../../helpers/db_kit.dart';

ClassifySection _sectionWithThumb() => ClassifySection(
      title: '生活',
      entries: [
        const ClassifyEntry(
          clusterId: 'c1',
          label: '组A',
          count: 3,
          memberIds: ['p1', 'p2', 'p3'],
          thumbs: [(path: '/tmp/x.jpg', pid: 'p1', count: 1)],
        ),
      ],
    );

Future<void> _pumpClassify(
  WidgetTester tester, {
  required AppDatabase db,
  List<ClassifySection> sections = const [],
  List<PersonCardData> people = const [],
  Future<List<ClassifySection>> Function()? sectionsOverride,
}) async {
  SharedPreferences.setMockInitialValues({});
  final container = ProviderContainer(overrides: [
    appDatabaseProvider.overrideWith((ref) async => db),
    classifySectionsProvider.overrideWith((ref) =>
        sectionsOverride != null
            ? sectionsOverride()
            : Future.value(sections)),
    peopleProvider.overrideWith((ref) => Future.value(people)),
    totalPeopleCountProvider.overrideWith((ref) => Future.value(people.length)),
  ]);
  addTearDown(container.dispose);
  await tester.pumpWidget(UncontrolledProviderScope(
    container: container,
    child: const MaterialApp(home: ClassifyPage()),
  ));
  // 定长推进：loading 帧是 shimmer（不可 settle），data/error 异步落地
  // 在前几帧内完成，20 帧足以覆盖 Image.file errorBuilder 兜底。
  for (var i = 0; i < 20; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
  tester.takeException();
}

void main() {
  late AppDatabase db;

  setUp(() {
    db = tempDb();
  });

  tearDown(() => db.close());

  testWidgets('s9：封面文件缺失时头像显示占位图标（不再整格空白）', (tester) async {
    const person = PersonCardData(
      id: 'u1',
      name: null,
      photoIds: ['a', 'b'],
      coverPath: '/nonexistent/cover.jpg',
    );
    await _pumpClassify(tester, db: db, people: [person]);

    // existsSync 移除后走 Image.file errorBuilder → _PersonPlaceholder。
    expect(find.byIcon(Icons.person), findsOneWidget,
        reason: '封面缺失应显示占位图标而非空白圆');
    // button 语义在位（裸 GestureDetector 无可达性角色的缺口）。
    final semis = tester.widgetList<Semantics>(find.ancestor(
        of: find.byIcon(Icons.person), matching: find.byType(Semantics)));
    expect(semis.any((s) => s.properties.button ?? false), isTrue);
  });

  testWidgets('宽布局：更多操作钮在缩略图条之后（不再叠压右上角）', (tester) async {
    await _pumpClassify(tester, db: db, sections: [_sectionWithThumb()]);

    final menuRect = tester.getRect(find.byTooltip('更多操作'));
    final thumbRect = tester.getRect(find.byType(PhotoImage).first);
    expect(menuRect.left, greaterThanOrEqualTo(thumbRect.right),
        reason: '菜单钮应整格在缩略图右侧，而非 Positioned 叠在其上');
    // 菜单链路仍可用。
    await tester.tap(find.byTooltip('更多操作'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('重命名'), findsOneWidget);
  });

  testWidgets('窄布局：更多操作钮收进标题行尾，不再叠压 CountPill', (tester) async {
    tester.view.physicalSize = const Size(400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await _pumpClassify(tester, db: db, sections: [_sectionWithThumb()]);

    final menuRect = tester.getRect(find.byTooltip('更多操作'));
    final pillRect = tester.getRect(find.text('3 张'));
    final thumbRect = tester.getRect(find.byType(PhotoImage).first);
    expect(pillRect.right, lessThanOrEqualTo(menuRect.left),
        reason: 'CountPill 不应被菜单钮覆盖');
    expect(menuRect.bottom, lessThanOrEqualTo(thumbRect.top),
        reason: '菜单钮在标题行（上方），不与缩略图条重叠');
  });

  testWidgets('重命名对话框：空输入禁用确定钮、输入后恢复（实时）', (tester) async {
    await _pumpClassify(tester, db: db, sections: [_sectionWithThumb()]);

    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('重命名'));
    await tester.pumpAndSettle();

    // 预填「组A」非空 → 可点。
    var confirm = tester
        .widget<FilledButton>(find.widgetWithText(FilledButton, '确定'))
        .onPressed;
    expect(confirm, isNotNull);

    // 清空 → 禁用（此前空白点确定=静默 no-op 零反馈）。
    await tester.enterText(find.byType(TextField), '');
    await tester.pump(const Duration(milliseconds: 50));
    confirm = tester
        .widget<FilledButton>(find.widgetWithText(FilledButton, '确定'))
        .onPressed;
    expect(confirm, isNull);

    // 重新输入 → 恢复可点。
    await tester.enterText(find.byType(TextField), '新名');
    await tester.pump(const Duration(milliseconds: 50));
    confirm = tester
        .widget<FilledButton>(find.widgetWithText(FilledButton, '确定'))
        .onPressed;
    expect(confirm, isNotNull);
  });

  testWidgets('C1: 簇菜单「解除分组」用中性图标，对话框说明照片不消失', (tester) async {
    await _pumpClassify(tester, db: db, sections: [_sectionWithThumb()]);

    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    expect(find.text('解除分组'), findsOneWidget);
    expect(find.byIcon(Icons.call_split), findsOneWidget);
    expect(find.byIcon(Icons.delete_forever), findsNothing);

    await tester.tap(find.text('解除分组'));
    await tester.pumpAndSettle();
    expect(find.textContaining('照片不会消失'), findsOneWidget);
    expect(find.text('确定解除'), findsOneWidget);
  });

  testWidgets('错误态：友好文案+显式重试（重试真实触发 invalidate）', (tester) async {
    var calls = 0;
    await _pumpClassify(
      tester,
      db: db,
      sectionsOverride: () async {
        calls++;
        throw StateError('boom');
      },
    );

    expect(find.text('读取失败'), findsOneWidget);
    expect(find.text('分类数据暂时读不出来，请重试。'), findsOneWidget,
        reason: '裸异常不上屏');
    expect(find.textContaining('StateError'), findsNothing);
    expect(calls, 1);

    await tester.tap(find.text('重试'));
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(calls, 2, reason: '重试按钮应触发 provider invalidate 重读');
  });
}
