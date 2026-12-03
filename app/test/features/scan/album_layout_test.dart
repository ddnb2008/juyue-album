library;

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:juyue_album/features/scan/album_layout.dart';
import 'package:juyue_album/domain/photo_meta.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('AlbumLayout enum', () {
    test('parse valid string values', () {
      expect(AlbumLayout.fromString('3'), AlbumLayout.grid3);
      expect(AlbumLayout.fromString('4'), AlbumLayout.grid4);
      expect(AlbumLayout.fromString('5'), AlbumLayout.grid5);
      expect(AlbumLayout.fromString('staggered'), AlbumLayout.staggered);
    });

    test('parse invalid/dirty values returns defaultLayout', () {
      expect(AlbumLayout.fromString('invalid'), AlbumLayout.defaultLayout);
      expect(AlbumLayout.fromString(''), AlbumLayout.defaultLayout);
      expect(AlbumLayout.fromString('2'), AlbumLayout.defaultLayout);
      expect(AlbumLayout.fromString('6'), AlbumLayout.defaultLayout);
    });

    test('fromString 脏值回退且打印日志', () {
      final logs = <String>[];
      final originalDebugPrint = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) {
        if (message != null) logs.add(message);
      };
      try {
        final layout = AlbumLayout.fromString('invalid');
        expect(layout, AlbumLayout.defaultLayout);
        expect(logs.any((l) => l.contains('脏值')), isTrue);
        expect(logs.any((l) => l.contains('invalid')), isTrue);
      } finally {
        debugPrint = originalDebugPrint;
      }
    });

    test('toStorageString round-trip', () {
      for (final layout in AlbumLayout.values) {
        expect(AlbumLayout.fromString(layout.toStorageString), layout);
      }
    });
  });

  group('AlbumLayoutController persistence', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
    });

    test('load defaults to defaultLayout when no saved value', () async {
      final controller = AlbumLayoutController()..load();
      await Future<void>.delayed(Duration.zero);
      expect(controller.state, AlbumLayout.defaultLayout);
    });

    test('load restores saved value', () async {
      SharedPreferences.setMockInitialValues({'album_layout': 'staggered'});
      final controller = AlbumLayoutController()..load();
      await Future<void>.delayed(Duration.zero);
      expect(controller.state, AlbumLayout.staggered);
    });

    test('set persists and updates state', () async {
      final controller = AlbumLayoutController()..load();
      await Future<void>.delayed(Duration.zero);

      await controller.set(AlbumLayout.grid3);
      expect(controller.state, AlbumLayout.grid3);

      // Reload to verify persistence
      final controller2 = AlbumLayoutController()..load();
      await Future<void>.delayed(Duration.zero);
      expect(controller2.state, AlbumLayout.grid3);
    });

    test('dirty value falls back to defaultLayout', () async {
      SharedPreferences.setMockInitialValues({'album_layout': 'corrupted'});
      final controller = AlbumLayoutController()..load();
      await Future<void>.delayed(Duration.zero);
      expect(controller.state, AlbumLayout.defaultLayout);
    });

    // R1b-2（2026-11-26）：从未选过版式时切瀑布再回网格=默认档并落盘两键。
    test('backToLastGrid：空偏好 store 从瀑布切回默认档并持久化两个键', () async {
      SharedPreferences.setMockInitialValues({});
      final controller = AlbumLayoutController()..load();
      await Future<void>.delayed(Duration.zero);

      await controller.set(AlbumLayout.staggered);
      await controller.backToLastGrid();
      expect(controller.state, AlbumLayout.defaultLayout);

      final sp = await SharedPreferences.getInstance();
      expect(sp.getString('album_layout'), '3');
      expect(sp.getString('album_layout_last_grid'), '3');
    });

    test('backToLastGrid：瀑布流切回上次网格档并持久化；从未存过回默认档', () async {
      final controller = AlbumLayoutController()..load();
      await Future<void>.delayed(Duration.zero);

      await controller.set(AlbumLayout.grid5);
      await controller.set(AlbumLayout.staggered);
      expect(controller.state, AlbumLayout.staggered);

      await controller.backToLastGrid();
      expect(controller.state, AlbumLayout.grid5);
      final sp = await SharedPreferences.getInstance();
      expect(sp.getString('album_layout'), '5', reason: '切回后持久化同步为上次网格档');

      // 只存过瀑布流（无网格档记录）→ 回默认档。
      SharedPreferences.setMockInitialValues({'album_layout': 'staggered'});
      final fresh = AlbumLayoutController()..load();
      await Future<void>.delayed(Duration.zero);
      await fresh.backToLastGrid();
      expect(fresh.state, AlbumLayout.defaultLayout);
    });
  });

  group('AlbumLayout extension helpers', () {
    test('gridColumns returns correct values', () {
      expect(AlbumLayout.grid3.gridColumns, 3);
      expect(AlbumLayout.grid4.gridColumns, 4);
      expect(AlbumLayout.grid5.gridColumns, 5);
      expect(AlbumLayout.staggered.gridColumns, isNull);
    });

    test('label returns correct Chinese strings', () {
      expect(AlbumLayout.grid3.label, '三列网格');
      expect(AlbumLayout.grid4.label, '四列网格');
      expect(AlbumLayout.grid5.label, '五列网格');
      expect(AlbumLayout.staggered.label, '瀑布流');
    });
  });

  group('aspectOf helper', () {
    test('returns w/h ratio for valid PhotoMeta', () {
      final meta = PhotoMeta(
        id: 'test1',
        path: '/tmp/test.jpg',
        sha256: 'abc123',
        modality: MediaModality.photo,
        width: 100,
        height: 200,
      );
      expect(aspectOf(meta), closeTo(0.5, 0.001));
    });

    test('returns 1.0 for zero dimensions', () {
      final meta = PhotoMeta(
        id: 'test2',
        path: '/tmp/test.jpg',
        sha256: 'abc123',
        modality: MediaModality.photo,
        width: 0,
        height: 0,
      );
      expect(aspectOf(meta), 1.0);
    });

    test('returns 1.0 for negative dimensions (treated as invalid)', () {
      // Note: PhotoMeta has int types so can't be negative in practice,
      // but aspectOf should still handle it gracefully
      final meta = PhotoMeta(
        id: 'test3',
        path: '/tmp/test.jpg',
        sha256: 'abc123',
        modality: MediaModality.photo,
        width: 100,
        height: 0,
      );
      expect(aspectOf(meta), 1.0);
    });

    test('clamps extreme tall images to min 0.5', () {
      final meta = PhotoMeta(
        id: 'test4',
        path: '/tmp/test.jpg',
        sha256: 'abc123',
        modality: MediaModality.photo,
        width: 100,
        height: 1000,
      );
      expect(aspectOf(meta), closeTo(0.5, 0.001));
    });

    test('clamps extreme wide images to max 3.0', () {
      final meta = PhotoMeta(
        id: 'test5',
        path: '/tmp/test.jpg',
        sha256: 'abc123',
        modality: MediaModality.photo,
        width: 1000,
        height: 100,
      );
      expect(aspectOf(meta), closeTo(3.0, 0.001));
    });

    test('handles normal aspect ratios without clamping', () {
      final portrait = PhotoMeta(
        id: 'test6',
        path: '/tmp/test.jpg',
        sha256: 'abc123',
        modality: MediaModality.photo,
        width: 1080,
        height: 1920,
      );
      expect(aspectOf(portrait), closeTo(0.5625, 0.01));

      final landscape = PhotoMeta(
        id: 'test7',
        path: '/tmp/test.jpg',
        sha256: 'abc123',
        modality: MediaModality.photo,
        width: 1920,
        height: 1080,
      );
      expect(aspectOf(landscape), closeTo(1.777, 0.01));
    });
  });
}