library;

import 'package:flutter/foundation.dart' show debugPrint, kDebugMode;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../scan/ingest_controller.dart'
    show appDatabaseProvider, libraryVersionProvider;

/// 空库统一引导句（B2-1）：助手 chip、人物/事件空回执共用同一入口文案。
const String kEmptyLibraryScanHint = '相册还是空的——先到相册页点「扫描照片」入库，完成后我再来帮你整理。';

bool greetingIsEmptyLibrary(String greeting) =>
    greeting.startsWith('相册还是空的');

/// 助手空态问候（纯端侧统计，零云端）。纯函数便于单测。
String libraryGreeting(
    {required int photos,
    required int clusters,
    required int events,
    required DateTime now,
    int unnamedPeople = 0,
    int? activeClusters}) {
  if (photos == 0) return kEmptyLibraryScanHint;
  final hour = now.hour;
  final hello = hour < 6
      ? '深夜好'
      : hour < 12
          ? '早上好'
          : hour < 18
              ? '下午好'
              : '晚上好';
  final buf = StringBuffer('$hello！你的相册已有 $photos 张照片');
  // 缺省沿用旧口径；显式传值（provider 已改）按活成员簇计。
  final shownClusters = activeClusters ?? clusters;
  if (shownClusters > 0) buf.write('、$shownClusters 个分类');
  if (events > 0) buf.write('、$events 个事件');
  buf.write('。想从哪里开始？');
  if (unnamedPeople > 0) {
    buf.write('\n另外，相册里有 $unnamedPeople 位常出现的人物还没名字——'
        '回一句「这是XX」就能帮他们建人物页。');
  }
  return buf.toString();
}

final libraryGreetingProvider = FutureProvider.autoDispose<String>((ref) async {
  final sw = Stopwatch()..start();
  ref.watch(libraryVersionProvider);
  final db = await ref.watch(appDatabaseProvider.future);
  // 人物征询（2026-10-18）：未命名且 ≥5 张的人物最多征询 3 位，
  // agent_memory face_ask:<pid> 键=每位只问一次。
  // P6：征询门一条 SQL（R2-8 口径不变：按照片数判「常出现」，单张九宫格
  // 证件照 9 脸不够格），不再逐人查照片数。
  final ungated = [
    for (final id in db.faceDao.unnamedPeopleWithMinPhotos(5))
      if (db.agentMemory.get('face_ask:$id') == null) id,
  ].take(3).toList();
  for (final id in ungated) {
    db.agentMemory.upsert('face_ask:$id', '1');
  }
  // B1-4：分类数与 library_overview 同口径——簇表存在且有活成员的簇才计入
  // （一条 SQL）；照片数 / 簇数改标量 COUNT，不再全表加载（P6）。
  final activeClusterCount = db.db
      .select('SELECT COUNT(DISTINCT pc.cluster_id) AS n FROM photo_cluster pc '
          'JOIN cluster c ON c.cluster_id = pc.cluster_id '
          'JOIN photo_meta pm ON pm.id = pc.photo_id AND pm.deleted = 0')
      .first['n'] as int;
  final greeting = libraryGreeting(
    photos: db.photoMeta.count(),
    clusters: db.clusterDao.count(),
    events: db.eventDao.countEvents(),
    now: DateTime.now(),
    unnamedPeople: ungated.length,
    activeClusters: activeClusterCount,
  );
  // 只打计数与毫秒，不带任何库内容。
  if (kDebugMode) debugPrint('[greeting] ms=${sw.elapsedMilliseconds}');
  return greeting;
});
