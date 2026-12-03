/// 本地档人脸结果→EnrichFace 纯转换（2026-10-31 Task 2）。
///
/// bbox 直传（原图空间，不经 mapFacesToOriginalSpace）；
/// cropB64 = base64Encode(alignedJpeg)。
library;

import 'dart:convert';

import '../../data/enrich/enrich_client.dart';
import '../../data/face/face_ort_client.dart';

/// PhotoFacesResult → List of EnrichFace 纯函数。
List<EnrichFace> photoFacesToEnrichFaces(PhotoFacesResult r) {
  return [
    for (final f in r.faces)
      EnrichFace(
        bboxMid: List<double>.from(f.bbox), // 原图空间直传
        score: f.score,
        vec: f.vec.toList(),
        cropB64: base64Encode(f.alignedJpeg),
        eyeRatio: f.eyeRatio,
      ),
  ];
}
