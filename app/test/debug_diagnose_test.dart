import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/debug_diagnose.dart';

void main() {
  group('buildDiagnoseReport', () {
    test('formats all swimlane counts correctly', () {
      final counts = <String, int>{
        'photoMetaLive': 100,
        'photoMetaSoftDeleted': 5,
        'photoMetaTombstone': 3,
        'visualVec': 95,
        'ocrMeta': 80,
        'face': 50,
        'person': 10,
        'cluster': 20,
        'photoClusterOrphan': 2,
        'clusterEmpty': 1,
        'event': 15,
        'eventIndex': 12,
      };
      final dbSizeBytes = 1048576; // 1MB

      final report = buildDiagnoseReport(counts, dbSizeBytes);

      expect(report, contains('[album-diagnose]'));
      expect(report, contains('photo_meta: live=100 soft_deleted=5 tombstone=3'));
      expect(report, contains('visual_vec: 95'));
      expect(report, contains('ocr_meta: 80'));
      expect(report, contains('face: 50'));
      expect(report, contains('person: 10'));
      expect(report, contains('cluster: total=20 orphan_members=2 empty=1'));
      expect(report, contains('event: 15'));
      expect(report, contains('event_index: 12'));
      expect(report, contains('db_size_bytes: 1048576'));
    });

    test('handles zero counts', () {
      final counts = <String, int>{
        'photoMetaLive': 0,
        'photoMetaSoftDeleted': 0,
        'photoMetaTombstone': 0,
        'visualVec': 0,
        'ocrMeta': 0,
        'face': 0,
        'person': 0,
        'cluster': 0,
        'photoClusterOrphan': 0,
        'clusterEmpty': 0,
        'event': 0,
        'eventIndex': 0,
      };
      final dbSizeBytes = 0;

      final report = buildDiagnoseReport(counts, dbSizeBytes);

      expect(report, contains('photo_meta: live=0 soft_deleted=0 tombstone=0'));
      expect(report, contains('visual_vec: 0'));
      expect(report, contains('cluster: total=0 orphan_members=0 empty=0'));
      expect(report, contains('db_size_bytes: 0'));
    });

    test('includes orphan and empty cluster fields', () {
      final counts = <String, int>{
        'photoMetaLive': 50,
        'photoMetaSoftDeleted': 2,
        'photoMetaTombstone': 1,
        'visualVec': 48,
        'ocrMeta': 40,
        'face': 20,
        'person': 5,
        'cluster': 10,
        'photoClusterOrphan': 3,
        'clusterEmpty': 2,
        'event': 8,
        'eventIndex': 6,
      };
      final dbSizeBytes = 524288;

      final report = buildDiagnoseReport(counts, dbSizeBytes);

      // Verify orphan and empty cluster fields are present
      expect(report, contains('orphan_members=3'));
      expect(report, contains('empty=2'));
    });

    test('output is multi-line for logcat grep', () {
      final counts = <String, int>{
        'photoMetaLive': 1,
        'photoMetaSoftDeleted': 0,
        'photoMetaTombstone': 0,
        'visualVec': 1,
        'ocrMeta': 0,
        'face': 0,
        'person': 0,
        'cluster': 1,
        'photoClusterOrphan': 0,
        'clusterEmpty': 0,
        'event': 0,
        'eventIndex': 0,
      };
      final dbSizeBytes = 100;

      final report = buildDiagnoseReport(counts, dbSizeBytes);

      // Should be multi-line for easy grep
      final lines = report.split('\n');
      expect(lines.length, greaterThan(5));
      expect(lines.first, contains('[album-diagnose]'));
    });
  });
}
