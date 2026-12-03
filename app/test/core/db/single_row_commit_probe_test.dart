import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/domain/photo_meta.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('PROBE: 300 single-row upserts with WAL+NORMAL avg < 2ms', () async {
    final tmp = Directory.systemTemp.createTempSync('probe_single_commit');
    final db = AppDatabase.openAt(File('${tmp.path}/album.db'));
    addTearDown(() {
      db.close();
      tmp.deleteSync(recursive: true);
    });

    final micros = <int>[];
    for (var i = 0; i < 300; i++) {
      final meta = PhotoMeta(
        id: 'p$i',
        path: '/tmp/p$i.jpg',
        sha256: 'sha-$i',
        thumbPath: '/tmp/thumb_$i.jpg',
        phash: 1234,
        dhash: 5678,
        modality: MediaModality.photo,
        exifTime: DateTime(2026, 7, 15),
        timeSource: TimeSource.exif,
      );
      final t = DateTime.now().microsecondsSinceEpoch;
      db.db.execute('BEGIN');
      try {
        db.photoMeta.upsert(meta);
        db.db.execute('COMMIT');
      } catch (_) {
        db.db.execute('ROLLBACK');
        rethrow;
      }
      micros.add(DateTime.now().microsecondsSinceEpoch - t);
    }

    final avg = micros.reduce((a, b) => a + b) / micros.length;
    debugPrint('[probe] 300 single-row commits: avg=${avg.toStringAsFixed(0)}µs '
        'min=${micros.reduce((a, b) => a < b ? a : b)}µs '
        'max=${micros.reduce((a, b) => a > b ? a : b)}µs');
    expect(avg, lessThan(2000),
        reason: 'WAL+NORMAL single-row commit must be < 2ms avg');
  });
}
