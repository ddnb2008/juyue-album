/// Build the multi-line diagnostic report from pre-fetched counts.
///
/// Pure function (no DB dependency) so tests can lock format/fields.
/// [counts] keys: photoMetaLive/photoMetaSoftDeleted/photoMetaTombstone,
/// visualVec, ocrMeta, face, person, cluster, photoClusterOrphan,
/// clusterEmpty, event, eventIndex.
String buildDiagnoseReport(Map<String, int> counts, int dbSizeBytes) {
  final buf = StringBuffer()
    ..writeln('[album-diagnose] photo_meta: live=${counts['photoMetaLive']} '
        'soft_deleted=${counts['photoMetaSoftDeleted']} '
        'tombstone=${counts['photoMetaTombstone']}')
    ..writeln('[album-diagnose] visual_vec: ${counts['visualVec']}')
    ..writeln('[album-diagnose] ocr_meta: ${counts['ocrMeta']}')
    ..writeln('[album-diagnose] face: ${counts['face']}')
    ..writeln('[album-diagnose] person: ${counts['person']}')
    ..writeln('[album-diagnose] cluster: total=${counts['cluster']} '
        'orphan_members=${counts['photoClusterOrphan']} '
        'empty=${counts['clusterEmpty']}')
    ..writeln('[album-diagnose] event: ${counts['event']}')
    ..writeln('[album-diagnose] event_index: ${counts['eventIndex']}')
    ..writeln('[album-diagnose] db_size_bytes: $dbSizeBytes');
  return buf.toString();
}
