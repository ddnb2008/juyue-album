// #14：reenrich/reface/自动管线互斥。①-④ 用 Completer 构造真实重叠窗口，
// ⑦ 用 Completer 门控启动门闸。清表次数以生产日志锚为准；sqlite3 触发器按
// 被删行数记录，只用来确认表真被清。
// ⑤ 锁住 DB 打开失败路径的锁释放，⑥ 是守卫源码形态锁，补行为夹具无法穿透
// 的同步前缀，⑦ 锁住命令路径不绕过 startupGate。
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/ocr_meta_dao.dart';
import 'package:juyue_album/domain/photo_meta.dart';
import 'package:juyue_album/features/enrich/enrich_controller.dart';
import 'package:juyue_album/features/events/event_controller.dart';
import 'package:juyue_album/features/ocr/ocr_vec_controller.dart';
import 'package:juyue_album/features/pipeline/pipeline_controller.dart';
import 'package:juyue_album/features/scan/ingest_controller.dart'
    show appDatabaseProvider, IngestController, IngestState,
        ingestControllerProvider;
import 'package:juyue_album/features/vector/vectorize_controller.dart';

/// 在 start() 内停住，制造「命令/自动管线真在跑且尚未到清表点」的窗口。
class _GatedEnrich extends EnrichController {
  _GatedEnrich(this.entered, this.release);

  final Completer<void> entered;
  final Completer<void> release;

  @override
  Future<List<String>> start({
    int? limit,
    void Function()? onBatchDone,
  }) async {
    if (!entered.isCompleted) entered.complete();
    await release.future;
    return <String>[];
  }
}

class _EnrichDone extends EnrichController {
  @override
  Future<List<String>> start({
    int? limit,
    void Function()? onBatchDone,
  }) async =>
      <String>[];
}

class _IngestIdle extends IngestController {
  @override
  IngestState build() => const IngestState();
}

class _VectorizeDone extends VectorizeController {
  @override
  Future<void> start() async {}
}

class _OcrVecDone extends OcrVecController {
  @override
  Future<void> start({int? limit, bool backfillOnly = false}) async {}
}

class _EventDone extends EventController {
  @override
  Future<void> rebuild() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;
  late AppDatabase db;
  late List<String> prints;
  late int startCount;
  late DebugPrintCallback prevPrint;

