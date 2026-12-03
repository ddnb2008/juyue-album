// B1 批：详情页 info 钮 null 守卫——照片行被删（或 DB 加载窗）时
// _currentMeta()==null，此前 _InfoSheet(meta: _currentMeta()!) 强解包崩溃。
// 本测复现「页面在位 → 行消失 → 点 info」链路：守卫生效=无崩溃无 sheet。
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:juyue_album/features/scan/ingest_controller.dart'
    show appDatabaseProvider;
import 'package:juyue_album/ui/pages/photo_detail_page.dart';

import '../../helpers/db_kit.dart';

void main() {
  testWidgets('照片行消失后点 info：不崩、不弹 sheet（null 判空早退）',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final db = tempDb();
    db.photoMeta.upsert(testPhotoMeta('p1'));

    final container = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async => db),
    ]);
    addTearDown(container.dispose);

    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: PhotoDetailPage(photoId: 'p1')),
    ));
    await tester.pumpAndSettle();
    expect(find.byTooltip('详细信息'), findsOneWidget);

    // 行消失（等价：另一端软删后页未刷新）。
    db.db.execute("DELETE FROM photo_meta WHERE id = 'p1'");

    await tester.tap(find.byTooltip('详细信息'));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull,
        reason: 'meta==null 应早退，不应强解包崩溃');
    // info sheet 未打开（_InfoSheet 首行含「路径」行）。
    expect(find.text('路径'), findsNothing);
  });
}
