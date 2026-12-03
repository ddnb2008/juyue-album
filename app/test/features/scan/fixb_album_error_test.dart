/// FIX 2：album_page 的 mergedLibraryProvider 出错分支不再是裸英文异常。
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/pipeline/pipeline_controller.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart';
import 'package:juyue_album/features/scan/permission_controller.dart';
import 'package:juyue_album/ui/pages/album_page.dart';
import 'package:juyue_album/ui/widgets/db_error_screen.dart';

import '../../helpers/ui_kit.dart' show FakePermissionController;

/// 录制型管线 fake：隔离首帧 postFrame 的真管线链（同 album_page_resume 惯用法）。
class _RecordingPipeline extends PipelineController {
  @override
  Future<bool> runIfNeeded({bool force = false}) async => false;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('mergedLibraryProvider 错误 → DbErrorScreen（资料库打不开）',
      (tester) async {
    final tmp = Directory.systemTemp.createTempSync('fixb_album_error_');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final db = AppDatabase.openAt(
        File('${tmp.path}${Platform.pathSeparator}album.db'));
    addTearDown(db.close);

    final container = ProviderContainer(overrides: [
      permissionControllerProvider
          .overrideWith(() => FakePermissionController()),
      pipelineControllerProvider.overrideWith(() => _RecordingPipeline()),
      appDatabaseProvider.overrideWith((ref) async => db),
      mergedLibraryProvider.overrideWith(
        (ref) => Future<List<PhotoMeta>>.error(
          StateError('SqliteException: database disk image is malformed'),
        ),
      ),
    ]);
    addTearDown(container.dispose);

    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: AlbumPage()),
    ));
    await tester.pump();
    await tester.pump();

    expect(find.text('资料库打不开'), findsOneWidget);
    expect(find.byType(DbErrorScreen), findsOneWidget);
    expect(find.textContaining('读取库失败'), findsNothing);
    // DbErrorScreen 的 detail 是 debug-only 技术细节（SelectableText），
    // 不是主界面把裸异常当正文展示。
    expect(find.byType(SelectableText), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);
  });
}
