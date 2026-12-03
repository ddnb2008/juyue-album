/// 端侧人脸 ORT 客户端（2026-10-18）：模型 asset 释放 + fork 第二通道。
///
/// 只做 IO/通道封装；算法在 scrfd_decode.dart / face_align.dart（纯函数）。
/// embed 返回 L2 归一化向量（聚类与质心一律在归一化空间）。
library;

import 'dart:io';
import 'dart:math' show sqrt;
import 'dart:typed_data';

import 'package:flutter/services.dart' show MethodChannel;

import 'face_align.dart';
import 'scrfd_decode.dart';

/// 计算采样因子（Kotlin FaceOrtEngine.sampleSizeFor 的 Dart 镜像）。
///
/// 对应 forks/flutter_paddle_ocr_v5/android/src/main/kotlin/com/huyphan/flutter_paddle_ocr/FaceOrtEngine.kt:79-83。
/// 策略：while (max(w, h) / (s * 2) >= 1600) s *= 2，即 s=2^k 使得 max(w,h)/s < 3200 且 max(w,h)/(s*2) < 1600。
int sampleFactorFor(int w, int h) {
  var s = 1;
  final maxDim = w > h ? w : h;
  while (maxDim ~/ (s * 2) >= 1600) {
    s *= 2;
  }
  return s;
}

/// eyefix before 过滤参数解析：debug_query 传入 epoch 毫秒字符串；
/// 空/非数字/负数 → null（不过滤，保持原行为）。
int? parseEyefixBefore(Object? raw) {
  if (raw is! String) return null;
  final v = int.tryParse(raw.trim());
  return (v != null && v > 0) ? v : null;
}

/// 输入=采样位图空间框（decodeScrfd 输出），输出=原图空间框。
/// kps 恒为采样空间（warp/对齐消费），原样透传不改。
/// factorX = origWidth / sampledWidth；factorY = origHeight / sampledHeight。
List<FaceBox> mapBoxesToOriginalSpace(
  List<FaceBox> boxes, {
  required int sampledWidth,
  required int sampledHeight,
  required int origWidth,
  required int origHeight,
}) {
  if (sampledWidth <= 0 || sampledHeight <= 0) {
    throw ArgumentError('sampled dims must be > 0');
  }
  final fx = origWidth / sampledWidth;
  final fy = origHeight / sampledHeight;
  return [
    for (final b in boxes)
      FaceBox(
        x1: b.x1 * fx,
        y1: b.y1 * fy,
        x2: b.x2 * fx,
        y2: b.y2 * fy,
        score: b.score,
        kps: b.kps,
      ),
  ];
}

/// detect 返回：原图空间框 + 采样位图尺寸（对齐守卫消费）。
class DetectResult {
  DetectResult(this.boxes, this.sampledWidth, this.sampledHeight, this.origWidth, this.origHeight);
  final List<FaceBox> boxes;
  final int sampledWidth;
  final int sampledHeight;
  final int origWidth;
  final int origHeight;
}

/// 单张脸的完整结果（2026-10-20 processPhoto 契约）。
class PhotoFace {
  const PhotoFace({
    required this.bbox,
    required this.score,
    required this.vec,
    required this.alignedJpeg,
    required this.eyeRatio,
  });
  final List<double> bbox; // x1,y1,x2,y2 原图空间
  final double score;
  final Float32List vec; // L2 归一化 512 维
  final Uint8List alignedJpeg; // 112×112 对齐裁片 JPEG 字节
  final double eyeRatio; // 双眼欧氏距/框宽，展示层过滤用
}

/// 单张照片的全部脸（processPhoto 返回）。
class PhotoFacesResult {
  const PhotoFacesResult(this.faces);
  final List<PhotoFace> faces;
}

class FaceOrtClient {
  FaceOrtClient({
    String? detModelPath,
    String? recModelPath,
  })  : _explicitDetPath = detModelPath,
        _explicitRecPath = recModelPath;

  static const MethodChannel _ch = MethodChannel('flutter_paddle_ocr/ort');
  final String? _explicitDetPath;
  final String? _explicitRecPath;
  bool _initialized = false;

  Future<String> _stageModels() async {
    // Bundled face models removed in v2: use LocalFaceClient with device
    // models. This path should never be reached.
    throw StateError(
      'Bundled face models (det_500m.onnx, w600k_mbf.onnx) removed. '
      'Use LocalFaceClient with device models.',
    );
  }

  Future<void> init() async {
    if (_initialized) return;
    final String detPath;
    final String recPath;
    if (_explicitDetPath != null && _explicitRecPath != null) {
      // Explicit paths: skip _stageModels (no rootBundle interaction).
      detPath = _explicitDetPath;
      recPath = _explicitRecPath;
    } else {
      final parts = (await _stageModels()).split('\t');
      detPath = parts[0];
      recPath = parts[1];
    }
    await _ch.invokeMethod('init', {
      'detModelPath': detPath,
      'recModelPath': recPath,
    });
    _initialized = true;
  }

