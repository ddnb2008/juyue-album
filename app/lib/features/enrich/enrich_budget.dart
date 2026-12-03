/// T4 峰值内存准入（计划 R12c / crash-memory-audit §8.1-8.2）。
///
/// A 曲线 `.internal-notes/sdd/2026-11-08-first-open-fix-a/meminfo-A.csv`：
/// enrich 阶段 Native Heap 204,215→595,601 KB（09:26:38→09:30:42）、
/// 48 worker 期 75 次 NativeAlloc GC、5 次 ExifInterface 整文件读；
/// 全轮峰 641,827 KB（ocr）/ TOTAL PSS 1,120,836 KB（vectorize）。
/// 本文件只封「同时在途字节/原生压缩份数」，不动 48/ramp 四值（D1）。
library;

import 'dart:async';
import 'dart:collection';

import '../../core/config/app_config.dart';

/// 纯函数：给定预算与单张成本，最多可同时放行的请求数。
/// `max(costBytes,1)` 护零成本；workerCap 由并发常量/permit 提供。
int maxAdmissions({
  required int budgetBytes,
  required int costBytes,
  required int workerCap,
}) {
  if (budgetBytes <= 0 || workerCap <= 0) return 0;
  final n = budgetBytes ~/ (costBytes > 1 ? costBytes : 1);
  return n < workerCap ? n : workerCap;
}

/// 幂次 inSampleSize：解码长边落在 [longEdge, 2*longEdge)，避免插件
/// `inSampleSize=1` 把 48MP 原图全分辨率解成 ARGB_8888（§8.2）。
int compressInSampleSize(int longSide, int longEdge) {
  if (longSide <= longEdge || longEdge <= 0) return 1;
  var sample = 1;
  while (longSide ~/ (sample * 2) >= longEdge) {
    sample *= 2;
  }
  return sample;
}

/// 压缩参数（§8.2）：`autoCorrectionAngle:false` 后插件不再自行读 EXIF
/// 旋转，改由 MediaStore 度数/128KB 文件头 EXIF 显式 rotate；90/270 时对调
/// minWidth/minHeight 复刻插件原先的交换，输出尺寸/方向与旧口径一致。
/// outWidth/outHeight 恒为 1280 口径（旋转后仍等于旧代码返回值），
/// minWidth/minHeight 是插件入参（90/270 已对调）。非法度数归一为 0。
({
  int outWidth,
  int outHeight,
  int minWidth,
  int minHeight,
  int inSampleSize,
  int rotate,
}) compressParams({
  required int width,
  required int height,
  required int orientation,
  required int longEdge,
}) {
  final long = width > height ? width : height;
  final scale = long > 0 ? longEdge / long : 1.0;
  final outWidth = (width * scale).round();
  final outHeight = (height * scale).round();
  final rot = const {0, 90, 180, 270}.contains(orientation) ? orientation : 0;
  final flip = rot == 90 || rot == 270;
  return (
    outWidth: outWidth > 0 ? outWidth : 1,
    outHeight: outHeight > 0 ? outHeight : 1,
    minWidth: flip ? (outHeight > 0 ? outHeight : 1) : (outWidth > 0 ? outWidth : 1),
    minHeight: flip ? (outWidth > 0 ? outWidth : 1) : (outHeight > 0 ? outHeight : 1),
    inSampleSize: compressInSampleSize(long, longEdge),
    rotate: rot,
  );
}

/// 单图成本（上传字节 + 每请求响应预留）；超硬护栏由调用方走 thumb 兜底。
int enrichCostBytes(int uploadBytes) =>
    uploadBytes + AppConfig.enrichResponseReserveBytes;

/// 有界 FIFO 准入闸：inFlight 字节 + 活动份数双约束，早退一律 try/finally 释放。
/// 超限请求（`bytes > budget - 响应预留`）直接拒绝而非入队死等；大件道由
/// 调用方串行化（同一时刻仅一个大件）。
class ByteBudgetGate {
  ByteBudgetGate({
    required this.budgetBytes,
    required this.maxConcurrent,
  });

  final int budgetBytes;
  final int maxConcurrent;

  int _inFlight = 0;
  int _active = 0;
  final Queue<_Waiter> _queue = Queue<_Waiter>();

  int get inFlight => _inFlight;
  int get active => _active;
  int get waiting => _queue.length;

  /// 可立即放行的份数（纯函数包装，供测试/日志核账）。
  int admissibleFor(int bytes) => maxAdmissions(
        budgetBytes: budgetBytes - _inFlight,
        costBytes: bytes,
        workerCap: maxConcurrent - _active,
      );

  /// 返回是否获准；false=该请求超出单请求可容纳额度，调用方走 thumb/隔离道。
  /// try/finally 释放保证 continue/break/catch 全部早退不漏账。
  Future<bool> acquire(int bytes) {
    if (bytes <= 0) throw ArgumentError.value(bytes, 'bytes', '必须为正');
    // 预留一份响应额度，避免把预算吃满后响应对象无处安放（§8.1）。
    if (bytes > budgetBytes - AppConfig.enrichResponseReserveBytes) {
      return Future.value(false);
    }
    if (_canAdmit(bytes)) {
      _admit(bytes);
      return Future.value(true);
    }
    final waiter = _Waiter(bytes);
    _queue.add(waiter);
    return waiter.completer.future;
  }

