/// 端侧 OCR 主力（2026-09-13）：flutter_paddle_ocr_v5 PP-OCRv6 small。
///
/// - ONNX Runtime + OpenCV 离线推理；模型外部供料（2026-11-08 退出 APK，
///   3-ABI 胖包 A/B 实测 210.0→183.9MB，减包 26.1MB）：运行时直读
///   `<appSupport>/paddle_models/` 三件
///   （det 9.4MB + rec 20.2MB + dict 0.1MB），缺件报错指路（上层回落
///   MlKit/在线 OCR）。tiny（6.3MB，识别 73.5%）弃用：-7.8pp 字符错误率
///   对招牌/票据不可接受。
/// - minSdk 24（paddle_ocr_native 要 26，2026-09-13 真机构建失败换掉）。
/// - 引擎进程级共享；recognize 吃图片 bytes（先读文件再传，接口统一）。
/// - detDbThresh 0.2 / detDbBoxThresh 0.4 / detDbUnclipRatio 1.4：
///   PP-OCRv6 tiny/small 官方推荐后处理参数（包文档标注）。
/// - density 口径与 P0 boxes_area_pct 同式：points 四角多边形鞋带面积
///   / 图面积（quadAreaOf 共用）。meanScore = confidence 均值（疑难池判据）。
library;

import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:flutter_paddle_ocr_v5/flutter_paddle_ocr_v5.dart' as pv5;
import 'package:path_provider/path_provider.dart' as pp;

import '../model_store/model_integrity.dart';
import '../model_store/model_manifest.dart';
import 'ocr_service.dart';

class PaddleOcrNativeService implements OcrService {
  /// 引擎池。2026-09-11 根因定位：上游插件 Kotlin 层 newSingleThreadExecutor
  /// 把所有 recognize 全局串行——池化反慢 3.6x 的真凶（非 ONNX/内存）。
  /// 本地 fork（dependency_overrides）改 FixedThreadPool(2) 后恢复并发：
  /// 2 实例 × 2 线程（4 核占满），批 4。实测矩阵（8 核测试机）：
  // 1x4串行=1.68s/张；2x2+thumb=0.72s/张；4x2=1.8s/张（内存带宽墙）。
  /// 池参数设备自适应：默认 2×2，构造可注入覆盖（设置页手动档 /
  /// 自动基准测试结果 SharedPreferences 持久化）。
  /// 构造可注入覆盖（设置页手动档 / 首扫自动基准测试结果）。
  final int poolSize;
  final int threadsPerEngine;

  PaddleOcrNativeService({this.poolSize = 2, this.threadsPerEngine = 2});
  final List<pv5.PaddleOcr> _pool = [];
  final List<pv5.PaddleOcr> _idle = [];
  bool _initTried = false;

  /// paddle 模型供料目录下的三个文件名（det/rec/dict）。
  static const _modelFileNames = [
    'PP-OCRv6_small_det.onnx',
    'PP-OCRv6_small_rec.onnx',
    'ppocr_keys_v6_small_utf8.txt',
  ];

  /// 缺件判定纯函数：返回 [dirPath] 下缺失的文件名列表（空 = 三件齐全）。
  static List<String> missingModelFiles(String dirPath) => [
        for (final n in _modelFileNames)
          if (!File('$dirPath/$n').existsSync()) n,
      ];

  /// 模型外部供料（2026-11-08 退出 APK）：只查 `<appSupport>/paddle_models/`
  /// 三件，存在即用，零拷贝。缺件 → StateError（消息列全部缺失文件名 +
  /// 期望目录 + 指路）；recognize() catch-all 会转 failed → 上层 MlKit 回落。
  ///
  /// 完整性闸（2026-11-10 安全镜 F1）：下载器只按**尺寸**判 ready
  /// （model_asset_store:L49），同尺寸损坏件会被 ORT 当权重直读、恒产
  /// 垃圾文本且永不重取。三件与 [paddleAssets] 对账（尺寸不符删件、sha
  /// 不符抛错），判据单点在 [ModelIntegrity.verifyAsset]——与本地档 egg2
  /// 两塔同一套。失败同样走 catch-all → failed → MlKit 回落，不炸管线。
  /// 记忆化：(路径,大小,mtime) 每进程只算一次，~31MB 约 0.6s。
  Future<(String, String, String)> _stageModels() async {
    final dir = await pp.getApplicationSupportDirectory();
    final mDir = Directory('${dir.path}/paddle_models');
    final missing = missingModelFiles(mDir.path);
    if (missing.isNotEmpty) {
      debugPrint('[paddle-ocr] 缺模型文件: ${missing.join('、')}（期望 $mDir）');
      throw StateError(
          '本地 OCR 模型缺失：${missing.join('、')}。'
          '请用 adb push 将三件模型放入 $mDir，或在设置中改用在线 OCR。');
    }
    final byName = {for (final a in paddleAssets) a.fileName: a};
    for (final n in _modelFileNames) {
      final asset = byName[n];
      if (asset == null) continue; // 清单无此名则无从校验
      await ModelIntegrity.verifyAsset(File('${mDir.path}/$n'), asset);
    }
    return (
      '${mDir.path}/${_modelFileNames[0]}',
      '${mDir.path}/${_modelFileNames[1]}',
      '${mDir.path}/${_modelFileNames[2]}',
    );
  }

