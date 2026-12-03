import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/classify/local_carrier_service.dart';

void main() {
  test('硬路由: scan→doc, screenshot→screen (src=hard_*)', () async {
    final f = File('${Directory.systemTemp.path}/local_carrier_test1.db');
    if (await f.exists()) await f.delete();
    final db = AppDatabase.openAt(f);
    final service = LocalCarrierService();

    // Insert test photos
    db.photoMeta.upsert(PhotoMeta(
      id: 'scan1',
      path: '/tmp/scan1.jpg',
      sha256: 'hash1',
      fileName: 'scan1.jpg',
      exifTime: DateTime(2026, 1, 1),
      timeSource: TimeSource.mtime,
      width: 100,
      height: 100,
      modality: MediaModality.photo,
      mediaSource: MediaSource.scan,
      textDominant: true,
    ));

    db.photoMeta.upsert(PhotoMeta(
      id: 'ss1',
      path: '/tmp/ss1.png',
      sha256: 'hash2',
      fileName: 'ss1.png',
      exifTime: DateTime(2026, 1, 1),
      timeSource: TimeSource.mtime,
      width: 100,
      height: 100,
      modality: MediaModality.photo,
      mediaSource: MediaSource.screenshot,
      textDominant: true,
    ));

    final n = service.classifyAll(db);
    expect(n, 2);

    final scanRow = db.photoMeta.findById('scan1')!;
    expect(scanRow.carrier, 'doc');
    expect(scanRow.carrierConf, 1.0);
    expect(scanRow.carrierSrc, 'hard_scan');

    final ssRow = db.photoMeta.findById('ss1')!;
    expect(ssRow.carrier, 'screen');
    expect(ssRow.carrierConf, 1.0);
    expect(ssRow.carrierSrc, 'hard_screenshot');

    await f.delete();
  });

  test('td 非硬路由→screen 缺省 (src=local_v1)', () async {
    final f = File('${Directory.systemTemp.path}/local_carrier_test2.db');
    if (await f.exists()) await f.delete();
    final db = AppDatabase.openAt(f);
    final service = LocalCarrierService();

    db.photoMeta.upsert(PhotoMeta(
      id: 'saved1',
      path: '/tmp/saved1.jpg',
      sha256: 'hash3',
      fileName: 'saved1.jpg',
      exifTime: DateTime(2026, 1, 1),
      timeSource: TimeSource.mtime,
      width: 100,
      height: 100,
      modality: MediaModality.photo,
      mediaSource: MediaSource.saved, // No hard route
      textDominant: true,
    ));

    final n = service.classifyAll(db);
    expect(n, 1);

    final row = db.photoMeta.findById('saved1')!;
    expect(row.carrier, 'screen');
    expect(row.carrierConf, 0.6);
    expect(row.carrierSrc, 'local_v1');

    await f.delete();
  });

  test('非 td→不写 (carrier 保持 null)', () async {
    final f = File('${Directory.systemTemp.path}/local_carrier_test3.db');
    if (await f.exists()) await f.delete();
    final db = AppDatabase.openAt(f);
    final service = LocalCarrierService();

    db.photoMeta.upsert(PhotoMeta(
      id: 'visual1',
      path: '/tmp/visual1.jpg',
      sha256: 'hash4',
      fileName: 'visual1.jpg',
      exifTime: DateTime(2026, 1, 1),
      timeSource: TimeSource.mtime,
      width: 100,
      height: 100,
      modality: MediaModality.photo,
      mediaSource: MediaSource.camera,
      textDominant: false, // Non-td
    ));

    final n = service.classifyAll(db);
    expect(n, 0);

    final row = db.photoMeta.findById('visual1')!;
    expect(row.carrier, isNull);

    await f.delete();
  });

  test('已判行不重判 (幂等)', () async {
    final f = File('${Directory.systemTemp.path}/local_carrier_test4.db');
    if (await f.exists()) await f.delete();
    final db = AppDatabase.openAt(f);
    final service = LocalCarrierService();

    db.photoMeta.upsert(PhotoMeta(
      id: 'already',
      path: '/tmp/already.jpg',
      sha256: 'hash5',
      fileName: 'already.jpg',
      exifTime: DateTime(2026, 1, 1),
      timeSource: TimeSource.mtime,
      width: 100,
      height: 100,
      modality: MediaModality.photo,
      mediaSource: MediaSource.scan,
      textDominant: true,
      carrier: 'existing', // Already classified
      carrierConf: 0.9,
      carrierSrc: 'previous',
    ));

    final n = service.classifyAll(db);
    expect(n, 0);

    final row = db.photoMeta.findById('already')!;
    expect(row.carrier, 'existing'); // Unchanged

    await f.delete();
  });
}