  setUp(() {
    SharedPreferences.setMockInitialValues({
      'active_mode': 'cloud',
      'recluster_state': '{"v":2,"c":0}',
    });
    PipelineController.resetStartupGate();
    tmp = Directory.systemTemp.createTempSync('pipeline_mutex_');
    db = AppDatabase.openAt(File('${tmp.path}/album.db'));
    // 真 thumb 让 _healBrokenThumbs 跳过平台通道。
    final thumb = File('${tmp.path}/thumb.jpg')
      ..writeAsBytesSync([0xFF, 0xD8, 0xFF, 0xE0]);
    db.photoMeta.upsert(PhotoMeta(
      id: 'p1',
      path: 'p1',
      sha256: 's1',
      modality: MediaModality.photo,
      kind: 'video',
      thumbPath: thumb.path,
    ));
    db.ocrMeta.upsert(OcrRow(
      photoId: 'p1',
      text: 'hello',
      density: 0.5,
      nBlocks: 1,
      status: 'done',
      source: 'enrich',
    ));
    // 目录路由缓存命中 → CarrierService 不打 SO；face_meta 行使人脸判据不缺。
    db.db.execute("INSERT INTO dir_route(dir_name,route,conf,src) "
        "VALUES ('Camera','visual',0.9,'test')");
    db.db.execute(
        'INSERT INTO face_meta (photo_id, created_at) VALUES (?, ?)', ['p1', 0]);
    // 触发器是行级 AFTER DELETE：空表上的重复 DELETE 不增计数，只用来
    // 证明表真被清过；真实的清表次数以 wipeLogs() 的生产日志为准。
    db.db.execute('CREATE TABLE IF NOT EXISTS wipe_log(n INTEGER)');
    db.db.execute('CREATE TRIGGER IF NOT EXISTS ocr_wipe_count '
        'AFTER DELETE ON ocr_meta BEGIN '
        'INSERT INTO wipe_log(n) VALUES(1); END');
    db.db.execute('CREATE TRIGGER IF NOT EXISTS face_wipe_count '
        'AFTER DELETE ON face BEGIN '
        'INSERT INTO wipe_log(n) VALUES(1); END');
    prints = <String>[];
    startCount = 0;
    prevPrint = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null) {
        prints.add(message);
        if (message.startsWith('[album-pipeline] start pending=')) startCount++;
      }
    };
  });

  tearDown(() {
    debugPrint = prevPrint;
    PipelineController.resetStartupGate();
    db.close();
    tmp.deleteSync(recursive: true);
  });

  int wipeCount() =>
      db.db.select('SELECT COUNT(*) AS c FROM wipe_log').first['c'] as int;

  /// 业务侧可见的清表动作次数（生产日志锚），与触发器相互独立。
  int wipeLogs() => prints
      .where((line) => line == '[album-pipeline] reenrich: ocr_meta wiped')
      .length;

  int pipelineStarts() => startCount;

  int ocrRows() =>
      db.db.select('SELECT COUNT(*) AS c FROM ocr_meta').first['c'] as int;

  ProviderContainer container({
    required EnrichController enrich,
    required Completer<void> gated,
  }) {
    final c = ProviderContainer(overrides: [
      appDatabaseProvider.overrideWith((ref) async => db),
      ingestControllerProvider.overrideWith(_IngestIdle.new),
      enrichControllerProvider.overrideWith(() => enrich),
      vectorizeControllerProvider.overrideWith(_VectorizeDone.new),
      ocrVecControllerProvider.overrideWith(_OcrVecDone.new),
      eventControllerProvider.overrideWith(_EventDone.new),
    ]);
    addTearDown(() {
      if (!gated.isCompleted) gated.complete();
      c.dispose();
    });
    return c;
  }

  /// 让排队中的 Future 至少走完一轮微任务（同步入口判据已先行生效）。
  Future<void> settle() async {
    for (var i = 0; i < 8; i++) {
      await Future<void>.delayed(Duration.zero);
    }
  }

  test('① 两条并发 reenrich：第二条立即 busy，真实清表恰好一次', () async {
    final entered = Completer<void>();
    final release = Completer<void>();
    final c = container(enrich: _GatedEnrich(entered, release), gated: release);
    final notifier = c.read(pipelineControllerProvider.notifier);

    final first = notifier.reenrich();
    await settle();
    expect(ocrRows(), 0, reason: '首条命令已跨过清表点并进入管线');
    expect(wipeCount(), 1, reason: '首条命令真清了一次表');
    expect(wipeLogs(), 1, reason: '生产日志也只记录一次清表');
    final auto = notifier.runIfNeeded();
    var autoDone = false;
    unawaited(auto.then((_) => autoDone = true));
    await settle();
    expect(autoDone, isFalse, reason: '自动触发必须等首条命令完成');
    final second = await notifier.reenrich();
    expect(second, 'busy', reason: '第二条命令不得再次入场');
    expect(wipeCount(), 1, reason: '被拒命令绝不能到达 DELETE');
    await entered.future;
    release.complete();
    expect(await first, 'reenrich done');
    await settle();
    expect(autoDone, isTrue,
        reason: '首条命令必须唤醒自己的等待凭据，不得被并发命令覆盖');
    expect(await auto, isFalse);
    expect(pipelineStarts(), 1, reason: '全链只启动一次');
    expect(wipeCount(), 1, reason: '释放后仍不得补一次清表');
    expect(wipeLogs(), 1, reason: '释放后仍不得补一次清表日志');
  });

  test('② reface 挂起时外部 reenrich：busy，清表恰好一次', () async {
    final entered = Completer<void>();
    final release = Completer<void>();
    final c = container(enrich: _GatedEnrich(entered, release), gated: release);
    final notifier = c.read(pipelineControllerProvider.notifier);

    final reface = notifier.reface();
    await settle();
    expect(wipeCount(), 1, reason: 'reface 共用核心，只清一次 ocr_meta');
    expect(wipeLogs(), 1, reason: 'reface 也只走一次清表代码路径');
    final result = await notifier.reenrich();
    expect(result, 'busy', reason: 'reface 持锁期间 reenrich 不得入场');
    expect(wipeCount(), 1, reason: '被拒 reenrich 绝不能到达 DELETE');
    expect(wipeLogs(), 1, reason: '被拒 reenrich 绝不能走清表代码路径');
    expect(await notifier.reface(), 'busy',
        reason: 'reface 自身也不得与持锁中的 reface 重叠入场');
    expect(wipeLogs(), 1, reason: '被拒 reface 绝不能走清表代码路径');

    await entered.future;
    release.complete();
    expect(await reface, 'reface done');
    expect(
        db.db.select('SELECT COUNT(*) AS c FROM face').first['c'] as int, 0,
        reason: 'reface 的人脸三表清理语义不得退化');
    expect(pipelineStarts(), 1);
  });

  test('③ startupGate 未放行：命令 busy，表未被清，释放后仅一条管线', () async {
    final gate = Completer<void>();
    PipelineController.startupGate = gate.future;
    final governor = Completer<void>();
    final c = container(enrich: _GatedEnrich(governor, governor),
        gated: governor);
    final notifier = c.read(pipelineControllerProvider.notifier);

    final auto = notifier.runIfNeeded();
    // 让自动管线在 startupGate 的 await 上挂起，再越过 `_tryOpenDb()` 放行
    // 命令，把 #14 的「初检已过、清表前复查」窗口真实撑开。
    await settle();
    governor.complete();
    final cmd = notifier.reenrich();
    await settle();
    expect(await cmd, 'busy',
        reason: '已入场但尚不可见的管线也必须挡住命令');
    expect(ocrRows(), 1, reason: '用户收到 busy 时 OCR 表必须原封不动');
    expect(wipeCount(), 0, reason: '命令绝不能在 pending gate 期间清表');
    expect(await notifier.reface(), 'busy',
        reason: 'pending gate 期间 reface 同样不得入场');
    expect(
        db.db.select('SELECT COUNT(*) AS c FROM face_meta').first['c'] as int,
        1,
        reason: '命令 busy 时人脸三表也必须原封不动');

    gate.complete();
    expect(await auto, isTrue, reason: '门闸放行后自动管线继续全链');
    expect(wipeCount(), 0, reason: '自动管线本身不清 OCR 表');
    expect(pipelineStarts(), 1, reason: '只启动一条管线，不双跑');
  });

  test('④ 命令挂起期自动触发：等待命令完成，返回 false 且不另起管线', () async {
    final entered = Completer<void>();
    final release = Completer<void>();
    final c = container(enrich: _GatedEnrich(entered, release), gated: release);
    final notifier = c.read(pipelineControllerProvider.notifier);

    final command = notifier.reenrich();
    await settle();
    final auto = notifier.runIfNeeded();
    var autoDone = false;
    unawaited(auto.then((_) => autoDone = true));
    await settle();
    expect(autoDone, isFalse,
        reason: '计划 T5 Test②：自动触发需等待命令完成，不得立刻返回');
    expect(wipeCount(), 1, reason: '等待期间不得额外清表');
    expect(wipeLogs(), 1, reason: '等待期间不得额外走清表代码路径');

    await entered.future;
    release.complete();
    expect(await command, 'reenrich done');
    expect(await auto, isFalse,
        reason: '命令已跑过 force 全链，自动触发不再另起一轮');
    expect(pipelineStarts(), 1, reason: '真实管线启动次数恰好一次');
    expect(wipeCount(), 1);
  });

  test('⑤ DB 打不开：失败后释放命令锁，后续命令不永久 busy', () async {
    var fail = true;
    final c = ProviderContainer(overrides: [
      // 先让首条命令在 _tryOpenDb() 上失败，再失效 provider 换成真库验锁。
      appDatabaseProvider.overrideWith((ref) async {
        if (fail) throw StateError('打不开');
        return db;
      }),
      ingestControllerProvider.overrideWith(_IngestIdle.new),
      enrichControllerProvider.overrideWith(_EnrichDone.new),
      vectorizeControllerProvider.overrideWith(_VectorizeDone.new),
      ocrVecControllerProvider.overrideWith(_OcrVecDone.new),
      eventControllerProvider.overrideWith(_EventDone.new),
    ]);
    addTearDown(c.dispose);
    final notifier = c.read(pipelineControllerProvider.notifier);

    expect(await notifier.reenrich(), contains('failed: '),
        reason: '库打开失败按既有四态回报');
    fail = false;
    c.invalidate(appDatabaseProvider);
    expect(await notifier.reenrich(), 'reenrich done',
        reason: '失败路径也必须走 finally，否则命令锁永久占坑');
    expect(wipeCount(), 1, reason: '第二次命令只清一次表');
  });

  test('⑥ 守卫源码形态锁：三个入场判据与 finally 释放不得被删', () {
    // 行为用例的 Completer 只能停住 enrich；入口判据在同步前缀里，删掉后
    // 下游 _inFlight 仍可能把行为测试接住（复审会做外科删除）。本例按仓库
    // 既有「源级锁」idiom 锁住那些不可由当前时序夹具复现的守卫形态。
    final src = File('lib/features/pipeline/pipeline_controller.dart')
        .readAsStringSync();
    expect(src.contains('_inFlight || _pipelineStarting || _commandInFlight'),
        isTrue,
        reason: '命令入口必须同时挡住活管线、pending gate 与并发命令');
    expect(src.contains("if (_inFlight || _pipelineStarting) return 'busy';"),
        isTrue,
        reason: '清表前的复查是纵深防御，行为夹具穿不透，故锁源码形态');
    expect(src.contains('_pipelineStarting = true;'), isTrue,
        reason: '自动管线须在 startupGate await 之前同步入场');
    expect(src.contains('_commandInFlight = false;'), isTrue,
        reason: '命令锁必须在 finally 释放，否则后续命令永久 busy');
    expect(src.contains('_commandDone = Completer<void>();'), isTrue,
        reason: '自动触发的等待凭据必须与命令同生命周期');
  });
  test('⑦ startupGate 未放行时单独 reenrich：先等门闸，不提前清表/开跑', () async {
    final gate = Completer<void>();
    PipelineController.startupGate = gate.future;
    final entered = Completer<void>();
    final release = Completer<void>();
    final c = container(enrich: _GatedEnrich(entered, release), gated: release);
    final notifier = c.read(pipelineControllerProvider.notifier);

    final command = notifier.reenrich();
    var commandDone = false;
    unawaited(command.then((_) => commandDone = true));
    await settle();
    expect(commandDone, isFalse, reason: '命令必须等启动迁移完成');
    expect(ocrRows(), 1, reason: '门闸未放行时 OCR 表原封不动');
    expect(wipeLogs(), 0, reason: '门闸未放行时绝不能走清表代码路径');
    expect(pipelineStarts(), 0, reason: '门闸未放行时绝不能启动管线');
    expect(await notifier.reenrich(), 'busy',
        reason: '等待门闸期间命令锁已在握，并发命令不得入场');

    gate.complete();
    await entered.future;
    expect(pipelineStarts(), 1, reason: '门闸放行后恰好启动一条管线');
    expect(ocrRows(), 0, reason: '放行后才清表');
    expect(wipeLogs(), 1, reason: '放行后只清一次表');
    release.complete();
    expect(await command, 'reenrich done');
  });
}
