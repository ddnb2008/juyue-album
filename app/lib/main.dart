import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:path_provider/path_provider.dart' as pp;
import 'package:shared_preferences/shared_preferences.dart';

import 'app/router.dart';
import 'app/theme.dart';
import 'data/embedding/tongyi_embedding.dart';
import 'data/media/tall_thumb_migration.dart';
import 'data/face/face_ort_client.dart' show sampleFactorFor, parseEyefixBefore;
import 'debug_diagnose.dart';
import 'features/agent/assistant_controller.dart';
import 'features/classify/cluster_controller.dart';
import 'features/classify/naming_service.dart';
import 'features/events/event_controller.dart';
import 'features/events/event_index_service.dart';
import 'features/ocr/ocr_controller.dart';
import 'features/dedup/dedup_controller.dart';
import 'features/dedup/dedup_pre.dart';
import 'features/pipeline/pipeline_controller.dart';
import 'features/ocr/ocr_vec_controller.dart';
import 'features/scan/ingest_controller.dart';
import 'features/scan/modality_recompute.dart';
import 'features/search/search_controller.dart';
import 'features/vector/vectorize_controller.dart';
import 'features/local_mode/ort_client.dart';
import 'features/local_mode/tokenizer/hf_tokenizer.dart';
import 'features/local_mode/local_db_bootstrap.dart';
import 'features/local_mode/local_enrich_runner.dart';
import 'features/local_mode/egg_vision_embed.dart';
import 'features/local_mode/egg_text_embed.dart';
import 'features/local_mode/local_model_paths.dart';
import 'features/local_mode/local_vec_purge.dart';
import 'features/enrich/enrich_controller.dart';
import 'core/db/app_database.dart';
import 'core/db/ocr_full_vec_dao.dart';
import 'core/utils/framework_error_log.dart';
import 'data/ocr/paddle_ocr_native_service.dart';
import 'data/face/local_face_client.dart';
import 'package:photo_manager/photo_manager.dart';

/// 全局容器引用（debug 广播通道驱动 IngestController 用；runApp 后赋值）。
/// 测试会多次 build AlbumAgentApp，允许覆盖赋值（最后一个生效）。
ProviderContainer? _container;

/// 图片缓存上限：1000 张/100MB 默认太省——大库翻页/进出详情时已看过的
/// 照片被逐出缓存，重进即「灰块→淡入」重载（R2-2 灰块风暴）。
/// 300MB 按需分配非预占，低端机内存占用上升是已知代价。提取成函数仅为可测
/// （main_startup_guard_test.dart 同层先例）。
void configureImageCache() {
  PaintingBinding.instance.imageCache
    ..maximumSizeBytes = 300 << 20
    ..maximumSize = 1500;
}