  /// 释放并 FIFO 唤醒队首可容纳者；重复释放由调用方 try/finally 保证不发生。
  void release(int bytes) {
    _inFlight -= bytes;
    _active--;
    if (_inFlight < 0) _inFlight = 0;
    if (_active < 0) _active = 0;
    while (_queue.isNotEmpty && _canAdmit(_queue.first.bytes)) {
      final w = _queue.removeFirst();
      _admit(w.bytes);
      if (!w.completer.isCompleted) w.completer.complete(true);
    }
  }

  bool _canAdmit(int bytes) =>
      _active < maxConcurrent && _inFlight + bytes <= budgetBytes;

  void _admit(int bytes) {
    _inFlight += bytes;
    _active++;
  }
}

class _Waiter {
  _Waiter(this.bytes);
  final int bytes;
  final Completer<bool> completer = Completer<bool>();
}

/// 原生压缩闸（§8.2）：permit 数 + 源文件字节总量双上限。
/// 插件 8 线程池与 `autoCorrectionAngle=true` 的整文件 EXIF readBytes 是
/// A 曲线 enrich 期 5 次 ExifInterface / 75 次 NativeAlloc GC 的实测面。
class NativeCompressGate {
  NativeCompressGate({
    int permits = AppConfig.enrichNativeCompressPermits,
    int sourceBudgetBytes = AppConfig.enrichNativeSourceBudgetBytes,
  })  : _permits = permits < 1 ? 1 : permits,
        _sourceBudgetBytes = sourceBudgetBytes < 1 ? 1 : sourceBudgetBytes;

  final int _permits;
  final int _sourceBudgetBytes;
  int _active = 0;
  int _sourceInFlight = 0;
  final Queue<_SourceWaiter> _queue = Queue<_SourceWaiter>();

  int get active => _active;
  int get sourceInFlight => _sourceInFlight;
  int get waiting => _queue.length;

  Future<void> acquire(int sourceBytes) {
    final cost = sourceBytes > _sourceBudgetBytes
        ? _sourceBudgetBytes
        : (sourceBytes > 0 ? sourceBytes : 1);
    if (_canAdmit(cost)) {
      _admit(cost);
      return Future.value();
    }
    final w = _SourceWaiter(cost);
    _queue.add(w);
    return w.completer.future;
  }

  void release(int sourceBytes) {
    final cost = sourceBytes > _sourceBudgetBytes
        ? _sourceBudgetBytes
        : (sourceBytes > 0 ? sourceBytes : 1);
    _active--;
    _sourceInFlight -= cost;
    if (_active < 0) _active = 0;
    if (_sourceInFlight < 0) _sourceInFlight = 0;
    while (_queue.isNotEmpty && _canAdmit(_queue.first.cost)) {
      final w = _queue.removeFirst();
      _admit(w.cost);
      if (!w.completer.isCompleted) w.completer.complete();
    }
  }

  bool _canAdmit(int cost) =>
      _active < _permits && _sourceInFlight + cost <= _sourceBudgetBytes;

  void _admit(int cost) {
    _active++;
    _sourceInFlight += cost;
  }
}

class _SourceWaiter {
  _SourceWaiter(this.cost);
  final int cost;
  final Completer<void> completer = Completer<void>();
}

/// 每 300 张的增量重建改「只置 pending、enrich 返回后排水」：A 曲线
/// 6 条 `A2 incremental rebuild done` 与 48 worker 抢全量向量；B 曲线
/// 的「7 条标记合并成一把排完」又把 1208 张载体判定/全量向量图一次性
/// 堆到 vectorize 之前（11:52:01 排水→11:52:10 全跑峰 1,354,682 KB）。
/// 有界排水 = 每次 drain 至多排 `maxMarksPerDrain` 条标记，且每条标记
/// 之间让出事件循环，使上一批重建的临时对象先释放；仍保持「等待完成才
/// 返回」的延迟语义（无 fire-and-forget）。排水期间新增标记留给下一次
/// drain，调用方循环到 pending=false，因此每一块都有界。
class RebuildDrain {
  RebuildDrain({this.maxMarksPerDrain = 2});

  /// 单次排水的标记数上限；批次数 = ceil(markCount / maxMarksPerDrain)。
  final int maxMarksPerDrain;

  int _marks = 0;

  bool get pending => _marks > 0;

  /// 当前待排标记数（测试/日志核账用）。
  int get pendingMarks => _marks;

  void mark() => _marks++;

  /// 排一批（至多 maxMarksPerDrain 条）标记；返回实际 run 次数。
  /// 排水期间新增的标记留给调用方下一批（保证每一块都有界）。
  Future<int> drain(Future<void> Function() run) async {
    if (_marks == 0) return 0;
    final cap = maxMarksPerDrain > 0 ? maxMarksPerDrain : 1;
    final chunk = _marks < cap ? _marks : cap;
    _marks -= chunk;
    var runs = 0;
    for (var i = 0; i < chunk; i++) {
      if (i > 0) await Future<void>.delayed(Duration.zero);
      await run();
      runs++;
    }
    return runs;
  }
}