  /// 检测：返回**原图坐标系**下的框（bbox）+ 采样位图坐标系的 kps。
  /// 文件不存在/解码失败抛异常——调用方（FaceService）按张捕获。
  Future<DetectResult> detect(String imagePath) async {
    final map = (await _ch.invokeMethod<Map<Object?, Object?>>('detect', {
      'imagePath': imagePath,
    }))!;
    final scale = (map['scale'] as num).toDouble();
    final width = (map['width'] as num).toInt();
    final height = (map['height'] as num).toInt();
    final origWidth = (map['origWidth'] as num).toInt();
    final origHeight = (map['origHeight'] as num).toInt();
    final outs = <Float32List>[
      for (final o in (map['outs']! as List))
        o is Float32List
            ? o
            : Float32List.fromList(
                [for (final e in (o as List)) (e as num).toDouble()]),
    ];
    final sampled = decodeScrfd(outs, inputSize: 640, detScale: scale);
    final boxes = mapBoxesToOriginalSpace(
      sampled,
      sampledWidth: width,
      sampledHeight: height,
      origWidth: origWidth,
      origHeight: origHeight,
    );
    return DetectResult(boxes, width, height, origWidth, origHeight);
  }

  /// 嵌入：matrix = alignMatrixForKps 输出（6 doubles）。
  Future<Float32List> embed(String imagePath, List<double> matrix,
      {String? saveAlignedPath}) async {
    final v = await _ch.invokeMethod<Float32List>('embed', {
      'imagePath': imagePath,
      'matrix': matrix,
      'saveAlignedPath': saveAlignedPath,
    });
    final vec = v ?? Float32List(0);
    var norm = 0.0;
    for (final x in vec) {
      norm += x * x;
    }
    norm = sqrt(norm);
    if (norm <= 0) return vec;
    return Float32List.fromList([for (final x in vec) x / norm]);
  }

  /// 单张照片处理：检测→对齐→嵌入→返回全部脸（2026-10-20 契约单调用化）。
  ///
  /// 本地实现：detect→逐脸 oob 守卫→alignMatrixForKps→embed→读回 aligned JPEG。
  /// 临时文件写系统 temp 目录，读完即删（不落 facesDir，由 FaceService 统一负责）。
  Future<PhotoFacesResult> processPhoto(String imagePath) async {
    final result = await detect(imagePath);
    final faces = <PhotoFace>[];
    // 缩放因子：原图空间→采样空间（eye_ratio 需单空间，见下方注释）。
    // fx = origWidth / sampledWidth（同 mapBoxesToOriginalSpace 系数）
    final fx = result.sampledWidth > 0
        ? result.origWidth / result.sampledWidth
        : 1.0;
    for (var i = 0; i < result.boxes.length; i++) {
      final b = result.boxes[i];
      // oob 守卫：kps 在采样空间，采样尺寸从 detect 回传。
      final frac = oobFractionForKps(
        b.kps,
        sampledWidth: result.sampledWidth,
        sampledHeight: result.sampledHeight,
      );
      if (frac > 0.95) continue; // 垃圾脸跳过
      final matrix = alignMatrixForKps(b.kps);
      // 临时文件：系统 temp 目录唯一名，读完即删。
      final tempPath = '${Directory.systemTemp.path}/face_aligned_${imagePath.hashCode}_$i.jpg';
      try {
        final vec = await embed(imagePath, matrix, saveAlignedPath: tempPath);
        if (vec.length != 512) {
          throw FormatException('embedding dim ${vec.length} != 512');
        }
        final alignedFile = File(tempPath);
        final alignedJpeg = await alignedFile.readAsBytes();
        // eye_ratio：双眼欧氏距/框宽（展示层过滤用，非门）。
        // 分子（眼距）在采样空间，分母也用采样空间框宽以保持一致。
        // b.x2-b.x1 是原图空间，除以 fx 缩回采样空间。
        final eyeDx = b.kps[0] - b.kps[2];
        final eyeDy = b.kps[1] - b.kps[3];
        final eyeDist = sqrt(eyeDx * eyeDx + eyeDy * eyeDy);
        final boxWidth = (b.x2 - b.x1) / fx;
        final eyeRatio = boxWidth > 0 ? eyeDist / boxWidth : 0.0;
        faces.add(PhotoFace(
          bbox: [b.x1, b.y1, b.x2, b.y2],
          score: b.score,
          vec: vec,
          alignedJpeg: alignedJpeg,
          eyeRatio: eyeRatio,
        ));
      } finally {
        // 读完即删临时文件。
        try {
          final f = File(tempPath);
          if (f.existsSync()) f.deleteSync();
        } catch (_) {}
      }
    }
    return PhotoFacesResult(faces);
  }

  void dispose() {
    if (!_initialized) return;
    _initialized = false;
    _ch.invokeMethod('dispose');
  }
}