void main() {
  // release 包应用自身不再向 logcat 写任何内容；错误类型与栈经 consolePrint
  // 直写，不受置空影响。
  final consolePrint = debugPrint;
  if (kReleaseMode) debugPrint = (String? message, {int? wrapWidth}) {};
  // #250（二次 main 覆盖启动门闸）：同一 isolate 内被再次调用时（引擎
  // 重启、测试多次 build），本函数会重新给 PipelineController.startupGate
  // 赋一个新的 Future，而上一轮赋值若仍在跑，两轮迁移会并发写同一
  // DB/thumbs。这里拒绝重入——真正的冷启动每次都是全新 isolate，不受影响。
  if (_mainEntered) {
    debugPrint('[lifecycle] main reentry ignored');
    return;
  }
  _mainEntered = true;
  debugPrint('[lifecycle] process start/rebuild');
  // 必须先初始化 binding，否则 setMethodCallHandler 断言失败（S2.0 实测）。
  WidgetsFlutterBinding.ensureInitialized();
  configureImageCache();
  // 启动兜底（2026-11-10 T17/E28）：runApp 之前任何一步抛错都会让 App
  // 停在白屏/黑屏且无任何痕迹。逐步隔离——单步失败只损失该功能，
  // 不得阻断 runApp。
  try {
    // 温度监听初始化（B3 T5）
    ThermalMonitor.instance.initChannel();
  } catch (e, st) {
    if (kDebugMode) debugPrint('[startup] 温度监听初始化失败（继续）: $e\n$st');
  }
  try {
    // 沉浸式：内容延伸到状态栏/手势条下，系统栏透明。
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  } catch (e, st) {
    if (kDebugMode) debugPrint('[startup] 沉浸式设置失败（继续）: $e\n$st');
  }
  try {
    _bindDebugChannel();
  } catch (e, st) {
    if (kDebugMode) debugPrint('[startup] debug 通道绑定失败（继续）: $e\n$st');
  }
  // 框架层错误：保留默认控制台输出（debug 排查用），release 也不静默吞。
  // S12（2026-11-26）：release 只转异常类型名+栈前 5 帧给默认 handler，
  // message/context/informationCollector 永不携带（照片文件名/路径不外泄）。
  final prevOnError = FlutterError.onError;
  FlutterError.onError = (details) {
    // E4/S12（2026-11-26）：先记一笔（类型名+栈前 5 帧，无消息/上下文），
    // debug 与 release 都走——release 用户遇到异常后「复制管线诊断」有据可查。
    recordFrameworkError(details);
    if (kDebugMode) {
      prevOnError?.call(details);
      debugPrint('[flutter-error] ${details.exceptionAsString()}');
    } else {
      // 类型名+前五帧出自 frameworkErrorTrace（无消息/上下文）；默认 handler
      // 首条错误带这段栈打印，后续错误只出摘要。
      prevOnError?.call(FlutterErrorDetails(
        exception: details.exception.runtimeType,
        library: details.library,
        stack: frameworkErrorTrace(details),
      ));
      consolePrint('[flutter-error] ${details.exception.runtimeType}\n${frameworkErrorTrace(details)}');
    }
  };
  PlatformDispatcher.instance.onError = (Object error, StackTrace stack) {
    recordUncaughtError(error, stack);
    if (kDebugMode) return false;
    consolePrint('[uncaught] ${error.runtimeType}\n${frameworkErrorFramesFor(stack)}');
    return true;
  };
  // 启动窗口内的构建失败=致命（无 ProviderScope/无法自恢复）→ 启动失败页；
  // 启动完成后的任意 widget 构建错误只影响局部，退回框架默认错误块，
  // 不再用「请重启应用/检查存储空间」的启动文案盖住整个界面。
  ErrorWidget.builder = (details) {
    // #126：窗口内发生构建失败就记一笔粘住——下面帧回调据此拒绝关窗，
    // 否则失败页只闪一帧，同一子树下一帧重建就降级成静默灰块。
    if (!_startupComplete) _startupFailed = true;
    return buildErrorWidget(details,
        startupComplete: _startupComplete, startupFailed: _startupFailed);
  };

  ProviderContainer? container;
  try {
    container = _bindContainer();
  } catch (e, st) {
    if (kDebugMode) debugPrint('[startup] 容器构建失败: $e\n$st');
  }
  if (container == null) {
    // #330：容器构建失败同样要关窗——本函数在此 return，之后再也不会有
    // 帧回调。窗口不关，兜底屏内任何后续 build 错误都会在它里面再套一层
    // 启动失败页（嵌套 MaterialApp），而不是退回局部静默块。
    _startupComplete = true;
    runApp(const StartupFailureApp());
    return;
  }
  final c = container;

  // T4：DB 预热——开库与引擎预热并行跑，不等首帧才开库。FutureProvider 的
  // future 只算一次，后续 startupGate 与各读库处复用同一次开库；吞错不
  // 阻断，失败走各读库处的既有错误路径。
  unawaited(() async {
    try {
      await c.read(appDatabaseProvider.future);
    } catch (e, st) {
      if (kDebugMode) debugPrint('[startup] DB 预热失败（继续）: $e\n$st');
    }
  }());

  // Task L2 + T23：两处启动迁移串行执行，并由 PipelineController 的
  // startupGate 挡住首轮管线——三者共用同一 AppDatabase 与
  // thumbs/<id>.jpg，并发会让 dedup1 读到半截 JPEG。各自吞错不阻断下一段。
  PipelineController.startupGate = () async {
    try {
      final db = await c.read(appDatabaseProvider.future);
      final thumbsDir = await c.read(thumbsDirProvider.future);
      await runTallThumbMigration(db: db, thumbsDir: thumbsDir);
    } catch (e, st) {
      if (kDebugMode) {
        debugPrint('[tall-thumb-migration] startup hook error: $e');
        debugPrint('[tall-thumb-migration] stack: $st');
      }
    }
    try {
      const flagKey = 'ocr_blockid_text_hash_v1';
      final sp = await SharedPreferences.getInstance();
      if (sp.getBool(flagKey) == true) {
        if (kDebugMode) debugPrint('[ocr-blockid-migration] flag already set, skipping');
      } else {
        final db = await c.read(appDatabaseProvider.future);
        final n = db.db.select(blockIdMigrationCountSql).first['n'] as int;
        db.db.execute(blockIdMigrationDeleteSql);
        await sp.setBool(flagKey, true);
        if (kDebugMode) debugPrint('[ocr-blockid-migration] wiped $n rows, flag set: $flagKey');
      }
    } catch (e, st) {
      if (kDebugMode) {
        debugPrint('[ocr-blockid-migration] startup hook error: $e');
        debugPrint('[ocr-blockid-migration] stack: $st');
      }
    }
  }();

  runApp(UncontrolledProviderScope(
    container: c,
    child: const AlbumAgentApp(),
  ));
  // 必须等首帧建完才关启动窗口：runApp 是同步调度，首帧构建发生在之后的
  // 帧回调里——若在此直接置位，首帧 build 抛错会被当成「运行期局部错误」
  // 退回框架默认块，恰好丢掉 StartupFailureApp 要兜的那一类。
  // 覆盖范围的诚实边界：这个兜底屏只覆盖首帧 build 期间的构建错误；
  // 真正的初始化（两处迁移、权限刷新、首轮管线）都发生在首帧之后，
  // 由各自的 try/catch 与管线 error 相位上报，不在此窗口内。
  WidgetsBinding.instance.addPostFrameCallback((_) {
    debugPrint('[lifecycle] first frame');
    // #126：启动窗口内已经出现过构建失败时，窗口必须保持打开——
    // 否则首帧失败页只闪一帧，同一子树下一帧重建就降级成静默灰块，
    // 用户看到「启动时遇到问题」一闪而过而非可读的失败页。
    if (_startupFailed) return;
    _startupComplete = true;
  });
}

/// blockId 迁移谓词：旧格式 `photoId#b序号` / `photoId#name` 恰一个 #；
/// 新格式多一段内容 hash（恰两个 #）。两条 SQL 由生产与测试共用，杜绝手抄漂移。
@visibleForTesting
const String legacyBlockIdWhere =
    "LENGTH(block_id) - LENGTH(REPLACE(block_id, '#', '')) = 1";

@visibleForTesting
const String blockIdMigrationCountSql =
    'SELECT COUNT(*) AS n FROM text_block_vec3 WHERE $legacyBlockIdWhere';

@visibleForTesting
const String blockIdMigrationDeleteSql =
    'DELETE FROM text_block_vec3 WHERE $legacyBlockIdWhere';

/// 启动失败的判定只认「启动窗口」：runApp 之后任何局部 widget 构建错误
/// 都退回框架默认错误块，不再全屏盖启动文案。
///
/// A-M2：debug 保留异常原文（排查必需），**release 不得把异常 toString 贴给
/// 用户**——框架默认 `_defaultErrorWidgetBuilder` 的契约就是「debug 显示原文、
/// release 只显示灰底」（framework.dart:5667），此前这里恒 `ErrorWidget(...)`
/// 把 release 的降级抹掉了，等于把路径/SQL/内部类名/堆栈片段渲染到屏幕上。
@visibleForTesting
Widget buildErrorWidget(FlutterErrorDetails details,
        {required bool startupComplete, bool startupFailed = false}) {
  // #126：启动窗口内已失败过就持续返回失败页——窗口不会再关，
  // 失败页必须跟着粘住，否则用户只看得到一帧提示。
  if (!startupComplete || startupFailed) return const StartupFailureApp();
  if (kDebugMode) return ErrorWidget(details.exception);
  return const _SilentErrorBox();
}

/// release 下的局部构建失败占位。刻意是最轻的叶子节点：出错时框架处于
/// 不稳定态，任何依赖 Provider/主题/路由的 widget 都可能二次抛错。
class _SilentErrorBox extends StatelessWidget {
  const _SilentErrorBox();
  @override
  Widget build(BuildContext context) => const ColoredBox(
        color: Color(0xFFE0E0E0),
        child: Center(
          child: Text('内容显示异常', style: TextStyle(color: Color(0xFF616161))),
        ),
      );
}

