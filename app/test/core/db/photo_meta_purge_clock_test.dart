/// T16/E27（2026-11-10）：purgeExpired 时钟跳变守卫测试。
///
/// 缺陷：purgeExpired 判据 DateTime.now()-30d，设备时钟向前跳（离线多日/
/// 时区修正/模拟器滞后）→ cutoff 前跳 → 回收站（deleted=1，可恢复）被
/// 一次性永久转墓碑（deleted=2，不可恢复），用户毫不知情。
/// 修法（2026-11-10 复审裁决版）：clock_guard 单行表记录本库见过的最大
/// 时间戳。时钟回退→整轮跳过（不改写 guard）；前向→判据每轮最多前进
/// 24h（钳制），guard 恒写本轮读数——真实久未开 App 逐轮追上，永不冻结。
///
/// 全部用例走 `purgeExpired(nowMs:)` 注入时钟（固定纪元 t0），确定性、
/// 不依赖真实墙钟。**fixture 注意**：tempDb() 开库时 app_database.dart
/// 的懒触发已用真实墙钟跑过一次 purge（guard=真实 now），故 guard 态一律
/// 由 setGuard/clearGuard 显式摆好，不靠「新库无记录」假设。
///
/// 诚实注记：用例 2-4 的守卫行为在 HEAD（无守卫）上不存在——HEAD 不建
/// clock_guard 表也不读它，行为是 purge 按裸墙钟直接执行。测试断言的是
/// 修后契约；HEAD 行为可由原三行代码直接推得，未伪造红灯运行。
/// 用例 2 同时锁首版守卫的冻结缺陷（「超前>24h 即跳过」会让 10 天没开
/// App 的库永不清理）——该版下用例 2 是红灯。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/photo_meta_dao.dart';

import '../../helpers/db_kit.dart';

/// 固定测试纪元（2023-11-14T22:13:20Z），全用例确定性。
const int t0 = 1700000000000;
const int day = 24 * 60 * 60 * 1000;

/// 与 photo_meta_dao.dart 内联 DDL 逐字一致（测试独立性：不依赖生产建表时机）。
const String _clockGuardDdl = 'CREATE TABLE IF NOT EXISTS clock_guard('
    'id INTEGER PRIMARY KEY CHECK (id = 1), '
    'last_seen_ms INTEGER NOT NULL)';

/// 直接写守卫值（模拟「上次运行留下的高水位」）。
void setGuard(AppDatabase db, int ms) {
  db.db.execute(_clockGuardDdl);
  db.db.execute(
      'INSERT INTO clock_guard (id, last_seen_ms) VALUES (1, ?) '
      'ON CONFLICT(id) DO UPDATE SET last_seen_ms = excluded.last_seen_ms',
      [ms]);
}

/// 清守卫记录（模拟「从未跑过 purge 的库」——tempDb 开库已写真实墙钟 guard，
/// 需显式清掉）。
void clearGuard(AppDatabase db) {
  db.db.execute(_clockGuardDdl);
  db.db.execute('DELETE FROM clock_guard');
}

/// 插入一条躺在回收站的照片（deleted=1 + 指定 deleted_at）。
void insertBinRow(AppDatabase db, String id, int deletedAtMs) {
  db.photoMeta.upsert(testPhotoMeta(id));
  db.db.execute(
      'UPDATE photo_meta SET deleted = 1, deleted_at = ? WHERE id = ?',
      [deletedAtMs, id]);
}

int? readGuard(AppDatabase db) {
  final rows =
      db.db.select('SELECT last_seen_ms FROM clock_guard WHERE id = 1');
  return rows.isEmpty ? null : rows.first['last_seen_ms'] as int;
}

int deletedFlag(AppDatabase db, String id) => db.db
    .select('SELECT deleted FROM photo_meta WHERE id = ?', [id])
    .first['deleted'] as int;

