/// 模型下载态的 store 层单例：页面退出后下载仍在跑，重进回显进度。
///
/// 复用 T1 的 ModelScopeDownloader 进度流与磁盘态，不另造第二套文件判定：
/// 「已就绪」恒由 ModelAssetStore（存在+大小）说了算（D3）。
///
/// T6：余量预检与版本解析收口在此单点——生产 `df -k` 的 KB→byte 解析、
/// `ModelAssetStore.activeVersionsFromDisk` 的逐组 async 解析都在 `instance()` 入口，
/// 零 SharedPreferences、零同步偏好读、零 debug 闸。
library;

import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:path_provider/path_provider.dart';

import 'model_asset_store.dart';
import 'model_manifest.dart';
import 'model_scope_downloader.dart';
import 'model_space_check.dart';

/// `df -k` 输出解析：按表头 `Avail`（或中文 `可用`）定位可用列，KB × 1024 → 字节。
/// 空输出/表头缺失/非数字/负数一律 -1 = 余量未知（由调用方诚实放行）。
/// 导出给测试用独立纯函数（零平台通道）。
int availableBytesFromDf(String output) {
  final lines = output.trim().split(RegExp(r'\r?\n'));
  if (lines.isEmpty || lines.first.trim().isEmpty) return -1;
  final headers = lines.first.trim().split(RegExp(r'\s+'));
  final availIndex = headers.indexWhere((h) => h == 'Avail' || h == '可用');
  if (availIndex < 0 || lines.length < 2) return -1;
  // 后续行至少得有可用列；df 偶发截断行直接当失败，不猜值。
  for (final line in lines.skip(1)) {
    final columns = line.trim().split(RegExp(r'\s+'));
    if (columns.length <= availIndex) return -1;
    final kb = int.tryParse(columns[availIndex]);
    if (kb == null || kb < 0) return -1;
    return kb * 1024;
  }
  return -1;
}

/// 生产余量探测：toybox/BusyBox `df -k <path>` 的 `Avail` 列。
/// 命令不可用/异常/解析失败一律 -1 = 未知（不阻止下载并留日志）。
Future<int> _availableBytesFor(Directory baseDir) async {
  try {
    final result = await Process.run('df', ['-k', baseDir.path]);
    if (result.exitCode != 0) return -1;
    return availableBytesFromDf(result.stdout.toString());
  } catch (e) {
    debugPrint('[model-store] 磁盘余量探测失败，按未知处理: $e');
    return -1;
  }
}

/// 整组下载的执行体。[emit] 让替换执行体的测试走同一套进度状态机。
typedef ModelGroupRunner = Future<void> Function(
  ModelGroup group,
  CancelToken token,
  void Function(ModelDownloadProgress progress) emit,
);

/// 一组的下载态快照（广播给页面；重进直接读 [current]）。
class ModelDownloadState {
  const ModelDownloadState({
    this.group,
    this.activeFileName,
    this.fraction = 0,
    this.failedFileName,
    this.failedMessage,
    this.finished = false,
    this.cancelled = false,
  });

  /// 非空=本轮下载属于该组；[finished] 区分进行中/已收尾。
  final ModelGroup? group;
  final String? activeFileName;
  final double fraction;
  final String? failedFileName;
  final String? failedMessage;
  final bool finished;
  final bool cancelled;

  bool get isDownloading => group != null && !finished && !cancelled;
  bool get isFailed => failedFileName != null;
}

/// 进程内单例：下载 Future 不挂在 widget 生命周期上。
class ModelDownloadStore {
  ModelDownloadStore._(
    this.assetStore,
    this.runner,
    this.unavailableReasonFor,
    this.baseDir,
    this.availableBytesForTests,
  );

  static ModelDownloadStore? _instance;

  /// 生产首启解析应用支持目录；测试注入临时目录（widget 测试还可替换执行体，
  /// 避开 fake-async 区不跑真实文件/网络 IO 的限制；T1 单测已覆盖真 dio 链）。
  static ModelDownloadStore configure({
    required Directory baseDir,
    Dio? dio,
    String Function(ModelAsset asset)? urlForTests,
    ModelGroupRunner? runnerForTests,
    String? Function(ModelGroup group)? unavailableReasonForTests,
    ModelAssetStore? assetStoreForTests,
    int Function()? availableBytesForTests,
    Map<ModelGroup, int>? activeVersions,
    @Deprecated('v1 兼容别名：按 egg2 组激活；新调用点必须传 activeVersions Map')
    int? activeVersion,
  }) {
    _instance?.dispose();
    final resolvedVersions = activeVersions ??
        (activeVersion == null
            ? null
            : {for (final g in ModelGroup.values) g: activeVersion});
    final assetStore =
        assetStoreForTests ?? ModelAssetStore(baseDir, activeVersions: resolvedVersions);
    if (assetStoreForTests == null && resolvedVersions != null) {
      for (final group in ModelGroup.values) {
        debugPrint('[model-store] 活跃版本解析 ${group.name}=${assetStore.versionFor(group)}');
      }
    }
    final downloader = ModelScopeDownloader(store: assetStore, dio: dio);
    final store = _instance = ModelDownloadStore._(
      assetStore,
      runnerForTests ??
          ((group, token, emit) => downloader.downloadGroup(
                group,
                cancelToken: token,
                urlFor: urlForTests == null ? null : (a) => urlForTests(a),
              )),
      unavailableReasonForTests ?? groupUnavailableReason,
      baseDir,
      availableBytesForTests,
    );
    store._progressSub = downloader.progress.listen(store.onProgress);
    return store;
  }