/// 启动失败兜底屏（2026-11-10 T17）：main 的某一步或首帧 build 抛错时
/// 顶替白屏/红屏。刻意不用 Provider/路由/主题包——出错时它们可能正是元凶。
/// 也刻意不做重试按钮：容器构建失败后本 widget 无 ProviderScope，
/// 没有可安全重试的入口，重试只会再抛一次。
class StartupFailureApp extends StatelessWidget {
  const StartupFailureApp({super.key});
  @override
  Widget build(BuildContext context) => const MaterialApp(
        debugShowCheckedModeBanner: false,
        home: Scaffold(
          body: Center(
            child: Padding(
              padding: EdgeInsets.all(24),
              child: Text(
                '启动时遇到问题，请重启应用。\n如果反复出现，请检查设备存储空间是否充足。',
                textAlign: TextAlign.center,
              ),
            ),
          ),
        ),
      );
}

/// S2.0 测试基建：接收调试指令（仅 debug 构建有调用方；release 无效）。
///
/// 首选入口（LineageOS 13 会拦 shell 广播，见 MainActivity 注释）：
///   adb shell am start -n com.ddnb2008.juyue/.MainActivity \
///     --es debug_cmd scan
///   adb shell am start -n com.ddnb2008.juyue/.MainActivity \
///     --es debug_cmd vectorize --es debug_key KEY
void _bindDebugChannel() {
  if (!kDebugMode) return;
  const channel = MethodChannel('album/debug');
  channel.setMethodCallHandler((call) async {
    debugPrint('[album-debug] recv ${call.method}');
    // 广播可能早于首帧（_container 尚未赋值），轮询等待至多 5s。
    for (var i = 0; i < 50 && !_containerBound; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    if (!_containerBound) {
      debugPrint('[album-debug] container never bound; give up');
      return null;
    }
    switch (call.method) {
      case 'debugAgentProbe':
        // 助手对话 adb 驱动口：arguments 为要发送的文本（可选）。
        // 用法: am start -n com.ddnb2008.juyue/.MainActivity \
        //   --es debug_cmd agentprobe --es debug_query "帮我找照片"
        final text = call.arguments as String?;
        debugPrint('[album-debug] agentProbe firing (q=${text != null})');
        unawaited(() async {
          // 冷启动竞态：db 未就绪时 read() 拿禁用态 controller（busy=true
          // 静默吞 send，真机 10-04 复现）——先等 db 就绪再取 controller。
          await _container!.read(appDatabaseProvider.future);
          // autoDispose 探针竞态（真机 10-05 05:31 实证）：冷启动在照片
          // tab，助手分支未挂载，read() 创建的 controller 零监听者，容器
          // 帧末即回收——轮中途 mounted=false，事件循环静默中止（工具结果
          // 到达死消费者，pill 永卡「正在…」）。listen() 挂空监听保活到轮末。
          final keepAlive = _container!.listen(assistantControllerProvider, (_, _) {});
          try {
            await _container!
                .read(assistantControllerProvider.notifier)
                .send(text == null || text.isEmpty ? '你好' : text);
          } finally {
            keepAlive.close();
          }
        }());
        debugPrint('[album-debug] agentProbe dispatched');
      case 'debugDisambig':
        // T-B2 设备探针：参数=g1:ids|g2:ids|g3:ids（合成 id），解析后注入卡片。
        final raw = call.arguments as String?;
        final groups = raw == null ? null : parseDisambigProbeGroups(raw);
        if (groups == null) {
          debugPrint('[album-debug] debugDisambig validation error');
          return null;
        }
        debugPrint('[album-debug] debugDisambig dispatching groups=${groups.length}');
        unawaited(() async {
          await _container!.read(appDatabaseProvider.future);
          final keepAlive =
              _container!.listen(assistantControllerProvider, (_, _) {});
          try {
            _container!
                .read(assistantControllerProvider.notifier)
                .injectDisambiguationForProbe(groups);
          } finally {
            keepAlive.close();
          }
        }());
      case 'debugScan':
        unawaited(
            _container!.read(ingestControllerProvider.notifier).startFullScan());
        debugPrint('[album-debug] startFullScan dispatched');
      case 'debugVectorize':
        final key = call.arguments as String?;
        final vc = _container!.read(vectorizeControllerProvider.notifier);
        if (key != null && key.isNotEmpty) vc.setApiKey(key);
        unawaited(vc.start());
        debugPrint('[album-debug] vectorize dispatched (key=${key != null})');
      case 'debugOcrReset':
        await (_container!.read(appDatabaseProvider.future))
            .then((db) => db.db.execute('DELETE FROM ocr_meta'));
        debugPrint('[album-debug] ocr_meta wiped');
      case 'debugOcr':
        // arguments: Map{limit?}（冒烟限量）。
        final args = call.arguments as Map<Object?, Object?>?;
        final limitStr = args?['limit'] as String?;
        final limit = limitStr == null ? null : int.tryParse(limitStr);
        unawaited(
            _container!.read(ocrControllerProvider.notifier).start(limit: limit));
        debugPrint('[album-debug] ocr dispatched (limit=$limit)');
      case 'debugOcrVec':
        // arguments: Map{key, limit?}
        final args = call.arguments as Map<Object?, Object?>?;
        final key = args?['key'] as String?;
        final limit = (args?['limit'] as String?) == null
            ? null
            : int.tryParse(args!['limit'] as String);
        final oc = _container!.read(ocrVecControllerProvider.notifier);
        if (key != null && key.isNotEmpty) oc.setApiKey(key);
        unawaited(oc.start(limit: limit));
        debugPrint('[album-debug] ocrvec dispatched (key=${key != null}, limit=$limit)');
      case 'debugCluster':
        // 两层 debug 缝：Kotlin 透传 --es debug_query budget；release 恒无此分支。
        if (kDebugMode) {
          final arguments = call.arguments as Map<Object?, Object?>?;
          if (arguments?['budget'] == true) {
            _container!.read(clusterControllerProvider.notifier)
                .forceBudgetForTest = true;
          }
        }
        unawaited(
            _container!.read(clusterControllerProvider.notifier).recluster());
        debugPrint('[album-debug] cluster dispatched');
      case 'debugModality':
        unawaited(() async {
          try {
            final db = await _container!.read(appDatabaseProvider.future);
            final n = recomputeModalityAll(db);
            debugPrint('[album-debug] modality 重仲裁改判 $n 张');
          } catch (e) {
            debugPrint('[album-debug] debugModality 失败: $e');
          }
        }());
      case 'debugNaming':
        // 四级命名服务 L1-L3（只筛未名簇，2026-09-29 幂等门）。
        unawaited(() async {
          try {
            final db = await _container!.read(appDatabaseProvider.future);
            final tags = {for (final t in db.photoTag.listAll()) t.photoId: t};
            final ocr = {for (final o in db.ocrMeta.listAll()) o.photoId: o};
            final clusters = <String, List<String>>{};
            for (final r in db.clusterDao.liveClusterMembers()) {
              clusters.putIfAbsent(r.clusterId, () => []).add(r.photoId);
            }
            if (clusters.isEmpty) {
              debugPrint('[album-debug] naming: no clusters');
              return;
            }
            final namedIds = {
              for (final c in db.clusterDao.listAll())
              if (c.name != null && c.name!.isNotEmpty) c.clusterId,
            };
            final todo = unnamedOnly(clusters, namedIds);
            if (todo.isEmpty) {
              debugPrint('[album-debug] naming: 全部已命名，跳过');
              return;
            }
            final svc = NamingService(tags: tags, ocr: ocr, clusters: todo);
            final result = await svc.nameAll();
            var named = 0;
            for (final e in result.names.entries) {
              db.clusterDao.setName(e.key, e.value, nameSrc: 'auto');
              named++;
            }
            debugPrint('[album-debug] naming: L1-L3=$named（输入 ${todo.length}）');
          } catch (e) {
            debugPrint('[album-debug] debugNaming 失败: $e');
          }
        }());
      case 'debugEvents':
        unawaited(
            _container!.read(eventControllerProvider.notifier).rebuild());
        debugPrint('[album-debug] events dispatched');
      case 'debugEvtidx':
        try {
          final db = await _container!.read(appDatabaseProvider.future);
          final embedder = TongyiEmbeddingClient();
          final svc = EventIndexService(db, embedder);
          final n = await svc.rebuild();
          debugPrint('[album-debug] evtidx done entries=$n');
        } catch (e) {
          debugPrint('[album-debug] evtidx error $e');
        }
      case 'debugEvtQuery':
        // arguments: Map{query} —— 事件级检索冒烟。
        final args = call.arguments as Map<Object?, Object?>?;
        final q = args?['query'] as String? ?? '';
        try {
          final db = await _container!.read(appDatabaseProvider.future);
          final embedder = TongyiEmbeddingClient();
          final qv = await embedder.embedText(q);
          final hits = EventIndexService(db, embedder).search(qv);
          // #252（库内容入 logcat）：查询原文与事件名都是用户库内容，
          // 落盘即违反内容回流红线。只留计数与余弦分——排查够用。
          debugPrint('[album-evtquery] q.len=${q.length} hits=${hits.length}');
          for (final h in hits) {
            debugPrint('[album-evtquery] ${h.cos.toStringAsFixed(3)} '
                '[${h.type}] (${h.nPhotos}张)');
          }
        } catch (e) {
          debugPrint('[album-evtquery] error $e');
        }
      case 'debugDedup':
        unawaited(_container!.read(dedupControllerProvider.notifier).scan());
      case 'debugDedupPre':
        // B9 事前合并层：arguments Map{stage: '1'|'2'|'all', rebuild?: 'vec'}。
        // stage2 需先有视觉向量；rebuild=vec 时串联 vectorize（重算成员
        // 向量后验证拷贝语义）。
        final args = call.arguments as Map<Object?, Object?>?;
        final stage = args?['stage'] as String? ?? 'all';
        unawaited(() async {
          try {
            final db = await _container!.read(appDatabaseProvider.future);
            if (stage == '1' || stage == 'all') {
              await rebuildMergeStage1(db);
            }
            if (stage == '2' || stage == 'all') {
              await rebuildMergeStage2(db, force: true);
            }
            if (args?['rebuild'] == 'vec') {
              final vc = _container!.read(vectorizeControllerProvider.notifier);
              await vc.start();
            }
          } catch (e) {
            debugPrint('[album-debug] debugDedupPre 失败: $e');
          }
        }());
      case 'debugPipeline':
        // 不新增照片触发管线（测试库结构保持）——adb:
        // am start -n com.ddnb2008.juyue/.MainActivity \
        //   --es debug_cmd pipeline
        unawaited(
            _container!.read(pipelineControllerProvider.notifier).runIfNeeded());
        debugPrint('[album-debug] pipeline dispatched');
      case 'debugReenrich':
        // 一键全库重跑 enrich（v2 口径切换载体）——adb:
        // am start -n com.ddnb2008.juyue/.MainActivity \
        //   --es debug_cmd reenrich
        unawaited(() async {
          final result = await _container!
              .read(pipelineControllerProvider.notifier)
              .reenrich();
          debugPrint('[album-debug] reenrich: $result');
        }());
      case 'debugReface':
        // 一键全库重跑人脸（阈值标定）——adb:
        // am start -n com.ddnb2008.juyue/.MainActivity \
        //   --es debug_cmd reface
        unawaited(() async {
          final result =
              await _container!.read(pipelineControllerProvider.notifier).reface();
          debugPrint('[album-debug] reface: $result');
        }());
      case 'debugOcrDens':
        // B5-4 OCR density 回填：删本地库 density=0 行 → enrich 自愈
        // 云库 density>0 零命中，模式安全。adb:
        // am start -n com.ddnb2008.juyue/.MainActivity \
        //   --es debug_cmd ocrdens
        unawaited(() async {
          final db = await _container!.read(appDatabaseProvider.future);
          try {
            final result = db.db.select(
              "SELECT COUNT(*) as n FROM ocr_meta WHERE density = 0.0",
            );
            final n = result.first['n'] as int;
            db.db.execute("DELETE FROM ocr_meta WHERE density = 0.0");
            debugPrint('[ocrdens] purged=$n');
          } catch (e) {
            debugPrint('[ocrdens] error: $e');
          }
        }());
      case 'debugEyefix':
        // 存量修补：eye_ratio 采样/原图空间混用修正——adb:
        // am start -n com.ddnb2008.juyue/.MainActivity \
        //   --es debug_cmd eyefix [--es debug_query <epoch-millis>]
        unawaited(() async {
          final db = await _container!.read(appDatabaseProvider.future);
          const flagKey = 'eye_ratio_fix_v1';
          try {
            final sp = await SharedPreferences.getInstance();
            if (sp.getBool(flagKey) == true) {
              debugPrint('[eyefix] already applied');
              return;
            }
            // 解析 before 过滤参数（可选）
            final args = call.arguments as Map<Object?, Object?>?;
            final before = parseEyefixBefore(args?['before']);
            // 查询需要修补的照片（join photo_meta 取宽高）
            final rows = db.db.select('''
              SELECT f.id, f.eye_ratio, pm.width, pm.height
              FROM face f
              JOIN photo_meta pm ON f.photo_id = pm.id
              WHERE pm.width > 0 AND pm.height > 0
                ${before != null ? 'AND f.created_at < ?' : ''}
            ''', before != null ? [before] : []);
            // 置位旗标：修补前置（防 crash 窗口重跑翻倍，代价=中途死留残迹可审计）
            await sp.setBool(flagKey, true);
            debugPrint('[eyefix] start: candidate photos=${rows.length}${before != null ? ' before=$before' : ''}');
            var repaired = 0;
            var skipped = 0;
            final factorPhotos = <int, int>{};
            for (final row in rows) {
              final w = row['width'] as int;
              final h = row['height'] as int;
              final factor = sampleFactorFor(w, h);
              if (factor == 1) {
                skipped++;
                continue;
              }
              final faceId = row['id'] as String;
              final oldRatio = row['eye_ratio'] as double;
              final newRatio = oldRatio * factor;
              db.db.execute('UPDATE face SET eye_ratio = ? WHERE id = ?', [newRatio, faceId]);
              repaired++;
              factorPhotos[factor] = (factorPhotos[factor] ?? 0) + 1;
            }
            final factorList = factorPhotos.entries.map((e) => 'factor=${e.key}:${e.value}').join(', ');
            debugPrint('[eyefix] repaired=$repaired skipped=$skipped factor>1 photos=${factorPhotos.length} $factorList');
          } catch (e, st) {
            debugPrint('[eyefix] error: $e');
            debugPrint('[eyefix] stack: $st');
          }
        }());
      case 'debugSearch':
        // arguments: Map{query, mode?}（mode: v21 默认 | rerank=v2 A/B）
        final args = call.arguments as Map<Object?, Object?>?;
        final query = args?['query'] as String?;
        final mode = args?['mode'] as String? ?? 'v21';
        if (query == null || query.isEmpty) {
          debugPrint('[album-debug] debugSearch: query missing');
          return null;
        }
        final sc = _container!.read(albumSearchControllerProvider.notifier);
        unawaited(sc.search(query, mode: mode == 'rerank' ? 'v2' : 'v21'));
        debugPrint('[album-debug] search dispatched q="$query" mode=$mode');
      case 'debugDiagnose':
        // 诊断命令：各泳道计数+一致性探针——adb:
        // am start -n com.ddnb2008.juyue/.MainActivity \
        //   --es debug_cmd diagnose
        unawaited(() async {
          try {
            final db = await _container!.read(appDatabaseProvider.future);
            final counts = <String, int>{
              'photoMetaLive': db.photoMeta.count(),
              'photoMetaSoftDeleted': db.db
                  .select('SELECT COUNT(*) c FROM photo_meta WHERE deleted = 1')
                  .first['c'] as int,
              'photoMetaTombstone': db.db
                  .select('SELECT COUNT(*) c FROM photo_meta WHERE deleted = 2')
                  .first['c'] as int,
              'visualVec': db.visualVec.count(),
              'ocrMeta': db.ocrMeta.count(),
              'face': db.db
                  .select('SELECT COUNT(*) c FROM face')
                  .first['c'] as int,
              'person': db.db
                  .select('SELECT COUNT(*) c FROM person')
                  .first['c'] as int,
              'cluster': db.clusterDao.count(),
              'photoClusterOrphan': db.db.select('''
                SELECT COUNT(*) c FROM photo_cluster pc
                LEFT JOIN cluster cl ON pc.cluster_id = cl.cluster_id
                LEFT JOIN photo_meta pm ON pc.photo_id = pm.id AND pm.deleted = 0
                WHERE cl.cluster_id IS NULL OR pm.id IS NULL
              ''').first['c'] as int,
              'clusterEmpty': db.db.select('''
                SELECT COUNT(*) c FROM cluster cl
                WHERE NOT EXISTS (
                  SELECT 1 FROM photo_cluster pc
                  JOIN photo_meta pm ON pc.photo_id = pm.id
                  WHERE pc.cluster_id = cl.cluster_id AND pm.deleted = 0
                )
              ''').first['c'] as int,
              'event': db.eventDao.countEvents(),
              'eventIndex': db.db
                  .select('SELECT COUNT(*) c FROM event_index')
                  .first['c'] as int,
            };
            final dbSizeBytes = db.file.lengthSync();
            final report = buildDiagnoseReport(counts, dbSizeBytes);
            debugPrint(report);
          } catch (e) {
            debugPrint('[album-diagnose] error: $e');
          }
        }());
      case 'debugOrtPreproc':
        // 图像前处理对拍：加载 test_image.png → Kotlin ImagePreprocess.toTensor →
        // logcat 输出 checksum + first 16 float 值，与 python fixture 对拍。
        // adb: am start -n com.ddnb2008.juyue/.MainActivity --es debug_cmd ortpre
        unawaited(() async {
          try {
            final data = await rootBundle.load('test/fixtures/local_mode/test_image.png');
            final tmpDir = await pp.getTemporaryDirectory();
            final imgFile = File('${tmpDir.path}/test_image.png');
            await imgFile.writeAsBytes(data.buffer.asUint8List(), flush: true);

            const ch = MethodChannel('flutter_paddle_ocr/ort_generic');
            final result = await ch.invokeMethod<Map<Object?, Object?>>(
              'preprocessImage',
              {'imagePath': imgFile.path},
            );

            if (result != null) {
              final shape = result['shape'] as List<Object?>;
              final checksum = result['checksum'] as String;
              final first16 = (result['first16'] as List<Object?>).cast<double>();
              debugPrint('[ortpre] shape=$shape');
              debugPrint('[ortpre] checksum=$checksum');
              debugPrint('[ortpre] first16=$first16');
            }
          } catch (e) {
            debugPrint('[ortpre] error: $e');
          }
        }());
      case 'debugOrtLoad':
        // 外部数据双 ABI 加载原型：尝试从指定路径加载 ONNX 模型（含 .onnx_data）。
        // adb: am start -n com.ddnb2008.juyue/.MainActivity \
        //   --es debug_cmd ortload --es debug_query /data/local/tmp/model.onnx
        unawaited(() async {
          final stopwatch = Stopwatch()..start();
          try {
            // debug_query carries the model path (passed via pendingQuery in Kotlin)
            final modelPath = call.arguments as String?;
            if (modelPath == null || modelPath.isEmpty) {
              debugPrint('[ortload] error: model path is empty (pass via --es debug_query)');
              return;
            }

            debugPrint('[ortload] attempting to load: $modelPath');
            final file = File(modelPath);
            if (!await file.exists()) {
              debugPrint('[ortload] error: file not found: $modelPath');
              return;
            }

            final fileSize = await file.length();
            debugPrint('[ortload] file size: ${fileSize}B (${(fileSize / 1024 / 1024).toStringAsFixed(1)}MB)');

            // Check for companion .onnx_data file (ONNX external data convention)
            // If model is model.onnx, external data is model.onnx_data (not model.onnx.onnx_data)
            final dataPath = modelPath.replaceAll(RegExp(r'\.onnx$'), '.onnx_data');
            final dataFile = File(dataPath);
            final hasExternalData = await dataFile.exists();
            if (hasExternalData) {
              final dataSize = await dataFile.length();
              debugPrint('[ortload] external data: $dataPath (${(dataSize / 1024 / 1024).toStringAsFixed(1)}MB)');
            } else {
              debugPrint('[ortload] no external data file (single-file model)');
            }

            // Create ORT session via OrtEngine
            const ch = MethodChannel('flutter_paddle_ocr/ort_generic');
            final handle = await ch.invokeMethod<int>('createSession', {
              'modelPath': modelPath,
            });

            stopwatch.stop();
            if (handle != null) {
              // Read input/output names to verify session is functional
              final inputs = await ch.invokeMethod<List<Object?>>('inputNames', {
                'handle': handle,
              });
              final outputs = await ch.invokeMethod<List<Object?>>('outputNames', {
                'handle': handle,
              });

              debugPrint('[ortload] SUCCESS: session created in ${stopwatch.elapsedMilliseconds}ms');
              debugPrint('[ortload] handle=$handle');
              debugPrint('[ortload] inputs=${inputs?.cast<String>()}');
              debugPrint('[ortload] outputs=${outputs?.cast<String>()}');

              // Close session to release resources
              await ch.invokeMethod('close', {'handle': handle});
              debugPrint('[ortload] session closed');
            } else {
              debugPrint('[ortload] error: createSession returned null handle');
            }
          } catch (e, st) {
            stopwatch.stop();
            debugPrint('[ortload] FAILED after ${stopwatch.elapsedMilliseconds}ms: $e');
            debugPrint('[ortload] stack: $st');
          }
        }());
      case 'debugLocalDbInit':
        // 本地档 DB 首次建库引导（Task 2）：确保本地 DB 文件存在 + 置位旗标。
        // adb: am start -n com.ddnb2008.juyue/.MainActivity --es debug_cmd localdbinit
        unawaited(() async {
          try {
            debugPrint('[localdbinit] starting local DB bootstrap');
            final path = await LocalDbBootstrap.ensureInitialized();
            debugPrint('[localdbinit] done: $path');
          } catch (e, st) {
            debugPrint('[localdbinit] FAILED: $e');
            debugPrint('[localdbinit] stack: $st');
          }
        }());
      case 'debugEggTextEmbed':
        // EmbeddingGemma 文本塔推理（Task 3）：debug_query 携带待嵌入文本。
        // adb: am start -n com.ddnb2008.juyue/.MainActivity \
        //   --es debug_cmd eggtxt --es debug_query "一张照片"
        // Models must be at /data/local/tmp/model_q4f16.onnx (+ .onnx_data)
        unawaited(() async {
          final stopwatch = Stopwatch()..start();
          try {
            final text = call.arguments as String?;
            if (text == null || text.isEmpty) {
              debugPrint('[eggtxt] error: text is empty (pass via --es debug_query)');
              return;
            }
            // #252：待嵌入文本即用户库内容（OCR 片段/文件名），不落 logcat。
            debugPrint('[eggtxt] text.len=${text.length}');

            // Load EmbeddingGemma tokenizer from device (not assets/egg2 which is LFM)
            final tokenizer = await HfTokenizer.fromFile('/data/local/tmp/egg/tokenizer.json');

            // Use raw channel with /data/local/tmp model path (not OrtClient asset staging)
            const ch = MethodChannel('flutter_paddle_ocr/ort_generic');
            final modelPath = '/data/local/tmp/model_q4f16.onnx';
            final modelFile = File(modelPath);
            if (!await modelFile.exists()) {
              debugPrint('[eggtxt] error: model not found: $modelPath');
              return;
            }

            final handle = await ch.invokeMethod<int>('createSession', {
              'modelPath': modelPath,
            });
            if (handle == null) {
              debugPrint('[eggtxt] error: createSession returned null');
              return;
            }

            try {
              final inputs = await ch.invokeMethod<List<Object?>>('inputNames', {
                'handle': handle,
              });
              final outputs = await ch.invokeMethod<List<Object?>>('outputNames', {
                'handle': handle,
              });
              debugPrint('[eggtxt] inputs=$inputs');
              debugPrint('[eggtxt] outputs=$outputs');

              final tokenIds = tokenizer.encode(text);
              debugPrint('[eggtxt] tokenIds=$tokenIds (len=${tokenIds.length})');

              final seqLen = tokenIds.length;
              final inputIds = tokenIds.map((e) => e).toList();
              final attentionMask = List.filled(seqLen, 1);
              final emptyFeatures = <double>[];

              final feeds = <String, dynamic>{
                'input_ids': {'data': inputIds, 'shape': [1, seqLen], 'dtype': 'int64'},
                'attention_mask': {'data': attentionMask, 'shape': [1, seqLen], 'dtype': 'int64'},
                'image_features': {'data': emptyFeatures, 'shape': [0, 512]},
                'video_features': {'data': emptyFeatures, 'shape': [0, 512]},
                'audio_features': {'data': emptyFeatures, 'shape': [0, 512]},
              };

              final runResult = await ch.invokeMethod<Map<Object?, Object?>>('run', {
                'handle': handle,
                'feeds': feeds,
                'outputNames': (outputs ?? []).cast<String>(),
              });

              if (runResult == null) {
                debugPrint('[eggtxt] error: run returned null');
                return;
              }

              // Select sentence_embedding (768-dim), not last_hidden_state (seq×vocab)
              final outName = 'sentence_embedding';
              final rawVec = runResult[outName] as List<Object?>;
              final vec = Float32List.fromList(
                  [for (final e in rawVec) (e as num).toDouble()]);
              stopwatch.stop();

              var checksum = 0.0;
              for (final v in vec) {
                checksum += v;
              }

              debugPrint('[eggtxt] output dim=${vec.length}');
              debugPrint('[eggtxt] checksum=$checksum');
              debugPrint('[eggtxt] first16=${vec.take(16).toList()}');
              debugPrint('[eggtxt] latency=${stopwatch.elapsedMilliseconds}ms');
            } finally {
              await ch.invokeMethod('close', {'handle': handle});
            }
          } catch (e, st) {
            stopwatch.stop();
            debugPrint('[eggtxt] FAILED after ${stopwatch.elapsedMilliseconds}ms: $e');
            debugPrint('[eggtxt] stack: $st');
          }
        }());
      case 'debugEggVisionEmbed':
        // EmbeddingGemma 视觉塔推理（Task 3）：debug_query 携带图像路径。
        // adb: am start -n com.ddnb2008.juyue/.MainActivity \
        //   --es debug_cmd eggvis --es debug_query /data/local/tmp/test_image.png
        // Models must be at /data/local/tmp/model_q4f16.onnx + /data/local/tmp/egg/vision_encoder_q4f16.onnx
        unawaited(() async {
          final stopwatch = Stopwatch()..start();
          try {
            final imagePath = call.arguments as String?;
            if (imagePath == null || imagePath.isEmpty) {
              debugPrint('[eggvis] error: imagePath is empty (pass via --es debug_query)');
              return;
            }
            debugPrint('[eggvis] imagePath=$imagePath');

            final file = File(imagePath);
            if (!await file.exists()) {
              debugPrint('[eggvis] error: file not found: $imagePath');
              return;
            }

            const textModelPath = '/data/local/tmp/model_q4f16.onnx';
            const visionModelPath = '/data/local/tmp/egg/vision_encoder_q4f16.onnx';

            if (!await File(textModelPath).exists()) {
              debugPrint('[eggvis] error: text model not found: $textModelPath');
              return;
            }
            if (!await File(visionModelPath).exists()) {
              debugPrint('[eggvis] error: vision model not found: $visionModelPath');
              return;
            }

            const ch = MethodChannel('flutter_paddle_ocr/ort_generic');
            final result = await ch.invokeMethod<List<Object?>>('eggVisionEmbed', {
              'imagePath': imagePath,
              'visionModelPath': visionModelPath,
              'textModelPath': textModelPath,
            });

            if (result == null) {
              debugPrint('[eggvis] error: eggVisionEmbed returned null');
              return;
            }

            final vec = Float32List.fromList(
                [for (final e in result) (e as num).toDouble()]);
            stopwatch.stop();

            var checksum = 0.0;
            for (final v in vec) {
              checksum += v;
            }

            debugPrint('[eggvis] output dim=${vec.length}');
            debugPrint('[eggvis] checksum=$checksum');
            debugPrint('[eggvis] first16=${vec.take(16).toList()}');
            debugPrint('[eggvis] latency=${stopwatch.elapsedMilliseconds}ms');
          } catch (e, st) {
            stopwatch.stop();
            debugPrint('[eggvis] FAILED after ${stopwatch.elapsedMilliseconds}ms: $e');
            debugPrint('[eggvis] stack: $st');
          }
        }());
      case 'debugLocalEnrich':
        // 本地视觉班 enrich 一轮（Task 4）：门控+取消+进度。
        // adb: am start -n com.ddnb2008.juyue/.MainActivity \
        //   --es debug_cmd localenrich [--ei localenrich_limit N]
        unawaited(() async {
          AppDatabase? localDb;
          try {
            // FIX 3: 强制打开本地档 DB（不受 active_mode 影响）
            final localDbPath = await LocalDbBootstrap.ensureInitialized();
            localDb = AppDatabase.openAt(File(localDbPath));

            // FIX 3: 从本地档 DB 读取模型路径
            final modelPaths = await localModelPaths();
            if (modelPaths == null) {
              debugPrint('[local-enrich] 模型缺失：files/models/<space>/（先推模型文件）');
              return;
            }

            // FIX 3: 读取可选的 limit 参数
            final args = call.arguments as Map<Object?, Object?>?;
            final limit = (args?['limit'] as int?) ?? -1;

            final runner = LocalEnrichRunner(
              embedder: EggVisionEmbed(
                visionModelPath: modelPaths.vision,
                textModelPath: modelPaths.text,
              ),
              photoTagDao: localDb.photoTag,
              visualVecStore: localDb.visualVec,
            );
            final session = LocalEnrichSession(runner: runner);

            final photos = localDb.photoMeta.listAll();
            if (photos.isEmpty) {
              debugPrint('[local-enrich] no photos in local DB');
              return;
            }

            final photoIds = <String>[];
            final imagePaths = <String>[];
            for (final m in photos) {
              final entity = await AssetEntity.fromId(m.id);
              if (entity == null) continue;
              final file = await entity.file;
              if (file == null) continue;
              photoIds.add(m.id);
              imagePaths.add(file.path);
            }

            // FIX 3: 如果有 limit，截取前 N 张
            final effectiveIds = limit > 0 && limit < photoIds.length
                ? photoIds.sublist(0, limit)
                : photoIds;
            final effectivePaths = limit > 0 && limit < imagePaths.length
                ? imagePaths.sublist(0, limit)
                : imagePaths;

            debugPrint('[local-enrich] debug cmd: ${effectiveIds.length} photos'
                '${limit > 0 ? ' (limit=$limit)' : ''}');
            final failed = await session.start(
              photoIds: effectiveIds,
              imagePaths: effectivePaths,
            );
            debugPrint('[local-enrich] debug done: failed=${failed.length}');
          } catch (e, st) {
            debugPrint('[local-enrich] debug FAILED: $e');
            debugPrint('[local-enrich] stack: $st');
          } finally {
            localDb?.close();
          }
        }());
      case 'debugLocalOcr':
        // 本地档 OCR 班存量补扫（Task 4）。
        // adb: am start -n com.ddnb2008.juyue/.MainActivity \
        //   --es debug_cmd localocr [--ei localenrich_limit N]
        unawaited(() async {
          AppDatabase? localDb;
          try {
            final localDbPath = await LocalDbBootstrap.ensureInitialized();
            localDb = AppDatabase.openAt(File(localDbPath));

            final modelPaths = await localModelPaths();
            if (modelPaths == null) {
              debugPrint('[local-ocr] 模型缺失：files/models/<space>/（先推模型文件）');
              return;
            }

            final tokPath = await eggTokenizerPath();
            if (tokPath == null) {
              debugPrint('[local-ocr] tokenizer 缺失: files/models/egg2/tokenizer.json（先推分词器）');
              return;
            }

            final args = call.arguments as Map<Object?, Object?>?;
            final limit = (args?['limit'] as int?) ?? -1;

            // 构造 OCR 依赖
            final ocrService = PaddleOcrNativeService();
            final ortClient = OrtClient(modelKey: 'egg2', modelPath: modelPaths.text);
            final tokenizer = await loadEggTokenizer(path: tokPath);
            final textEmbed = EggTextEmbed(ortClient, tokenizer);
            final ocrFullVecDao = OcrFullVecDao(localDb.db, expectedDim: 768);

            final runner = LocalEnrichRunner(
              embedder: EggVisionEmbed(
                visionModelPath: modelPaths.vision,
                textModelPath: modelPaths.text,
              ),
              photoTagDao: localDb.photoTag,
              visualVecStore: localDb.visualVec,
              ocrService: ocrService,
              textEmbedFn: textEmbed.embed,
              ocrMetaDao: localDb.ocrMeta,
              ocrFullVecDao: ocrFullVecDao,
            );

            // 读取所有照片
            final photos = localDb.photoMeta.listAll();
            if (photos.isEmpty) {
              debugPrint('[local-ocr] no photos in local DB');
              return;
            }

            // 筛选 OCR 未完成的照片（ocr_meta 缺位）
            final ocrDoneIds = localDb.ocrMeta.donePhotoIds();
            final todoPhotos = photos.where((m) => !ocrDoneIds.contains(m.id)).toList();

            // 应用 limit
            final effectivePhotos = limit > 0 && limit < todoPhotos.length
                ? todoPhotos.sublist(0, limit)
                : todoPhotos;

            debugPrint('[local-ocr] todo=${effectivePhotos.length}/${photos.length} photos'
                '${limit > 0 ? ' (limit=$limit)' : ''}');

            // 逐张补扫
            var done = 0;
            for (final m in effectivePhotos) {
              try {
                final entity = await AssetEntity.fromId(m.id);
                if (entity == null) continue;
                final file = await entity.file;
                if (file == null) continue;

                await runner.enrichOne(
                  photoId: m.id,
                  imagePath: file.path,
                  width: m.width,
                  height: m.height,
                );
                done++;
                if (done % 10 == 0) {
                  debugPrint('[local-ocr] done=$done/${effectivePhotos.length}');
                }
              } catch (e) {
                debugPrint('[local-ocr] failed on ${m.id}: $e');
              }
            }

            debugPrint('[local-ocr] debug done: $done/${effectivePhotos.length}');
          } catch (e, st) {
            debugPrint('[local-ocr] debug FAILED: $e');
            debugPrint('[local-ocr] stack: $st');
          } finally {
            localDb?.close();
          }
        }());
      case 'localvecpurge':
        // 清除本地库异维向量（混合维 corpus 根治工具）。
        // adb: am start -n com.ddnb2008.juyue/.MainActivity \
        //   --es debug_cmd localvecpurge
        unawaited(() async {
          AppDatabase? localDb;
          try {
            final localDbPath = await LocalDbBootstrap.ensureInitialized();
            localDb = AppDatabase.openAt(File(localDbPath));
            final deleted = purgeForeignVisualVecs(localDb);
            debugPrint('[local-vec-purge] deleted $deleted foreign visual_vec rows (dim!=768)');
          } catch (e, st) {
            debugPrint('[local-vec-purge] FAILED: $e');
            debugPrint('[local-vec-purge] stack: $st');
          } finally {
            localDb?.close();
          }
        }());
      case 'debugOrtFace':
        // 本地人脸链探针（Task T1）：对指定图跑 detect+embed，logcat 输出脸数/框/向量摘要。
        // adb: am start -n com.ddnb2008.juyue/.MainActivity \
        //   --es debug_cmd ortface [--es debug_query /path/to/image.jpg]
        unawaited(() async {
          try {
            final args = call.arguments as Map<Object?, Object?>?;
            final imagePath = (args?['query'] as String?) ?? '';
            if (imagePath.isEmpty) {
              debugPrint('[ortface] usage: --es debug_cmd ortface --es debug_query <imagePath>');
              return;
            }
            final imageFile = File(imagePath);
            if (!await imageFile.exists()) {
              debugPrint('[ortface] error: image not found: $imagePath');
              return;
            }

            final client = LocalFaceClient();
            try {
              await client.init();
              final result = await client.processPhoto(imagePath);
              final faces = result.faces;
              debugPrint('[ortface] faces=${faces.length}');
              for (var i = 0; i < faces.length; i++) {
                final f = faces[i];
                final bbox = f.bbox;
                final bboxStr = '[${bbox[0].toStringAsFixed(1)},${bbox[1].toStringAsFixed(1)},'
                    '${bbox[2].toStringAsFixed(1)},${bbox[3].toStringAsFixed(1)}]';
                var vecSum = 0.0;
                for (final x in f.vec) {
                  vecSum += x;
                }
                debugPrint('[ortface] face#$i score=${f.score.toStringAsFixed(3)} '
                    'bbox=$bboxStr vecLen=${f.vec.length} '
                    'vecSum=${vecSum.toStringAsFixed(4)} '
                    'eyeRatio=${f.eyeRatio.toStringAsFixed(3)}');
              }
            } finally {
              client.dispose();
            }
          } catch (e, st) {
            debugPrint('[ortface] FAILED: $e');
            debugPrint('[ortface] stack: $st');
          }
        }());
    }
    return null;
  });
}


var _containerBound = false;
var _startupComplete = false;

/// main() 重入守卫（#250）：同一 isolate 内二次调用直接返回，避免把
/// `PipelineController.startupGate` 覆盖成第二个 Future 而与在跑的迁移并发。
/// 冷启动恒为全新 isolate，生产路径不受影响；测试多次 build 也只会首次生效。
var _mainEntered = false;

/// 启动窗口内是否出现过构建失败（#126）。
///
/// 帧回调无条件把 `_startupComplete` 置真，而被 Flutter 替换掉的失败子树
/// 仍会在此后的重建里再次抛出——若不粘住失败标记，启动失败页只显示一帧，
/// 之后降级成静默灰块。置真后本进程不再关窗（与 resetStartupGate 同属进程级）。
var _startupFailed = false;

ProviderContainer _bindContainer() {
  final existing = _container;
  if (existing != null) return existing; // test multi-build reuse
  final c = ProviderContainer();
  _container = c;
  _containerBound = true;
  return c;
}

/// 智能相册分类 Agent · 安卓端侧 MVP（对应企划书 P2 阶段）。
///
/// 上游依据：仓库根《企划书.md》《功能实现细化.md》与
/// 《P0原型计划/P0结论报告.md》（v8 聚类体系，GO 结论）。
class AlbumAgentApp extends StatelessWidget {
  const AlbumAgentApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp.router(
      title: '掬月',
      theme: buildAppTheme(Brightness.light),
      darkTheme: buildAppTheme(Brightness.dark),
      themeMode: ThemeMode.system,
      routerConfig: router,
      locale: const Locale('zh'),
      supportedLocales: const [Locale('zh')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      debugShowCheckedModeBanner: false,
    );
  }
}