void main() {
  late AppDatabase db;

  setUp(() {
    db = tempDb();
  });

  test('无守卫记录的库：31 天旧行清理 + 守卫落本轮 now', () {
    clearGuard(db); // tempDb 开库已写真实墙钟 guard，清掉模拟「从未跑过」
    insertBinRow(db, 'p1', t0 - 31 * day);

    final n = db.photoMeta.purgeExpired(nowMs: () => t0);

    expect(n, 1);
    expect(deletedFlag(db, 'p1'), 2);
    expect(readGuard(db), t0);
  });

  test('无永久冻结（核心回归）：guard 落后 10 天 → 照常清理，guard 只前进一个 slack', () {
    setGuard(db, t0);
    // 判据钳到 guard+24h=t0+1d：30d+24h 前软删的行照删（仅差 1ms 验边界）。
    insertBinRow(db, 'p1', t0 + day - 30 * day - 1);

    final n = db.photoMeta.purgeExpired(nowMs: () => t0 + 10 * day);

    expect(n, 1, reason: '首版守卫（超前>24h 即冻结）在此红灯：10 天未开 App 会被永久停掉清理');
    expect(deletedFlag(db, 'p1'), 2);
    // guard 写钳制后判据：落后 10 天时本轮只追 1 天，后续每开一次再追 1 天。
    // 关键是「不冻结」——小步追赶而非一次跳到位。
    expect(readGuard(db), t0 + day);
    // 连开两轮后 guard 继续前进，证明追赶是真在发生而不是停在原地。
    db.photoMeta.purgeExpired(nowMs: () => t0 + 10 * day);
    expect(readGuard(db), t0 + 2 * day);
  });

  test('时钟回退保守：now < guard → 返 0、行保留、guard 不变', () {
    setGuard(db, t0);
    insertBinRow(db, 'p1', t0 - 31 * day);

    final n = db.photoMeta.purgeExpired(nowMs: () => t0 - day);

    expect(n, 0);
    expect(deletedFlag(db, 'p1'), 1);
    expect(readGuard(db), t0);
  });

  test('前跳有界：guard 落后 100 天 → 本轮判据只前进 24h，35 天旧行不清理', () {
    setGuard(db, t0);
    // 行的「now」=t0+100d：deleted_at = (t0+100d)-35d = t0+65d，远新于
    // 钳制后 cutoff=t0+1d-30d → 不清理。
    insertBinRow(db, 'p1', t0 + 100 * day - 35 * day);

    final n = db.photoMeta.purgeExpired(nowMs: () => t0 + 100 * day);

    expect(n, 0);
    expect(deletedFlag(db, 'p1'), 1);
    // guard 写的是**钳制后判据**（t0+1d），不是墙钟读数（t0+100d）。
    // 写墙钟会让钳制只生效一轮，见下条用例。
    expect(readGuard(db), t0 + day);
  });

  test('前跳持续两轮不得一次性推穿（回收站整批永久墓碑化回归）', () {
    // 错钟持续存在（改日期/校时事故、模拟器 guest 时钟滞后）：
    // guard=t0 → 第 1 轮钳到 t0+1d；第 2 轮墙钟仍是 t0+100d。
    // 若 guard 写的是原始墙钟，第 2 轮 now-guard≈0 → 不再钳制 →
    // cutoff=t0+70d → 回收站里 30~36 天档的行被整批转 deleted=2（不可恢复）。
    setGuard(db, t0);
    // 第 1 轮：deleted_at 落在跳变窗内，两轮都不该被清。
    insertBinRow(db, 'p1', t0 + 100 * day - 35 * day);
    expect(db.photoMeta.purgeExpired(nowMs: () => t0 + 100 * day), 0);
    expect(deletedFlag(db, 'p1'), 1);

    // 第 2 轮：钟仍错。判据必须仍然只到 t0+2d，行必须还活着。
    expect(db.photoMeta.purgeExpired(nowMs: () => t0 + 100 * day), 0);
    expect(deletedFlag(db, 'p1'), 1,
        reason: '错钟持续两轮不得把回收站行永久墓碑化');
    expect(readGuard(db), t0 + 2 * day,
        reason: 'guard 每轮只前进一个 slack');
  });

  test('稳态不变：guard 落后 1h → 31 天旧行照常清理', () {
    setGuard(db, t0 - 3600000);
    insertBinRow(db, 'p1', t0 - 31 * day);

    final n = db.photoMeta.purgeExpired(nowMs: () => t0);

    expect(n, 1);
    expect(deletedFlag(db, 'p1'), 2);
  });

  // B5 CRACK-m1purge：到期清理墓碑写 reason='expired'，与用户永久删除
  // （'user'）区分，回收站页据此披露「自动清理 N 张」。旧行为把到期行
  // 覆写成 'user'（冒充用户手动删除），披露无依据。
  test('到期清理行 reason=expired 且计入 countPurgedExpired', () {
    clearGuard(db);
    insertBinRow(db, 'p1', t0 - 31 * day);

    final n = db.photoMeta.purgeExpired(nowMs: () => t0);

    expect(n, 1);
    final reason = db.db
        .select('SELECT deleted_reason FROM photo_meta WHERE id = ?', ['p1'])
        .first['deleted_reason'] as String?;
    expect(reason, PhotoMetaDao.deletedReasonExpired);
    expect(db.photoMeta.countPurgedExpired(), 1);
  });

  test('hideForever（reason=user）与旧清理行都不混入到期清理计数', () {
    clearGuard(db);
    db.photoMeta.upsert(testPhotoMeta('p2'));
    db.photoMeta.hideForever(['p2']);
    // 模拟改动前旧清理行：reason='user' 的存量墓碑（不追溯）。
    db.photoMeta.upsert(testPhotoMeta('p3'));
    db.db.execute(
        "UPDATE photo_meta SET deleted = 2, deleted_reason = 'user' "
        "WHERE id = 'p3'");
    insertBinRow(db, 'p1', t0 - 31 * day);

    expect(db.photoMeta.purgeExpired(nowMs: () => t0), 1);
    // 只有本轮到期清理行（p1）计入；user 手动隐藏（p2）与旧清理行（p3）不进。
    expect(db.photoMeta.countPurgedExpired(), 1);
  });
}
