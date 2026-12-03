import 'dart:io';

import 'package:juyue_album/features/local_mode/active_mode.dart';
import 'package:juyue_album/features/local_mode/local_retrieval_factory.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    tempDir = await Directory.systemTemp.createTemp('local_retrieval_factory_test');
  });

  tearDown(() async {
    await tempDir.delete(recursive: true);
  });

  group('buildLocalRetrievalRunner', () {
    test('returns null when models are missing (degrade path)', () async {
      await ActiveModePrefs.setActiveMode(ActiveMode.local);
      final runner = await buildLocalRetrievalRunner(baseDir: tempDir);
      expect(runner, isNull,
          reason: 'Factory should return null when models are missing');
    });

    test('returns null when vision model missing but text model present',
        () async {
      await ActiveModePrefs.setActiveMode(ActiveMode.local);
      final modelsDir = Directory('${tempDir.path}/models/egg2');
      await modelsDir.create(recursive: true);
      await File('${modelsDir.path}/model_q4f16.onnx').writeAsString('fake');
      final runner = await buildLocalRetrievalRunner(baseDir: tempDir);
      expect(runner, isNull,
          reason: 'Factory should return null when vision model is missing');
    });

    test('returns null when text model missing but vision model present',
        () async {
      await ActiveModePrefs.setActiveMode(ActiveMode.local);
      final modelsDir = Directory('${tempDir.path}/models/egg2');
      await modelsDir.create(recursive: true);
      await File('${modelsDir.path}/egg_vision_encoder_q4f16.onnx')
          .writeAsString('fake');
      final runner = await buildLocalRetrievalRunner(baseDir: tempDir);
      expect(runner, isNull,
          reason: 'Factory should return null when text model is missing');
    });

    test('returns null when DB construction throws (exception caught, not propagated)',
        () async {
      await ActiveModePrefs.setActiveMode(ActiveMode.local);
      final modelsDir = Directory('${tempDir.path}/models/egg2');
      await modelsDir.create(recursive: true);
      await File('${modelsDir.path}/egg_vision_encoder_q4f16.onnx')
          .writeAsString('fake');
      await File('${modelsDir.path}/model_q4f16.onnx').writeAsString('fake');
      final dbFile = File('${tempDir.path}/album_local_egg2.db');
      await dbFile.writeAsString('not a valid database');
      final runner = await buildLocalRetrievalRunner(baseDir: tempDir);
      expect(runner, isNull,
          reason:
              'Factory should catch DB construction exception and return null');
    });
  });
}