  /// 页面统一入口：首次调用时解析应用支持目录与盘上活跃版本（唯一生产 await 站点）。
  static Future<ModelDownloadStore> instance() async {
    final existing = _instance;
    if (existing != null) return existing;
    final baseDir = await getApplicationSupportDirectory();
    final activeVersions = await ModelAssetStore.activeVersionsFromDisk(baseDir);
    for (final group in ModelGroup.values) {
      debugPrint('[model-store] 活跃版本解析 ${group.name}=${activeVersions[group] ?? 1}');
    }
    final store = configure(baseDir: baseDir, activeVersions: activeVersions);
    // 生产余量探测也只在此 await 站点发生一次；后续 tryStart 同步读缓存。
    await store.prepareSpace();
    return store;
  }

  final ModelAssetStore assetStore;
  final ModelGroupRunner runner;
  final String? Function(ModelGroup group) unavailableReasonFor;
  final Directory baseDir;
  final int Function()? availableBytesForTests;
  StreamSubscription<ModelDownloadProgress>? _progressSub;

  final StreamController<ModelDownloadState> _states =
      StreamController<ModelDownloadState>.broadcast();
  CancelToken? _cancelToken;
  ModelGroup? _runningGroup;
  ModelDownloadState _state = const ModelDownloadState();

  Stream<ModelDownloadState> get states => _states.stream;

  /// 当前快照，供重进页面立即回显。
  ModelDownloadState get current => _state;

  /// 单件是否「已就绪」（存在+大小命中，D3 展示判据）。
  bool isReady(ModelAsset asset) => assetStore.statusOf(asset).isReady;

  /// 强制重下单件（MD-df6：尺寸匹配的损坏文件无 sha 复验，长按重下是唯一
  /// 自救通道）：删除本地副本后重走整组下载——就绪态纯由磁盘推导，删件即
  /// 回到未下载；就绪件由 downloader 跳过，重下件恒走 sha 门。
  /// 先守卫、再重探余量并过与 tryStart 同一空间门，最后才删件：
  /// 下载中重入/源未配置/余量不足时不动磁盘（删了却重下不了=数据损失）。
  /// R-F4a：余量未知（-1）按既有 tryStart 语义放行。
  Future<void> forceRedownload(ModelAsset asset) async {
    if (_state.isDownloading || unavailableReason(asset.group) != null) return;
    // 刷新空间态，不信任 instance() 时缓存的值（页面可能已开很久）。
    // 无注入 seam 且从未真探过（纯 configure 构造）时不走 Process.run：
    // widget 测试的 fake-async 区里 df 永不返回，且此时余量本就未知，
    // 按既有「未知放行」语义处理即可。生产 instance() 恒先 prepareSpace()，
    // 这里满足 _hasProbed 条件并重探真盘，符合 R-F4a。
    if (availableBytesForTests != null || _hasProbed) {
      await prepareSpace();
    }
    // 删除后目标会重新进入待下集合；预检时把目标算进去，口径与删后
    // tryStart 所见一致（其余就绪件由 downloader 跳过）。
    final pending = pendingAssets(asset.group, assetStore).toList()
      ..add(asset);
    if (_spaceGate(asset.group, pending) != null) return;
    final f = assetStore.fileFor(asset);
    if (f.existsSync()) f.deleteSync();
    // T2 起取消保留 .tmp；这里不删净会续上旧坏字节（尺寸门过不了 sha）。
    final tmp = File('${f.path}.tmp');
    if (tmp.existsSync()) tmp.deleteSync();
    start(asset.group);
  }

  /// 组 A 缺件名（T3 切档 gating：全 8 件齐才可切本地模式）。
  List<String> missingEgg2Names() => assetStore.missingNames(ModelGroup.egg2);

  /// 进度入口：真下载器订阅它，替换执行体的测试也经它进同一状态机。
  void onProgress(ModelDownloadProgress p) {
    _emit(ModelDownloadState(
      group: _runningGroup,
      activeFileName: p.fileName,
      fraction: p.fraction,
    ));
  }

