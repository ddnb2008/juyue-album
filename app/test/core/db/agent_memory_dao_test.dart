import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';

void main() {
  late AppDatabase db;
  late Directory tmp;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('agent_memory_test');
    db = AppDatabase.openAt(File('${tmp.path}${Platform.pathSeparator}album.db'));
  });

  tearDown(() {
    db.close();
    tmp.deleteSync(recursive: true);
  });

  test('agent_memory 表存在 + DAO roundtrip（T1）', () {
    db.agentMemory.upsert('ignored:abc123', '重复截图');
    expect(db.agentMemory.get('ignored:abc123'), '重复截图');
    db.agentMemory.delete('ignored:abc123');
    expect(db.agentMemory.get('ignored:abc123'), isNull);
  });

}