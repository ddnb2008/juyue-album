/// 本地档人脸客户端（2026-10-31）：fp16 模型对路径解析 + FaceOrtClient 薄封装。
///
/// 模型文件布局：`${applicationSupportDir}/models/egg2/face/{det_10g_fp16.onnx, r50_fp16.onnx}`。
/// 缺失→init 抛 StateError 带缺失文件名（调用方决定日志/跳过）。
///
/// Task 2 将在 enrich_controller 按 `ActiveModePrefs.current()` 分派 local→`LocalFaceClient()`。
library;

import 'dart:io';

import 'package:path_provider/path_provider.dart';

import 'face_ort_client.dart';

/// 本地档人脸客户端：解析 fp16 模型对路径，委托 FaceOrtClient 处理。
class LocalFaceClient {
  LocalFaceClient({Directory? baseDir}) : _baseDirOverride = baseDir;

  final Directory? _baseDirOverride;
  FaceOrtClient? _client;

  static const String _detName = 'det_10g_fp16.onnx';
  static const String _recName = 'r50_fp16.onnx';

  /// 解析模型路径，缺失抛 StateError（文案含缺失文件名）。
  Future<({String det, String rec})> _resolvePaths() async {
    final base = _baseDirOverride ?? await getApplicationSupportDirectory();
    final detFile = File('${base.path}/models/egg2/face/$_detName');
    final recFile = File('${base.path}/models/egg2/face/$_recName');
    final missing = <String>[];
    if (!detFile.existsSync()) missing.add(_detName);
    if (!recFile.existsSync()) missing.add(_recName);
    if (missing.isNotEmpty) {
      throw StateError('models missing: ${missing.join(', ')}');
    }
    return (det: detFile.path, rec: recFile.path);
  }

  /// 初始化：解析路径→构造 FaceOrtClient→调用 init。
  Future<void> init() async {
    if (_client != null) return;
    final paths = await _resolvePaths();
    _client = FaceOrtClient(
      detModelPath: paths.det,
      recModelPath: paths.rec,
    );
    await _client!.init();
  }

  /// 单张照片处理：委托内部 FaceOrtClient。
  Future<PhotoFacesResult> processPhoto(String imagePath) async {
    final c = _client;
    if (c == null) {
      throw StateError('LocalFaceClient not initialized (call init() first)');
    }
    return c.processPhoto(imagePath);
  }

  /// 暴露底层 FaceOrtClient（Task 2: FaceService 需要它做 ingestFaces）。
  /// 未初始化→null（调用方应先 init）。
  FaceOrtClient? get ortClient => _client;

  /// 释放资源。
  void dispose() {
    _client?.dispose();
    _client = null;
  }
}