  /// 该组是否可下载（T4 未配置态：源基址为空时禁用且不发请求）。
  String? unavailableReason(ModelGroup group) => unavailableReasonFor(group);

  /// 带磁盘余量预检的启动口（T5 页面调用）：
  /// 不足则零请求、写中文失败态并返回原因；未知/充足走既有 [start] 返回 null。
  /// 余量为异步探测，这里用缓存的同步注入/已探测值；`start()` 原语义不变。
  String? tryStart(ModelGroup group) {
    final failure = _spaceGate(group, pendingAssets(group, assetStore));
    if (failure != null) return failure;
    start(group);
    return null;
  }

  /// tryStart 与 forceRedownload 共用的空间门：不足写中文失败态并返回原因；
  /// -1=未知按既有语义放行（0 及以上走 checkDownloadSpace 判不足）。
  String? _spaceGate(ModelGroup group, Iterable<ModelAsset> pending) {
    final available = availableBytesForTests?.call() ?? _lastAvailableBytes;
    if (available >= 0) {
      final list = pending.toList();
      final check = checkDownloadSpace(availableBytes: available, pending: list);
      if (!check.ok) {
        final message = check.message ?? '存储空间不足，无法下载。';
        _emit(ModelDownloadState(
          group: group,
          activeFileName: list.isEmpty ? null : list.first.fileName,
          fraction: _state.fraction,
          failedFileName: list.isEmpty ? null : list.first.fileName,
          failedMessage: message,
          finished: true,
        ));
        return message;
      }
    } else {
      debugPrint('[model-store] 磁盘余量未知，不阻止下载 group=${group.name}');
    }
    return null;
  }

  /// 最后一次由 [prepareSpace] 探测到的字节数；未探测为 -1（未知）。
  int _lastAvailableBytes = -1;

  /// 是否走过至少一次空间探测（生产 instance() 恒为真）。
  bool _hasProbed = false;

  /// 生产入口在拉起下载前异步探测一次磁盘余量（零平台通道，走 `df -k`）。
  /// 注入测试 seam 时不探测真盘；失败/不可用留 -1 = 未知。
  Future<void> prepareSpace() async {
    _hasProbed = true;
    if (availableBytesForTests != null) {
      _lastAvailableBytes = availableBytesForTests!();
      return;
    }
    _lastAvailableBytes = await _availableBytesFor(baseDir);
  }

  /// 启动整组下载；已就绪件由 downloader 跳过，失败重试不重下已完成件。
  void start(ModelGroup group) {
    if (_state.isDownloading || unavailableReason(group) != null) return;
    final token = CancelToken();
    _cancelToken = token;
    _runningGroup = group;
    _emit(ModelDownloadState(group: group));
    unawaited(_run(group, token));
  }

  Future<void> _run(ModelGroup group, CancelToken token) async {
    try {
      await runner(group, token, onProgress);
      // 组下载成功=版本落位完成，按 T4 契约只保留恰好一个旧版；
      // 清理结果由返回值披露，失败零调用（catch 分支不触碰旧版本目录）。
      final removed = assetStore.pruneOldVersions(group);
      debugPrint('[model-store] 版本保留清理 group=${group.name} kept=1 removed=$removed');
      _emit(ModelDownloadState(
        group: group,
        activeFileName: _state.activeFileName,
        fraction: 1,
        finished: true,
      ));
    } catch (e) {
      final cancelled = token.isCancelled ||
          (e is DioException && e.type == DioExceptionType.cancel);
      // 断网可能发生在收到首块之前：此时 activeFileName 还停留在上一件
      // （已完成、磁盘已就绪），按磁盘态取第一个未就绪件才是真正在下的件。
      // 行 91：statusOf 在 catch 内可能抛（文件删除/IO 错），必须兜底防 UI 卡死。
      String name;
      try {
        name = assetsFor(group)
            .firstWhere(
              (a) => !assetStore.statusOf(a).isReady,
              orElse: () => assetsFor(group).first,
            )
            .fileName;
      } catch (_) {
        // 磁盘查询失败时用当前活动件或清单首件兜底，保证 failure 态必达。
        name = _state.activeFileName ?? assetsFor(group).first.fileName;
      }
      _emit(ModelDownloadState(
        group: group,
        activeFileName: name,
        fraction: _state.fraction,
        failedFileName: cancelled ? null : name,
        failedMessage: cancelled ? null : e.toString(),
        finished: true,
        cancelled: cancelled,
      ));
    } finally {
      _runningGroup = null;
      _cancelToken = null;
    }
  }

  /// 取消当前下载；downloader 的取消路径负责删 .tmp。
  void cancel() => _cancelToken?.cancel();

  void _emit(ModelDownloadState state) {
    _state = state;
    if (!_states.isClosed) _states.add(state);
  }

  void dispose() {
    unawaited(_progressSub?.cancel());
    unawaited(_states.close());
    _cancelToken?.cancel();
  }
}
