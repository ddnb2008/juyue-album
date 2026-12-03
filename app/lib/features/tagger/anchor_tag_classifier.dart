/// 本地 8 锚分类器（2026-09-19 从 wemm_tag_classifier 迁移改名：视觉链
/// 换 tongyi 空间后锚资产同换）。
///
/// 角色定位（2026-09-24 契约§四更新）：**缺者兜底**——enrich FC
/// （emb_vis=1，tongyi_anchors_v2 同资产）为主来源，FC 失败/断网/
/// legacy 时由本类补打。图像向量 × 8 锚向量 argmax（纯本地 compute
/// isolate，552 张 <100ms）。
/// 锚资产 assets/anchors/anchors.bin（8×1152 float32 小端，tongyi 空间；
/// 构建脚本 fc_enrich/build_tongyi_anchors_asset.py，prompt 见
/// fc_enrich/tongyi_anchors_v2.meta.json，GT acc 0.841）。
///
/// raw_tags 无（NamingService L3 判据自然退化，命名兜底 L4/VLM 已有）。
library;

import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;

import '../../core/config/app_config.dart';

class AnchorTagClassifier {
  AnchorTagClassifier._(this._anchors);

  /// 8×dim L2 归一化锚向量（行 = 类索引，与 kMainTagNames 对齐）。
  final Float32List _anchors;

  /// 供 compute isolate 入口读取（同进程传递，零拷贝语义）。
  Float32List get anchors => _anchors;

  /// 测试注入（合成锚，跳过资产加载）。
  @visibleForTesting
  static AnchorTagClassifier debug(Float32List anchors) =>
      AnchorTagClassifier._(anchors);

  static AnchorTagClassifier? _instance;

  /// 加载资产（进程内缓存）。失败返回 null（调用方跳过 tag 阶段）。
  static Future<AnchorTagClassifier?> load() async {
    if (_instance != null) return _instance;
    try {
      final data = await rootBundle.load('assets/anchors/anchors.bin');
      final bytes =
          data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
      final v = Float32List.view(
          bytes.buffer, bytes.offsetInBytes, bytes.lengthInBytes ~/ 4);
      if (v.length != 8 * AppConfig.embeddingDim) {
        debugPrint('[album-atag] anchors.bin 维度不符: ${v.length}');
        return null;
      }
      _instance = AnchorTagClassifier._(Float32List.fromList(v));
      return _instance;
    } catch (e) {
      debugPrint('[album-atag] anchors.bin 加载失败: $e');
      return null;
    }
  }

  /// 单向量 → main_tag(0-7)。入参可非归一（内部归一）。
  int classify(Float32List vec) {
    final dim = AppConfig.embeddingDim;
    var norm = 0.0;
    for (var k = 0; k < dim; k++) {
      norm += vec[k] * vec[k];
    }
    norm = norm > 0 ? 1.0 / math.sqrt(norm) : 0.0;
    var best = -2.0;
    var bestIdx = 0;
    for (var c = 0; c < 8; c++) {
      var dot = 0.0;
      final off = c * dim;
      for (var k = 0; k < dim; k++) {
        dot += _anchors[off + k] * vec[k];
      }
      dot *= norm;
      if (dot > best) {
        best = dot;
        bestIdx = c;
      }
    }
    return bestIdx;
  }
}

/// compute 隔离区入口（入参需可发送：Float32List/Map 皆可）。
Map<String, int> classifyAnchorsIsolate(
    (Float32List anchors, Map<String, Float32List> vecs) args) {
  final (anchors, vecs) = args;
  final dim = AppConfig.embeddingDim;
  final out = <String, int>{};
  for (final e in vecs.entries) {
    final vec = e.value;
    var norm = 0.0;
    for (var k = 0; k < dim; k++) {
      norm += vec[k] * vec[k];
    }
    norm = norm > 0 ? 1.0 / math.sqrt(norm) : 0.0;
    var best = -2.0;
    var bestIdx = 0;
    for (var c = 0; c < 8; c++) {
      var dot = 0.0;
      final off = c * dim;
      for (var k = 0; k < dim; k++) {
        dot += anchors[off + k] * vec[k];
      }
      dot *= norm;
      if (dot > best) {
        best = dot;
        bestIdx = c;
      }
    }
    out[e.key] = bestIdx;
  }
  return out;
}