  Future<List<pv5.PaddleOcr>> _ensureEngine() async {
    if (_pool.isNotEmpty) return _pool;
    if (_initTried) throw StateError('paddle engine init 已失败过，不重试');
    _initTried = true;
    final (det, rec, dict) = await _stageModels();
    for (var i = 0; i < poolSize; i++) {
      final eng = await pv5.PaddleOcr.create(
        source: pv5.ModelSource.filePaths(det: det, rec: rec, dict: dict),
        cpuThreadNum: threadsPerEngine,
        useSpaceChar: true,
        useDilation: false,
        detDbThresh: 0.2,
        detDbBoxThresh: 0.4,
        detDbUnclipRatio: 1.4,
      );
      _pool.add(eng);
      _idle.add(eng);
    }
    return _pool;
  }

  /// 租一个空闲引擎（无空闲则轮询等待——池大小即并发上限）。
  Future<pv5.PaddleOcr> _acquire() async {
    while (true) {
      if (_idle.isNotEmpty) return _idle.removeLast();
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  void _release(pv5.PaddleOcr eng) => _idle.add(eng);

  @override
  Future<OcrResult> recognize(File image,
      {required int width, required int height, int maxSideLen = 960}) async {
    try {
      await _ensureEngine();
      // P1 掉帧修复（2026-09-11）：bytes 读取下放 Isolate——
      // 主 isolate 上的 50KB-8MB 同步读在批 4 并发时卡渲染帧
      //（实测 Choreographer skip 30-36 帧）。
      //
      // 顺序要紧（leak-lens L1，2026-11-10）：先读字节、后租引擎。原来
      // `_acquire()` 在 Isolate.run **之前**且只被内层 try 保护，读文件抛错
      // （照片在这一刻被删/瞬时 IO 错）就跳到外层 catch 直接 return failed
      // ——引擎既不在 _idle 也不归还，池默认 2，两次即永久空池，
      // `_acquire` 的 while(true) 此后无限自旋，整个本地 OCR 班组挂死到
      // 杀进程。现在租约在内层 try 内、且不在慢 IO 期间占着。
      final Uint8List bytes =
          await Isolate.run(() => image.readAsBytesSync());
      final eng = await _acquire();
      try {
      final regions = await eng.recognize(
        bytes,
        maxSideLen: maxSideLen,
        runDetection: true,
        runClassification: false,
        runRecognition: true,
      );
      final text = regions.map((r) => r.text).join('\n');
      var area = 0.0;
      var scoreSum = 0.0;
      for (final r in regions) {
        area += quadAreaOf([
          for (final p in r.points) [p.dx, p.dy],
        ]);
        scoreSum += r.confidence;
      }
      final imgArea = (width * height).toDouble();
      final density = imgArea > 0 ? (area / imgArea).clamp(0.0, 1.0) : 0.0;
      final meanScore = regions.isEmpty ? 0.0 : scoreSum / regions.length;
        _release(eng);
        return OcrResult(
          text: text,
          density: density,
          nBlocks: regions.length,
          status: 'done',
          source: 'paddle_native',
          meanScore: meanScore,
        );
      } catch (_) {
        _release(eng);
        rethrow;
      }
    } catch (_) {
      // 引擎失败（模型加载/解码）→ failed；上层 fallback MlKit。
      return const OcrResult(
          text: '', density: 0, nBlocks: 0, status: 'failed');
    }
  }

  @override
  void close() {
    for (final eng in _pool) {
      eng.dispose();
    }
    _pool.clear();
    _idle.clear();
    _initTried = false;
  }
}