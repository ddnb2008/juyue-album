/// Generic ORT client (2026-10-28 local-mode B0): multi-model session management.
///
/// Direct file mode (2026-11-08 T9①: asset-staging branch removed — all three
/// production constructors pass modelPath): creates session directly on the
/// absolute file path provided via [modelPath]. Used by local-mode retrieval
/// (egg2 text model on device storage).
///
/// 输入/输出名运行时读（禁止写死，10-18 锚）。
/// 张量数据：Float32List/Int32List/Int64List 按 dtype；shape 编码进约定协议。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart' show MethodChannel;

class OrtClient {
  OrtClient({required this.modelKey, required this.modelPath});

  static const MethodChannel _ch =
      MethodChannel('flutter_paddle_ocr/ort_generic');

  final String modelKey;
  final String modelPath;
  int? _handle;

  /// Create session directly on the provided model file path.
  Future<void> _ensureSession() async {
    if (_handle != null) return;

    final modelFile = File(modelPath);
    if (!modelFile.existsSync()) {
      throw StateError('Model file not found: $modelPath');
    }

    _handle = await _ch.invokeMethod<int>('createSession', {
      'modelPath': modelFile.absolute.path,
    });
  }

  /// Run inference: feeds = {inputName: tensorData}; outputNames = which outputs to fetch.
  /// Returns {outputName: tensorData} where tensorData is Float32List/Int32List/Int64List.
  ///
  /// For multi-dimensional tensors, pass a map with 'data' (flat typed array) and 'shape' (List of int).
  /// Example: `{'A': {'data': Float32List.fromList([1,2,3,4,5,6]), 'shape': [2,3]}}`
  Future<Map<String, dynamic>> run(
    Map<String, dynamic> feeds, {
    required List<String> outputNames,
  }) async {
    await _ensureSession();

    // Convert typed arrays to lists for method channel, preserving shape info
    final serializableFeeds = <String, dynamic>{};
    for (final entry in feeds.entries) {
      final value = entry.value;
      if (value is Map && value.containsKey('data') && value.containsKey('shape')) {
        // Multi-dimensional tensor with explicit shape
        final data = value['data'];
        final shape = value['shape'] as List<int>;
        final dtype = value['dtype'] as String?;
        final tensorMap = <String, dynamic>{
          'data': data is Float32List ? data.toList()
                : data is Int32List ? data.toList()
                : data is Int64List ? data.toList()
                : data,
          'shape': shape,
        };
        if (dtype != null) tensorMap['dtype'] = dtype;
        serializableFeeds[entry.key] = tensorMap;
      } else if (value is Float32List ||
          value is Int32List ||
          value is Int64List) {
        serializableFeeds[entry.key] = value.toList();
      } else {
        serializableFeeds[entry.key] = value;
      }
    }

    final result = await _ch.invokeMethod<Map<Object?, Object?>>('run', {
      'handle': _handle,
      'feeds': serializableFeeds,
      'outputNames': outputNames,
    });

    // Convert lists back to typed arrays
    final output = <String, dynamic>{};
    for (final entry in result!.entries) {
      final name = entry.key as String;
      final value = entry.value;
      if (value is List) {
        // Assume float for now; shape encoded in calling convention
        output[name] = Float32List.fromList(
            [for (final e in value) (e as num).toDouble()]);
      } else {
        output[name] = value;
      }
    }
    return output;
  }
}
