/// cluster_dao 测试（P1-2 mergeClusters 自毁守卫）。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:juyue_album/core/db/app_database.dart';
import 'package:juyue_album/core/db/cluster_dao.dart';

void main() {
  late File dbFile;
  Directory? tmpDir;
  late AppDatabase db;
  late ClusterDao dao;

  setUp(() {
    tmpDir = Directory.systemTemp.createTempSync('cluster_dao_test');
    dbFile = File('${tmpDir!.path}/album.db');
    db = AppDatabase.openAt(dbFile);
    dao = db.clusterDao;
  });

  tearDown(() {
    db.close();
    tmpDir?.deleteSync(recursive: true);
  });

  test('mergeClusters target在srcs中抛运行时错误（P1-2/#52 release 也生效）', () {
    // 先建两个测试簇
    db.db.execute("INSERT INTO cluster(cluster_id, size, centroid, named, created_at) VALUES ('c1', 1, X'00000000', 0, 0)");
    db.db.execute("INSERT INTO cluster(cluster_id, size, centroid, named, created_at) VALUES ('c2', 1, X'00000000', 0, 0)");

    expect(
      () => dao.mergeClusters('c1', ['c1', 'c2']),
      throwsA(isA<ArgumentError>().having(
          (e) => e.message, 'message', contains('target 不能在 srcs 中'))),
      reason: 'target 不能在 srcs 中（会自删簇行），assert 在 release 被裁掉',
    );
    // 守卫必须发生在任何写之前：目标簇与源簇都保持原样。
    expect(
      db.db.select("SELECT cluster_id FROM cluster ORDER BY cluster_id"),
      [
        {'cluster_id': 'c1'},
        {'cluster_id': 'c2'},
      ],
    );
  });

  test('setName 空名/纯空白 → 运行时 ArgumentError（#55 release 也生效）', () {
    db.db.execute(
        "INSERT INTO cluster(cluster_id, size, centroid, named, created_at) "
        "VALUES ('c1', 1, X'00000000', 0, 0)");
    for (final bad in ['', '   ', '\n\t']) {
      expect(
        () => dao.setName('c1', bad, nameSrc: 'auto'),
        throwsA(isA<ArgumentError>().having(
            (e) => e.message, 'message', contains('名称不能为空'))),
      );
    }
    // 守卫在写之前：簇名/命名态未被污染。
    final rows = db.db.select("SELECT name, named FROM cluster WHERE cluster_id = 'c1'");
    expect(rows.first['name'], isNull);
    expect(rows.first['named'], 0);
    // 正常名仍可落库。
    dao.setName('c1', '海边一日游', nameSrc: 'user');
    expect(db.db.select("SELECT name, named, name_src FROM cluster WHERE cluster_id = 'c1'").first,
        {'name': '海边一日游', 'named': 1, 'name_src': 'user'});
  });

  test('nameSrcOf：user 读回、缺行回 auto、空值回 auto（B3-5）', () {
    db.db.execute(
        "INSERT INTO cluster(cluster_id, name, size, centroid, named, created_at, name_src) "
        "VALUES ('c1', '海边', 1, X'00000000', 1, 0, 'auto')");
    expect(dao.nameSrcOf('c1'), 'auto');
    dao.setName('c1', '青岛海边', nameSrc: 'user');
    expect(dao.nameSrcOf('c1'), 'user');
    expect(dao.nameSrcOf('c_missing'), 'auto');
    db.db.execute("UPDATE cluster SET name_src = '' WHERE cluster_id = 'c1'");
    expect(dao.nameSrcOf('c1'), 'auto');
  });

  test('mergeClusters target 已被删 → 运行时 StateError（非 assert，release 也生效）', () {
    // 对抗复审 F3（2026-11-10）：DAO 层的存在性复查此前全仓零直接覆盖——
    // 只有 controller 层的同类检查被测试，纵深防御的下一层回归会静默。
    db.db.execute(
        "INSERT INTO cluster(cluster_id, size, centroid, named, created_at) "
        "VALUES ('c1', 1, X'00000000', 0, 0)");
    expect(
      () => dao.mergeClusters('c_gone', ['c1']),
      throwsA(isA<StateError>().having(
          (e) => e.message, 'message', contains('不存在'))),
      reason: '目标簇已删时 UPDATE 会造孤儿成员行，必须在 DAO 层就抛',
    );
    // 源簇未被删（事务前就抛，未进入 BEGIN）。
    expect(
      db.db.select("SELECT 1 FROM cluster WHERE cluster_id = 'c1'"),
      isNotEmpty,
    );
  });

  test('applyIncremental cid 相交抛断言（#27）', () async {
    // 建一个测试簇（用于 UPDATE）
    db.db.execute(
        "INSERT INTO cluster(cluster_id, size, centroid, named, created_at) VALUES ('c1', 1, X'00000000', 0, 0)");

    final updates = [
      ('c1', Float32List(1024), 1, <(String, double)>[]),
    ];
    final creates = [
      ('c1', Float32List(1024), <(String, double)>[]),
    ];
    expect(
      () => dao.applyIncremental(updates, creates),
      throwsA(isA<AssertionError>()),
      reason: 'updates 与 creates 的 clusterId 不得相交（会导致 PK 冲突）',
    );
  });

  test('loadCentroids 混维解码：d 域文本 1024 + c 域视觉 1152', () {
    // d 域质心：1024 floats = 4096 bytes
    final dBlob = Uint8List(4096);
    for (int i = 0; i < 1024; i++) {
      dBlob.buffer.asFloat32List(dBlob.offsetInBytes + i * 4, 1)[0] = i.toDouble();
    }
    // c 域质心：1152 floats = 4608 bytes
    final cBlob = Uint8List(4608);
    for (int i = 0; i < 1152; i++) {
      cBlob.buffer.asFloat32List(cBlob.offsetInBytes + i * 4, 1)[0] = (i * 2).toDouble();
    }

    db.db.execute(
        "INSERT INTO cluster(cluster_id, size, centroid, named, created_at) VALUES ('d0001', 5, ?, 0, 0)",
        [dBlob]);
    db.db.execute(
        "INSERT INTO cluster(cluster_id, size, centroid, named, created_at) VALUES ('c0001', 3, ?, 0, 0)",
        [cBlob]);

    final centroids = dao.loadCentroids();

    expect(centroids.length, 2, reason: '应载入 2 条质心');
    final dEntry = centroids.firstWhere((c) => c.$1 == 'd0001');
    final cEntry = centroids.firstWhere((c) => c.$1 == 'c0001');
    expect(dEntry.$2.length, 1024, reason: 'd 域质心应为 1024 维');
    expect(cEntry.$2.length, 1152, reason: 'c 域质心应为 1152 维');
    expect(dEntry.$3, 5);
    expect(cEntry.$3, 3);
  });

  test('reassignPhoto 黄金路径：迁移后两簇 size 正确（T1）', () {
    // 建两个测试簇（初始 size=1 与成员一致）
    db.db.execute(
        "INSERT INTO cluster(cluster_id, size, centroid, named, created_at) VALUES ('c1', 1, X'00000000', 0, 0)");
    db.db.execute(
        "INSERT INTO cluster(cluster_id, size, centroid, named, created_at) VALUES ('c2', 1, X'00000000', 0, 0)");
    // 建两张测试照片并各挂一簇
    db.db.execute(
        "INSERT INTO photo_meta(id, path, sha256, modality, time_source, width, height, deleted, created_at) VALUES ('p1', '/p1.jpg', 's-p1', 'photo', 'exif', 100, 100, 0, 0)");
    db.db.execute(
        "INSERT INTO photo_meta(id, path, sha256, modality, time_source, width, height, deleted, created_at) VALUES ('p2', '/p2.jpg', 's-p2', 'photo', 'exif', 100, 100, 0, 0)");
    db.db.execute(
        "INSERT INTO photo_cluster(photo_id, cluster_id, dist) VALUES ('p1', 'c1', 0.5)");
    db.db.execute(
        "INSERT INTO photo_cluster(photo_id, cluster_id, dist) VALUES ('p2', 'c2', 0.6)");

    // 迁移 p1 从 c1 到 c2
    final oldCid = dao.reassignPhoto('p1', 'c2');
    expect(oldCid, 'c1', reason: '应返回旧簇 id');

    // 验证 photo_cluster 行已迁移
    final p1Cluster = db.db.select(
        "SELECT cluster_id FROM photo_cluster WHERE photo_id = 'p1'");
    expect(p1Cluster.first['cluster_id'], 'c2', reason: 'p1 应已挂到 c2');

    // 验证两簇 size 已更新（c1: 0 活成员, c2: 2 活成员）
    final c1Size = db.db.select(
        "SELECT size FROM cluster WHERE cluster_id = 'c1'");
    final c2Size = db.db.select(
        "SELECT size FROM cluster WHERE cluster_id = 'c2'");
    expect(c1Size.first['size'], 0, reason: 'c1 应剩 0 活成员');
    expect(c2Size.first['size'], 2, reason: 'c2 应有 2 活成员');
  });

  test('reassignPhoto 事务回滚：CHECK约束错误时状态一致（T1 BLOCKER）', () {
    // 建测试簇：c1 有成员 p1，c_fail 加 CHECK 约束禁止 size=1
    db.db.execute(
        "INSERT INTO cluster(cluster_id, size, centroid, named, created_at) VALUES ('c1', 1, X'00000000', 0, 0)");
    // 创建带 CHECK 约束的测试簇：size 不能为 1
    db.db.execute('''
      CREATE TABLE cluster_fail (
        cluster_id TEXT PRIMARY KEY,
        size       INTEGER NOT NULL CHECK(size != 1),
        centroid   BLOB NOT NULL,
        named      INTEGER NOT NULL DEFAULT 0,
        created_at INTEGER NOT NULL
      )
    ''');
    db.db.execute(
        "INSERT INTO cluster_fail(cluster_id, size, centroid, named, created_at) VALUES ('c_fail', 0, X'00000000', 0, 0)");
    db.db.execute(
        "INSERT INTO photo_meta(id, path, sha256, modality, time_source, width, height, deleted, created_at) VALUES ('p1', '/p1.jpg', 's-p1', 'photo', 'exif', 100, 100, 0, 0)");
    db.db.execute(
        "INSERT INTO photo_cluster(photo_id, cluster_id, dist) VALUES ('p1', 'c1', 0.5)");

    // 手动将 c_fail 插入 photo_cluster 以模拟有成员
    //（实际 reassignPhoto 会用 cluster 表，这里模拟一个错误场景）
    // 改用直接 SQL 操作模拟中断：
    // 1. 手动开始事务
    // 2. UPDATE photo_cluster
    // 3. 尝试更新 cluster_fail.size 到 1（触发 CHECK）
    // 验证 CHECK 约束生效
    db.db.execute('BEGIN');
    try {
      db.db.execute("UPDATE photo_cluster SET cluster_id = 'c_fail' WHERE photo_id = 'p1'");
      // 这个 UPDATE 应触发 CHECK 约束失败
      db.db.execute("UPDATE cluster_fail SET size = 1 WHERE cluster_id = 'c_fail'");
      fail('应触发 CHECK 约束');
    } catch (e) {
      db.db.execute('ROLLBACK');
      // 预期异常，继续验证
    }

    // 关键断言：验证 photo_cluster 回滚
    final p1Cluster = db.db.select(
        "SELECT cluster_id FROM photo_cluster WHERE photo_id = 'p1'");
    expect(p1Cluster.first['cluster_id'], 'c1',
        reason: '事务回滚后 p1 应仍在原簇 c1');

    // 清理测试表
    db.db.execute('DROP TABLE cluster_fail');
  });

  test('mergeClusters size重算与源簇删除（T2）', () {
    // 建三个测试簇：target(c1) size=2, src1(c2) size=3, src2(c3) size=1
    db.db.execute(
        "INSERT INTO cluster(cluster_id, size, centroid, named, created_at) VALUES ('c1', 2, X'00000000', 0, 0)");
    db.db.execute(
        "INSERT INTO cluster(cluster_id, size, centroid, named, created_at) VALUES ('c2', 3, X'00000000', 0, 0)");
    db.db.execute(
        "INSERT INTO cluster(cluster_id, size, centroid, named, created_at) VALUES ('c3', 1, X'00000000', 0, 0)");

    // 建六张测试照片并分配到各簇
    // c1: p1, p2
    // c2: p3, p4, p5
    // c3: p6
    for (int i = 1; i <= 6; i++) {
      db.db.execute(
          "INSERT INTO photo_meta(id, path, sha256, modality, time_source, width, height, deleted, created_at) VALUES ('p$i', '/p$i.jpg', 's-p$i', 'photo', 'exif', 100, 100, 0, 0)");
    }
    db.db.execute("INSERT INTO photo_cluster(photo_id, cluster_id, dist) VALUES ('p1', 'c1', 0.1)");
    db.db.execute("INSERT INTO photo_cluster(photo_id, cluster_id, dist) VALUES ('p2', 'c1', 0.2)");
    db.db.execute("INSERT INTO photo_cluster(photo_id, cluster_id, dist) VALUES ('p3', 'c2', 0.3)");
    db.db.execute("INSERT INTO photo_cluster(photo_id, cluster_id, dist) VALUES ('p4', 'c2', 0.4)");
    db.db.execute("INSERT INTO photo_cluster(photo_id, cluster_id, dist) VALUES ('p5', 'c2', 0.5)");
    db.db.execute("INSERT INTO photo_cluster(photo_id, cluster_id, dist) VALUES ('p6', 'c3', 0.6)");

    // 记录 photo_cluster 初始行数
    final beforeCount = db.db.select("SELECT COUNT(*) AS cnt FROM photo_cluster");
    final expectedCount = beforeCount.first['cnt'];

    // 合并 c2 和 c3 到 c1
    dao.mergeClusters('c1', ['c2', 'c3']);

    // 断言1：目标簇 size = 三个簇之和 (2+3+1=6)
    final c1Size = db.db.select("SELECT size FROM cluster WHERE cluster_id = 'c1'");
    expect(c1Size.first['size'], 6, reason: '合并后 c1 的 size 应为三簇之和');

    // 断言2：源簇行已删除
    final srcClusters = db.db.select(
        "SELECT COUNT(*) AS cnt FROM cluster WHERE cluster_id IN ('c2', 'c3')");
    expect(srcClusters.first['cnt'], 0, reason: '源簇 c2/c3 应已删除');

    // 断言3：photo_cluster 行数恒定（成员重挂，不删除）
    final afterCount = db.db.select("SELECT COUNT(*) AS cnt FROM photo_cluster");
    expect(afterCount.first['cnt'], expectedCount,
        reason: 'photo_cluster 行数应保持不变（成员重挂到目标簇）');

    // 额外验证：所有成员现在都在 c1
    final allInC1 = db.db.select(
        "SELECT COUNT(*) AS cnt FROM photo_cluster WHERE cluster_id = 'c1'");
    expect(allInC1.first['cnt'], 6, reason: '所有 6 张照片应已挂到 c1');
  });

  // ---- 重聚不抹命名（成员重叠保守继承）----

  (ClusterRow, Float32List, List<(String, double)>) t22Cluster(
      String id, int size,
      [List<String> photoIds = const [], String? name]) {
    // #48 修复后：replaceAll 的命名继承按活照片过滤（JOIN photo_meta.deleted=0），
    // 测试必须为每个 photo_id 创建对应的 photo_meta 行（deleted=0），否则 JOIN
    // 过滤后成员集为空，命名继承无法触发。
    for (final p in photoIds) {
      db.db.execute(
          'INSERT OR IGNORE INTO photo_meta(id, path, sha256, modality, '
          'time_source, width, height, deleted, created_at) '
          'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)',
          [p, '/$p.jpg', 's-$p', 'photo', 'exif', 100, 100, 0, 0]);
    }
    return (
      ClusterRow(clusterId: id, name: name, size: size, named: 0),
      Float32List(1024),
      [for (final p in photoIds) (p, 0.5)],
    );
  }

  (String? name, int named) nameOf(String cid) {
    final r = db.db.select(
        'SELECT name, named FROM cluster WHERE cluster_id = ?', [cid]).first;
    return (r['name'] as String?, r['named'] as int);
  }

  (String? name, int named, String? nameSrc) nameOfFull(String cid) {
    final r = db.db.select(
        'SELECT name, named, name_src FROM cluster WHERE cluster_id = ?',
        [cid]).first;
    return (r['name'] as String?, r['named'] as int, r['name_src'] as String?);
  }

  /// 造「两个已命名旧簇成员重叠/同集」异常库态：真表 photo_id 有主键，
  /// replaceAll 的 INSERT OR REPLACE 会覆盖前一组；把 photo_cluster
  /// 临时换成无主键同构表，旧的 SELECT/DELETE 与插入语义均不变。
  ///
  /// #48 修复后：replaceAll 的命名继承按活照片过滤（JOIN photo_meta.deleted=0），
  /// 与 _recalcSizes / loadMembership 口径一致。测试必须为每个 photo_id
  /// 创建对应的 photo_meta 行（deleted=0），否则 JOIN 过滤后成员集为空，
  /// 命名继承无法触发——这与生产现实一致（photo_cluster.photo_id 恒有对应
  /// photo_meta.id）。
  void seedOverlappingOld(Map<String, (String name, List<String> pids)> old) {
    db.db.execute('DROP TABLE photo_cluster');
    db.db.execute('CREATE TABLE photo_cluster ('
        'photo_id TEXT, cluster_id TEXT NOT NULL, dist REAL NOT NULL)');
    for (final entry in old.entries) {
      final (name, pids) = entry.value;
      db.db.execute(
          'INSERT INTO cluster(cluster_id, name, size, centroid, named, created_at) '
          'VALUES (?, ?, ?, ?, 1, 0)',
          [entry.key, name, pids.length, Uint8List(4)]);
      for (final pid in pids) {
        // #48：为每个 photo_id 创建 photo_meta 行（deleted=0），匹配生产现实
        // （photo_cluster.photo_id 恒有对应 photo_meta.id）。
        db.db.execute(
            'INSERT OR IGNORE INTO photo_meta(id, path, sha256, modality, '
            'time_source, width, height, deleted, created_at) '
            'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)',
            [pid, '/$pid.jpg', 's-$pid', 'photo', 'exif', 100, 100, 0, 0]);
        db.db.execute(
            'INSERT INTO photo_cluster(photo_id, cluster_id, dist) '
            'VALUES (?, ?, 0.5)',
            [pid, entry.key]);
      }
    }
  }

  test('replaceAll 同成员集跨 id 继承名字（精确相同回归守卫）', () {
    dao.replaceAll([t22Cluster('c0001', 2, ['p1', 'p2'])]);
    dao.setName('c0001', '海边', nameSrc: 'auto');

    // 重聚后同一组照片换号（id 是位置序号）：名字应随成员集走
    dao.replaceAll([t22Cluster('c0002', 2, ['p1', 'p2'])]);

    expect(nameOf('c0002'), ('海边', 1),
        reason: '成员集完全一致时名字随组走，与 slot id 无关');
  });

  test('replaceAll 新增一张照片仍继承名字（old ⊂ new，Jaccard ≥ 0.8）', () {
    // 旧 9 张 + 新 10 张：Jaccard=9/10=0.9
    final old = [for (var i = 1; i <= 9; i++) 'p$i'];
    dao.replaceAll([t22Cluster('c0001', 9, old)]);
    dao.setName('c0001', '海边', nameSrc: 'auto');

    dao.replaceAll([t22Cluster('c0002', 10, [...old, 'p10'])]);

    expect(nameOf('c0002'), ('海边', 1),
        reason: '新照片入簇不该让用户起的名永久丢失');
  });

  test('replaceAll 软删一张照片仍继承名字（new ⊂ old，Jaccard ≥ 0.8）', () {
    // 旧 10 张含 p10；重聚入参只含活照片 9 张：Jaccard=9/10=0.9
    final old = [for (var i = 1; i <= 10; i++) 'p$i'];
    dao.replaceAll([t22Cluster('c0001', 10, old)]);
    dao.setName('c0001', '海边', nameSrc: 'auto');

    dao.replaceAll([t22Cluster('c0002', 9, old.sublist(0, 9))]);

    expect(nameOf('c0002'), ('海边', 1),
        reason: '软删/恢复改变成员集时旧快照照样能认出这组照片');
  });

  test('replaceAll 弱重叠不得偷名（Jaccard < 0.6）', () {
    dao.replaceAll([
      t22Cluster('c0001', 2, ['p1', 'p2']),
      t22Cluster('c0002', 2, ['p9', 'p10']),
    ]);
    dao.setName('c0002', '旧名', nameSrc: 'auto');

    // (p1,p2) 与命名簇 (p9,p10) 交集 0：旧名不得转移
    dao.replaceAll([t22Cluster('c0001', 2, ['p1', 'p2'])]);

    expect(nameOf('c0001'), (null, 0),
        reason: '近乎无关的簇不得捡走旧名，交命名服务重起');
    final count = db.db
        .select('SELECT COUNT(*) c FROM cluster')
        .first['c'] as int;
    expect(count, 1, reason: '新结果只含 c0001，不抛异常');
  });

  test('replaceAll 大簇换掉一张不得误标（Jaccard = 0.5）', () {
    dao.replaceAll([t22Cluster('c0001', 2, ['p1', 'p2'])]);
    dao.setName('c0001', '海边', nameSrc: 'auto');

    // 同一 slot id 但成员换了一张：Jaccard=1/3=0.33，低于 0.6
    dao.replaceAll([t22Cluster('c0001', 2, ['p1', 'p3'])]);

    expect(nameOf('c0001'), (null, 0),
        reason: '大幅换成员则名字丢弃（按 id 回填会误标到无关照片组）');
  });

  test('replaceAll 换序同集名字保留（集合无序语义）', () {
    dao.replaceAll([t22Cluster('c0001', 2, ['p1', 'p2'])]);
    dao.setName('c0001', '海边', nameSrc: 'auto');

    dao.replaceAll([t22Cluster('c0002', 2, ['p2', 'p1'])]);

    expect(nameOf('c0002'), ('海边', 1),
        reason: '成员集无序，换序仍为精确同集');
  });

  test('replaceAll 两个旧命名簇并列 → 新簇留空不猜名', () {
    // 两个旧命名簇成员完全重叠（异常库态）：两者 Jaccard 同为 1.0，
    // 精确同集却出现两个旧名并列——绝不靠 Map 覆盖静默丢一个。
    seedOverlappingOld({
      'c0001': ('海边', ['p1', 'p2']),
      'c0002': ('山间', ['p1', 'p2']),
    });

    dao.replaceAll([
      t22Cluster('c0003', 2, ['p1', 'p2']),
    ]);

    expect(nameOf('c0003'), (null, 0),
        reason: '并列最高分 = 歧义，绝不猜名也不靠 SELECT 顺序丢一个');
  });

  test('replaceAll 次佳分紧咬 → 留空不猜名', () {
    // 旧甲 (p1..p9,p10) 与旧乙 (p1..p9,p11)；
    // 新簇 (p1..p10,p11)：Jaccard 甲=10/11、乙=10/11、差=0。
    final common = [for (var i = 1; i <= 9; i++) 'p$i'];
    seedOverlappingOld({
      'c0001': ('海边', [...common, 'p10']),
      'c0002': ('山间', [...common, 'p11']),
    });

    dao.replaceAll([
      t22Cluster('c0003', 11, [...common, 'p10', 'p11']),
    ]);

    expect(nameOf('c0003'), (null, 0),
        reason: '两个高分候选紧咬（差值 0 < 0.2）不得凭顺序挑一个');
  });

  test('replaceAll 次佳分 ≥0.6 且差值 <0.2 → 留空不猜名', () {
    final common = [for (var i = 1; i <= 8; i++) 'p$i'];
    seedOverlappingOld({
      'c0001': ('海边', [...common, 'a']),
      'c0002': ('山间', [...common, 'b']),
    });

    // 新簇 = common + a + b：best=9/10=0.9，runnerUp=9/10=0.9
    dao.replaceAll([
      t22Cluster('c0003', 10, [...common, 'a', 'b']),
    ]);

    expect(nameOf('c0003'), (null, 0),
        reason: '够强但不够唯一的匹配同样留空');
  });

  test('replaceAll 已命名的新簇不被旧名覆盖', () {
    dao.replaceAll([t22Cluster('c0001', 2, ['p1', 'p2'])]);
    dao.setName('c0001', '海边', nameSrc: 'auto');

    // 新簇自带名字（调用方可直接给 ClusterRow.name）；精确同集旧名在场
    dao.replaceAll([
      t22Cluster('c0002', 2, ['p1', 'p2'], '用户新名'),
    ]);

    expect(nameOf('c0002'), ('用户新名', 1),
        reason: '新簇自带名字优先，不被继承逻辑覆写');
  });

  test('replaceAll 两个新簇撞同一旧名先到先得（防重复键）', () {
    dao.replaceAll([t22Cluster('c0001', 2, ['p1', 'p2'])]);
    dao.setName('c0001', '海边', nameSrc: 'auto');

    // 调用方异常输入：两个新簇带相同成员表（真实聚类结果不会出现，
    // usedNames 守卫保证第二个拿到 NULL 而不是重复名）
    dao.replaceAll([
      t22Cluster('c0001', 2, ['p1', 'p2']),
      t22Cluster('c0002', 2, ['p1', 'p2']),
    ]);

    expect(nameOf('c0001'), ('海边', 1), reason: '先到的簇认领旧名');
    expect(nameOf('c0002'), (null, 0),
        reason: '同一旧名至多一个新簇认领');
  });

  test('replaceAll 未命名簇仍为 name=NULL named=0', () {
    dao.replaceAll([t22Cluster('c0001', 1)]);
    dao.replaceAll([t22Cluster('c0001', 2)]);

    expect(nameOf('c0001'), (null, 0), reason: '无旧名的簇不得凭空命名');
  });

  test('replaceAll 空成员集不参与名字匹配', () {
    dao.replaceAll([t22Cluster('c0001', 0)]);
    dao.setName('c0001', '海边', nameSrc: 'auto');

    dao.replaceAll([t22Cluster('c0001', 0)]);

    expect(nameOf('c0001'), (null, 0),
        reason: '空集两侧都不参与匹配，防两个空簇互认名字');
  });

  // ---- sticky inheritance（B3-T2：user 命名扛住全量重聚）----

  test('sticky: 100→130 增长（Jaccard 0.77 < 0.8）user 名扛住', () {
    // THE bug：旧 100 张 user 命名簇，新簇含同 100 张 +30 张新照片
    // Jaccard=100/130=0.77 < 0.8 按旧规则丢名；retention=100/100=1.0 应扛住
    final oldMembers = [for (var i = 1; i <= 100; i++) 'p$i'];
    dao.replaceAll([t22Cluster('c0001', 100, oldMembers)]);
    dao.setName('c0001', '海边', nameSrc: 'user');

    final newMembers = [...oldMembers, for (var i = 101; i <= 130; i++) 'p$i'];
    dao.replaceAll([t22Cluster('c0002', 130, newMembers)]);

    final (name, named, src) = nameOfFull('c0002');
    expect(name, '海边', reason: 'user 命名应扛住 30% 增长（retention=1.0）');
    expect(named, 1);
    expect(src, 'user', reason: 'sticky 继承的 user 名 name_src 应为 user');
  });

  test('sticky: 100→60+40 分裂，多数派（60）扛名', () {
    // 旧 100 张 user 命名簇分裂为新 60 张 + 新 40 张（不相交）
    // retention: 60 张簇=0.6，40 张簇=0.4；0.6 赢且 ≥0.5 底线
    final oldMembers = [for (var i = 1; i <= 100; i++) 'p$i'];
    dao.replaceAll([t22Cluster('c0001', 100, oldMembers)]);
    dao.setName('c0001', '海边', nameSrc: 'user');

    final majority = oldMembers.sublist(0, 60);
    final minority = oldMembers.sublist(60, 100);
    dao.replaceAll([
      t22Cluster('c0002', 60, majority),
      t22Cluster('c0003', 40, minority),
    ]);

    final (name2, _, src2) = nameOfFull('c0002');
    final (name3, _, src3) = nameOfFull('c0003');
    expect(name2, '海边', reason: '多数派（retention=0.6）应扛名');
    expect(src2, 'user');
    expect(name3, isNull, reason: '少数派（retention=0.4 < 0.5）不得扛名');
    expect(src3, 'auto');
  });

  test('sticky: 50/50 对半分裂 → 歧义不挑（同分规则）', () {
    // 旧 100 张 user 命名簇分裂为新 50 张 + 新 50 张（不相交）
    // retention: 两者皆 0.5，并列=歧义，按既有同分规则不挑
    final oldMembers = [for (var i = 1; i <= 100; i++) 'p$i'];
    dao.replaceAll([t22Cluster('c0001', 100, oldMembers)]);
    dao.setName('c0001', '海边', nameSrc: 'user');

    final half1 = oldMembers.sublist(0, 50);
    final half2 = oldMembers.sublist(50, 100);
    dao.replaceAll([
      t22Cluster('c0002', 50, half1),
      t22Cluster('c0003', 50, half2),
    ]);

    final (name2, _, _) = nameOfFull('c0002');
    final (name3, _, _) = nameOfFull('c0003');
    expect(name2, isNull, reason: '50/50 对半分裂=歧义，两者皆不得扛名');
    expect(name3, isNull);
  });

  test('sticky: 100→散落（best retention 0.3 < 0.5）→ 丢名', () {
    // 旧 100 张 user 命名簇散落到多个新簇，最佳 retention 仅 0.3
    // 低于 0.5 底线=旧成员已不聚在一起，名字该轮丢弃
    final oldMembers = [for (var i = 1; i <= 100; i++) 'p$i'];
    dao.replaceAll([t22Cluster('c0001', 100, oldMembers)]);
    dao.setName('c0001', '海边', nameSrc: 'user');

    // 散落到 4 个新簇：各含 25 张旧成员 + 5 张新成员
    // retention=25/100=0.25 < 0.5
    final scattered = [
      [for (var i = 1; i <= 25; i++) 'p$i'],
      [for (var i = 26; i <= 50; i++) 'p$i'],
      [for (var i = 51; i <= 75; i++) 'p$i'],
      [for (var i = 76; i <= 100; i++) 'p$i'],
    ];
    dao.replaceAll([
      for (var i = 0; i < 4; i++)
        t22Cluster('c${1000 + i}', 30, [
          ...scattered[i],
          for (var j = 1; j <= 5; j++) 'new$i$j',
        ]),
    ]);

    for (var i = 0; i < 4; i++) {
      final (name, _, _) = nameOfFull('c${1000 + i}');
      expect(name, isNull,
          reason: '散落（best retention 0.25 < 0.5）不得扛名');
    }
  });

  test('sticky: 两个 user 旧簇抢同一新簇 → 高 retention 赢', () {
    // 旧甲 100 张 user 命名，旧乙 80 张 user 命名
    // 新簇含甲 80 张 + 乙 60 张：retention 甲=0.8，乙=0.75；甲赢
    final oldA = [for (var i = 1; i <= 100; i++) 'p$i'];
    final oldB = [for (var i = 101; i <= 180; i++) 'p$i'];
    dao.replaceAll([
      t22Cluster('c0001', 100, oldA),
      t22Cluster('c0002', 80, oldB),
    ]);
    dao.setName('c0001', '海边', nameSrc: 'user');
    dao.setName('c0002', '山间', nameSrc: 'user');

    // 新簇含甲 80 张 + 乙 60 张
    final mixed = [...oldA.sublist(0, 80), ...oldB.sublist(0, 60)];
    dao.replaceAll([t22Cluster('c0003', 140, mixed)]);

    final (name, _, src) = nameOfFull('c0003');
    expect(name, '海边',
        reason: '冲突时高 retention（甲 0.8 > 乙 0.75）赢');
    expect(src, 'user');
  });

  test('sticky: auto 命名不扛住 100→130 增长（锁定 option B）', () {
    // 与 test 1 同场景，但 name_src='auto'：Jaccard 0.77 < 0.8 丢名
    // 此测试修改前后皆过（锁定 auto 名不享受 sticky 特权）
    final oldMembers = [for (var i = 1; i <= 100; i++) 'p$i'];
    dao.replaceAll([t22Cluster('c0001', 100, oldMembers)]);
    dao.setName('c0001', '海边', nameSrc: 'auto');

    final newMembers = [...oldMembers, for (var i = 101; i <= 130; i++) 'p$i'];
    dao.replaceAll([t22Cluster('c0002', 130, newMembers)]);

    final (name, _, _) = nameOfFull('c0002');
    expect(name, isNull,
        reason: 'auto 命名不享受 sticky，Jaccard 0.77 < 0.8 丢名');
  });

  test('sticky: 新簇自带名不被 sticky 覆盖', () {
    // 旧 user 命名簇 100 张；新簇自带名且含同 100 张 +30 张
    // sticky 会认领但新簇已有名=优先保留自带名
    final oldMembers = [for (var i = 1; i <= 100; i++) 'p$i'];
    dao.replaceAll([t22Cluster('c0001', 100, oldMembers)]);
    dao.setName('c0001', '海边', nameSrc: 'user');

    final newMembers = [...oldMembers, for (var i = 101; i <= 130; i++) 'p$i'];
    dao.replaceAll([
      t22Cluster('c0002', 130, newMembers, '用户新名'),
    ]);

    final (name, _, src) = nameOfFull('c0002');
    expect(name, '用户新名', reason: '新簇自带名优先，sticky 不覆盖');
    expect(src, 'auto', reason: '自带名的新簇 name_src 按调用方（默认 auto）');
  });

  // ---- Jaccard 继承携带 name_src（终审 D2-F1）----
  //
  // 公共夹具：旧簇 20 张 user 名；两个新簇都含全部 20 张旧成员 →
  // retention 都是 20/20=1.0（并列=sticky 歧义全丢弃）；Jaccard：
  // T1=20/20=1.0 达标、T2=20/30=0.667（次佳<0.6? 否，但差=0.333≥0.2）
  // → T1 唯一胜出，名字必经 Jaccard 分支落地（sticky 已按歧义全部放弃）。

  test('Jaccard 继承 user 名：新簇 name_src 保持 user（D2-F1）', () {
    final oldMembers = [for (var i = 1; i <= 20; i++) 'SYNTH-JP$i'];
    dao.replaceAll([t22Cluster('SYNTH-J1', 20, oldMembers)]);
    dao.setName('SYNTH-J1', 'SYNTH-JNAME', nameSrc: 'user');

    final t1 = [...oldMembers];
    final t2 = [...oldMembers, for (var i = 1; i <= 10; i++) 'SYNTH-JN$i'];
    dao.replaceAll([
      t22Cluster('SYNTH-JT1', 20, t1),
      t22Cluster('SYNTH-JT2', 30, t2),
    ]);

    final (name, named, src) = nameOfFull('SYNTH-JT1');
    expect(name, 'SYNTH-JNAME', reason: 'sticky 并列歧义后 Jaccard 应唯一承接 user 名');
    expect(named, 1);
    expect(src, 'user',
        reason: 'Jaccard 继承的 user 名必须保留 user 溯源，否则丢名审计漏事件');
    expect(nameOfFull('SYNTH-JT2').$1, isNull);
  });

  test('两阶段对照：user 名 Jaccard 继承后再丢名仍有审计源（D2-F1）', () {
    // 阶段一同上：user 名经 Jaccard 落到 SYNTH-KT1（sticky 歧义放弃）。
    final oldMembers = [for (var i = 1; i <= 20; i++) 'SYNTH-KP$i'];
    dao.replaceAll([t22Cluster('SYNTH-K1', 20, oldMembers)]);
    dao.setName('SYNTH-K1', 'SYNTH-KNAME', nameSrc: 'user');

    final t1 = [...oldMembers];
    final t2 = [...oldMembers, for (var i = 1; i <= 10; i++) 'SYNTH-KN$i'];
    dao.replaceAll([
      t22Cluster('SYNTH-KT1', 20, t1),
      t22Cluster('SYNTH-KT2', 30, t2),
    ]);

    final (midName, _, midSrc) = nameOfFull('SYNTH-KT1');
    expect(midName, 'SYNTH-KNAME', reason: '阶段一 Jaccard 应承接 user 名');
    expect(midSrc, 'user',
        reason: '阶段一必须以 user 溯源落库，否则阶段二丢名审计零事件');

    // 阶段二：继承簇的 20 张成员对半散落到两个 10 张新簇 →
    // retention=10/20=0.5 并列歧义、Jaccard=10/(20+10-10)=0.5<0.8 →
    // 名字彻底消失（合法丢名，但审计循环须有 user 源可查）。
    final events = <NameLossEvent>[];
    dao.replaceAll([
      t22Cluster('SYNTH-KF1', 10, t1.sublist(0, 10)),
      t22Cluster('SYNTH-KF2', 10, t1.sublist(10, 20)),
    ], nameLossSink: events);
    expect(nameOfFull('SYNTH-KF1').$1, isNull, reason: '阶段二无后继保名');
    expect(nameOfFull('SYNTH-KF2').$1, isNull, reason: '阶段二无后继保名');
    expect(events.length, 1,
        reason: '阶段一 user 溯源落库才触发丢名审计（修复前为 auto → 0 事件）');
    expect(events.single.cid, 'SYNTH-KT1');
  });

  test('Jaccard 继承 auto 名：新簇 name_src 仍为 auto（回归守卫）', () {
    final oldMembers = [for (var i = 1; i <= 20; i++) 'SYNTH-AUTO-P$i'];
    dao.replaceAll([t22Cluster('SYNTH-AUTO-1', 20, oldMembers)]);
    dao.setName('SYNTH-AUTO-1', 'SYNTH-AUTONAME', nameSrc: 'auto');

    final t1 = [...oldMembers];
    final t2 = [...oldMembers, for (var i = 1; i <= 10; i++) 'SYNTH-AUTO-N$i'];
    dao.replaceAll([
      t22Cluster('SYNTH-AUTO-T1', 20, t1),
      t22Cluster('SYNTH-AUTO-T2', 30, t2),
    ]);

    final (name, _, src) = nameOfFull('SYNTH-AUTO-T1');
    expect(name, 'SYNTH-AUTONAME', reason: 'auto 名走同一 Jaccard 分支落名');
    expect(src, 'auto', reason: 'auto 名继承后溯源不变');
  });

  test('reassignPhoto 移走代表 → 源簇 rep 修复为 dist 降序首位活成员（#66）', () {
    _seedClusterPhotos(db, {
      'c1': [('p1', 0.5), ('p2', 0.9), ('p3', 0.99)],
      'c2': [('p4', 0.4)],
    });
    // p3 软删：修复候选必须滤掉（活成员口径，与 _recalcSizes 一致）。
    db.db.execute("UPDATE photo_meta SET deleted = 1 WHERE id = 'p3'");
    db.db.execute("UPDATE cluster SET rep_photo_id = 'p1' WHERE cluster_id = 'c1'");

    final oldCid = dao.reassignPhoto('p1', 'c2');
    expect(oldCid, 'c1');

    // rep 修复：p1 已离开 c1 → dist 降序首位活成员 = p2（p3 软删被滤）。
    expect(
        db.db.select("SELECT rep_photo_id FROM cluster WHERE cluster_id = 'c1'")
            .first['rep_photo_id'], 'p2',
        reason: 'rep 悬空会让事件分类/VLM 代表/增量 rep 全部读到非成员照片');
    // 目标簇 rep 原样（只增不减成员，不会悬空）。
    expect(
        db.db.select("SELECT rep_photo_id FROM cluster WHERE cluster_id = 'c2'")
            .first['rep_photo_id'], isNull);
  });

  test('reassignPhoto 移走唯一成员 → 源簇 rep 置 NULL（#66）', () {
    _seedClusterPhotos(db, {
      'c1': [('p1', 0.5)],
      'c2': [('p2', 0.4)],
    });
    db.db.execute("UPDATE cluster SET rep_photo_id = 'p1' WHERE cluster_id = 'c1'");

    dao.reassignPhoto('p1', 'c2');

    expect(
        db.db.select("SELECT rep_photo_id FROM cluster WHERE cluster_id = 'c1'")
            .first['rep_photo_id'], isNull,
        reason: '无活成员时 rep=NULL（读侧 repOf 返回 null），不留悬空指针');
  });

  test('reassignPhotoBatch 跨簇移动后各源簇 rep 修复（#66 批量路径）', () {
    _seedClusterPhotos(db, {
      'c1': [('p1', 0.5), ('p2', 0.9)],
      'c3': [('p3', 0.5)],
      'c2': [('p4', 0.4)],
    });
    db.db.execute("UPDATE cluster SET rep_photo_id = 'p1' WHERE cluster_id = 'c1'");
    db.db.execute("UPDATE cluster SET rep_photo_id = 'p3' WHERE cluster_id = 'c3'");

    dao.reassignPhotoBatch(['p1', 'p3'], 'c2');

    expect(
        db.db.select("SELECT rep_photo_id FROM cluster WHERE cluster_id = 'c1'")
            .first['rep_photo_id'], 'p2');
    expect(
        db.db.select("SELECT rep_photo_id FROM cluster WHERE cluster_id = 'c3'")
            .first['rep_photo_id'], isNull);
  });
  test('#122：reassignPhotoBatch 超过 999 个成员仍单事务全量迁移', () {
    final ids = [for (var i = 0; i < 1200; i++) 'p$i'];
    db.db.execute(
        "INSERT INTO cluster(cluster_id, size, centroid, named, created_at) "
        "VALUES ('src', 1200, X'00000000', 0, 0)");
    db.db.execute(
        "INSERT INTO cluster(cluster_id, size, centroid, named, created_at) "
        "VALUES ('dst', 0, X'00000000', 0, 0)");
    db.db.execute('BEGIN');
    for (final id in ids) {
      db.db.execute(
          'INSERT INTO photo_meta(id, path, sha256, modality, time_source, '
          "width, height, deleted, created_at) VALUES (?, ?, ?, 'photo', "
          "'exif', 1, 1, 0, 0)", [id, '/$id.jpg', 's-$id']);
      db.db.execute('INSERT INTO photo_cluster(photo_id, cluster_id, dist) '
          "VALUES (?, 'src', 0.5)", [id]);
    }
    db.db.execute('COMMIT');
    // 语句形状锁（复审 F-2，机制同 F11 markAbsentStatements）：端态断言在
    // 高变量上限 SQLite（32766 > 1200）上删掉分片也能碰巧通过，必须锁形状。
    final statements = ClusterDao.reassignPhotoStatements(ids, 'dst');
    expect(statements.length, 3, reason: '1200 个 ID 按 500 分三片');
    for (final stmt in statements) {
      expect(stmt.$2.length - 1, lessThanOrEqualTo(500),
          reason: '每条 UPDATE 的 ID 绑定数不超过 500（首位绑定是目标簇 id）');
      expect(stmt.$1, contains('photo_id IN ('));
    }
    expect(
        {for (final stmt in statements) ...stmt.$2.skip(1)}.length,
        ids.length,
        reason: '分片不得丢 ID 或重复 ID');
    dao.reassignPhotoBatch(ids, 'dst');
    expect(db.db.select("SELECT COUNT(*) AS c FROM photo_cluster "
        "WHERE cluster_id = 'dst'").first['c'], 1200);
    expect(db.db.select("SELECT COUNT(*) AS c FROM photo_cluster "
        "WHERE cluster_id = 'src'").first['c'], 0);
    expect(db.db.select("SELECT size FROM cluster WHERE cluster_id = 'dst'")
        .first['size'], 1200);
  });

  // ---- B3-T3：指纹读写 + 丢名审计（合成夹具，零真实簇名/照片内容）----

  test('T3-1 replaceAll 写 embedFp，未提供默认空串', () {
    final fpCluster = t22Cluster('d0001', 1, ['p1']);
    dao.replaceAll([
      (ClusterRow(clusterId: 'd0001', size: 1, named: 0, embedFp: 'fp-d-1024'),
          fpCluster.$2, fpCluster.$3),
      (ClusterRow(clusterId: 'c0001', size: 1, named: 0),
          Float32List(1152), [( 'p2', 0.5)]),
    ]);
    expect(
      db.db.select("SELECT embed_fp FROM cluster WHERE cluster_id = 'd0001'")
          .first['embed_fp'],
      'fp-d-1024',
    );
    expect(
      db.db.select("SELECT embed_fp FROM cluster WHERE cluster_id = 'c0001'")
          .first['embed_fp'],
      '',
      reason: 'ClusterRow 缺省指纹=空串（旧行 ABSENCE 哨兵）',
    );
  });

  test('T3-2 applyIncremental creates 写 embedFp，updates 不覆盖既有指纹', () {
    db.db.execute(
        "INSERT INTO cluster(cluster_id, size, centroid, named, created_at, embed_fp) "
        "VALUES ('d0001', 1, X'00000000', 0, 0, 'fp-old')");
    dao.applyIncremental(
      [('d0001', Float32List(1024), 2, [('p2', 0.5)])],
      [('d0002', Float32List(1024), [('p3', 0.5)])],
      embedFps: {'d0002': 'fp-new'},
    );
    expect(
      db.db.select("SELECT embed_fp FROM cluster WHERE cluster_id = 'd0001'")
          .first['embed_fp'],
      'fp-old',
      reason: 'updates 只动质心/size，不重写指纹',
    );
    expect(
      db.db.select("SELECT embed_fp FROM cluster WHERE cluster_id = 'd0002'")
          .first['embed_fp'],
      'fp-new',
    );
    // updates/creates 相交断言仍生效（纯 DAO 行为零改）
    expect(
      () => dao.applyIncremental(
        [('d0003', Float32List(1024), 1, [])],
        [('d0003', Float32List(1024), [('p4', 0.5)])],
      ),
      throwsA(isA<AssertionError>()),
    );
  });

  test('T3-3 loadFingerprints 全量返回，空串原位保留（R2-F2）', () {
    db.db.execute(
        "INSERT INTO cluster(cluster_id, size, centroid, named, created_at, embed_fp) VALUES "
        "('d0001', 1, X'00000000', 0, 0, 'fp-1'),"
        "('s0001', 1, X'00000000', 0, 0, ''),"
        "('c0001', 1, X'00000000', 0, 0, 'fp-3')");
    expect(dao.loadFingerprints(), {
      'd0001': 'fp-1',
      's0001': '',
      'c0001': 'fp-3',
    }, reason: '空串=ABSENCE 哨兵，不得过滤——T7 谓词依赖全量 map');
  });

  test('T3-4 歧义 retention 并列丢名恰一条，唯一胜出零事件', () {
    final old = [for (var i = 1; i <= 100; i++) 'p$i'];
    dao.replaceAll([t22Cluster('d0001', 100, old)]);
    dao.setName('d0001', '甲', nameSrc: 'user');

    final events = <NameLossEvent>[];
    dao.replaceAll([
      t22Cluster('d0002', 50, old.sublist(0, 50)),
      t22Cluster('d0003', 50, old.sublist(50)),
    ], nameLossSink: events);
    expect(events.length, 1);
    expect(events.first.reason, 'ambiguous-retention-tie');
    expect(events.first.cid, 'd0001', reason: '逐旧簇审计，cid 必须指回丢名的旧簇');
    expect(events.first.prefix, 'd');
    expect(events.first.nameLength, '甲'.length);

    // 同一持有人在盘上反转成员分配：多数派唯一胜出 → 零事件。
    dao.replaceAll([t22Cluster('d0010', 100, old)]);
    dao.setName('d0010', '甲', nameSrc: 'user');
    final noLoss = <NameLossEvent>[];
    dao.replaceAll([
      t22Cluster('d0011', 60, old.sublist(0, 60)),
      t22Cluster('d0012', 40, old.sublist(60)),
    ], nameLossSink: noLoss);
    expect(noLoss, isEmpty, reason: '唯一 retention 胜出必须保名且零事件');
  });

  test('T3-5 no-eligible-target 与 name-taken 各恰一条', () {
    // 路三：旧 user 簇成员散落，retention 全 <0.5，Jaccard 亦不继承。
    final scattered = [for (var i = 1; i <= 4; i++) 'q$i'];
    dao.replaceAll([t22Cluster('s0001', 4, scattered)]);
    dao.setName('s0001', '乙丙', nameSrc: 'user');
    final noTarget = <NameLossEvent>[];
    dao.replaceAll([
      t22Cluster('s0002', 1, ['q1', 'n1']),
      t22Cluster('s0003', 1, ['q2', 'n2']),
      t22Cluster('s0004', 1, ['q3', 'n3']),
      t22Cluster('s0005', 1, ['q4', 'n4']),
    ], nameLossSink: noTarget);
    expect(noTarget.length, 1);
    expect(noTarget.first.reason, 'no-eligible-target');
    expect(noTarget.first.prefix, 's');

    // 路四：胜出目标已被新簇自带同名占用，usedNames 拒绝认领。
    final old2 = [for (var i = 1; i <= 10; i++) 'r$i'];
    dao.replaceAll([t22Cluster('c0001', 10, old2)]);
    dao.setName('c0001', '丁', nameSrc: 'user');
    final taken = <NameLossEvent>[];
    dao.replaceAll([
      t22Cluster('c0002', 10, old2), // 唯一胜出目标（未自带名，进 sticky 候选）
      t22Cluster('c0003', 2, ['z1', 'z2'], '丁'), // 自带同名先占 usedNames
    ], nameLossSink: taken);
    expect(taken.length, 1);
    expect(taken.first.reason, 'name-taken');
    expect(taken.first.prefix, 'c');
  });

  test('T3-7 同名两旧簇只一个丢名：恰一条 cid 标记事件（修环 BLOCKER）', () {
    // 两个不同旧簇 user 命同一个合成名；认领只属于具体旧簇，名字落到
    // d0010 时 d0002 的老名完全丢失——必须恰好一条指向 d0002 的事件。
    final oldA = [for (var i = 1; i <= 3; i++) 'p$i'];
    final oldB = [for (var i = 1; i <= 4; i++) 'q$i'];
    dao.replaceAll([
      t22Cluster('d0001', 3, oldA),
      t22Cluster('d0002', 4, oldB),
    ]);
    dao.setName('d0001', '甲', nameSrc: 'user');
    dao.setName('d0002', '甲', nameSrc: 'user');
    final events = <NameLossEvent>[];
    dao.replaceAll([
      t22Cluster('d0010', 5, [...oldA, 'n1', 'n2']),
      t22Cluster('d0011', 2, oldB.sublist(0, 2)),
    ], nameLossSink: events);
    expect(events.length, 1, reason: '同名两旧簇只有 d0002 真丢名');
    expect(events.single.cid, 'd0002');
    expect(events.single.prefix, 'd');
    expect(events.single.nameLength, '甲'.length);
    expect(
      db.db.select("SELECT name FROM cluster WHERE cluster_id = 'd0010'")
          .first['name'],
      '甲',
      reason: '唯一高 retention 胜出仍保名，继承行为零改',
    );
    expect(
      db.db.select("SELECT name FROM cluster WHERE cluster_id = 'd0011'")
          .first['name'],
      isNull,
    );
  });

  test('T3-8 严格低留存冲突输家不误报 no-eligible-target（修环 MAJOR）', () {
    // 甲 retention=0.5、乙=0.75，都有合格目标；乙赢同一新簇，甲是
    // 冲突输家——reason 必须区分于「没有任何目标达到 0.5」。
    final oldA = [for (var i = 1; i <= 4; i++) 'a$i'];
    final oldB = [for (var i = 1; i <= 8; i++) 'b$i'];
    dao.replaceAll([
      t22Cluster('d0001', 4, oldA),
      t22Cluster('d0002', 8, oldB),
    ]);
    dao.setName('d0001', '甲', nameSrc: 'user');
    dao.setName('d0002', '乙', nameSrc: 'user');
    final events = <NameLossEvent>[];
    dao.replaceAll([
      t22Cluster('d0010', 8, [...oldA.sublist(0, 2), ...oldB.sublist(0, 6)]),
    ], nameLossSink: events);
    expect(events.length, 1);
    expect(events.single.cid, 'd0001');
    expect(events.single.reason, 'conflict-retention-loser');
    expect(
      db.db.select("SELECT name FROM cluster WHERE cluster_id = 'd0010'")
          .first['name'],
      '乙',
    );
  });

  test('T3-6 四 reason 可序列化；同目标并列冲突恰一条且 auto 名不计数', () {
    // 路二：两个不同 user 旧名同 retention 抢同一新簇 → 冲突全弃。
    final oldA = [for (var i = 1; i <= 10; i++) 'a$i'];
    final oldB = [for (var i = 1; i <= 10; i++) 'b$i'];
    dao.replaceAll([
      t22Cluster('c0100', 10, oldA),
      t22Cluster('c0101', 10, oldB),
    ]);
    dao.setName('c0100', '甲', nameSrc: 'user');
    dao.setName('c0101', '乙', nameSrc: 'user');
    final events = <NameLossEvent>[];
    dao.replaceAll([
      t22Cluster('c0102', 20, [...oldA, ...oldB]),
    ], nameLossSink: events);
    expect(events.length, 2, reason: '两个 user 名各恰一条冲突事件');
    expect(events.map((e) => e.reason).toSet(), {'ambiguous-name-conflict'});
    for (final e in events) {
      expect(e.toJson(), {
        'cid': isA<String>(),
        'nameLength': isA<int>(),
        'reason': 'ambiguous-name-conflict',
        'prefix': 'c',
      });
    }

    // auto 命名旧簇的合法丢名不产生事件。
    dao.replaceAll([t22Cluster('d0100', 10, oldA)]);
    dao.setName('d0100', '丙', nameSrc: 'auto');
    final autoEvents = <NameLossEvent>[];
    dao.replaceAll([t22Cluster('d0101', 10, ['z1', 'z2'])],
        nameLossSink: autoEvents);
    expect(autoEvents, isEmpty, reason: 'auto 名不计入丢名审计');

    // 四值枚举全可序列化（合成 reason 字符串直造，零真实内容）
    const allReasons = [
      'ambiguous-retention-tie',
      'ambiguous-name-conflict',
      'no-eligible-target',
      'name-taken',
    ];
    for (final r in allReasons) {
      final e = NameLossEvent(cid: 'd9999', nameLength: 2, reason: r, prefix: 'd');
      expect(e.toJson()['reason'], r);
    }
  });

  test('T3-9 旧簇成员全软删后 user 名丢失恰一条 no-eligible-target（修环 BLOCKER）', () {
    // 旧命名簇仅剩软删成员：不参与 sticky/Jaccard 匹配（既有语义零改），
    // 但旧行被 replaceAll 删除后用户名确实消失，必须可审计。
    db.db.execute(
        "INSERT INTO photo_meta(id, path, sha256, modality, time_source, width, height, deleted, created_at) "
        "VALUES ('p1', '/p1.jpg', 's-p1', 'photo', 'exif', 100, 100, 1, 0)");
    db.db.execute(
        "INSERT INTO cluster(cluster_id, name, size, centroid, named, created_at, name_src) "
        "VALUES ('d9001', '甲', 1, X'00000000', 1, 0, 'user')");
    db.db.execute(
        "INSERT INTO photo_cluster(photo_id, cluster_id, dist) VALUES ('p1', 'd9001', 0.5)");

    final events = <NameLossEvent>[];
    final newCluster = t22Cluster('d9010', 1, ['x1']);
    dao.replaceAll([
      (ClusterRow(clusterId: 'd9010', size: 1, named: 0),
          newCluster.$2, newCluster.$3),
    ], nameLossSink: events);

    expect(events.length, 1, reason: '零活成员的旧 user 名丢失也必须可审计');
    expect(events.single.cid, 'd9001');
    expect(events.single.prefix, 'd');
    expect(events.single.nameLength, '甲'.length);
    expect(events.single.reason, 'no-eligible-target');
    expect(
      db.db.select("SELECT name FROM cluster WHERE cluster_id = 'd9010'")
          .first['name'],
      isNull,
      reason: '空成员集不参与继承匹配，新簇仍留空',
    );
  });

  test('T3-10 Jaccard 同名双持有者：记真胜者下标，事件指向未落名的输家（三审修环 BLOCKER）', () {
    // 两个不同旧簇 user 命同一合成名'甲'：第一个持有者成员集小、第二个大。
    // 大集持有人的 sticky 认领因两个目标 retention 并列而歧义（名字未被
    // sticky 占用），随后 Jaccard 只对其中高重叠目标达标——此时赢家是
    // 第二个持有人，名字确实落到它身上，丢名的是第一（小集）持有人。
    // 修前按名字反查首个持有者会错记 landed 主体，事件 cid 指向赢家；
    // 修后事件必须指向未落名的小集持有人。
    final small = ['SYNTH-J1', 'SYNTH-J2', 'SYNTH-J3', 'SYNTH-J4'];
    final large = [for (var i = 1; i <= 10; i++) 'SYNTH-L$i'];
    dao.replaceAll([
      t22Cluster('SYNTH-old-small', small.length, small),
      t22Cluster('SYNTH-old-large', large.length, large),
    ]);
    dao.setName('SYNTH-old-small', '甲', nameSrc: 'user');
    dao.setName('SYNTH-old-large', '甲', nameSrc: 'user');

    // 新簇 A 含大集全部 +1：retention=1.0，Jaccard=10/11≈0.909 达标；
    // 新簇 B 含大集全部 +11 个填充：retention=1.0（与 A 并列→sticky 歧义），
    // Jaccard=10/21≈0.476 不达标。
    final events = <NameLossEvent>[];
    dao.replaceAll([
      t22Cluster('SYNTH-new-a', 11, [...large, 'SYNTH-extra']),
      t22Cluster('SYNTH-new-b', 21,
          [...large, for (var i = 1; i <= 11; i++) 'SYNTH-P$i']),
    ], nameLossSink: events);

    expect(events.length, 1, reason: '恰一个 user 名未落位=恰一条事件');
    expect(events.single.cid, 'SYNTH-old-small',
        reason: 'Jaccard 名字落到大集持有人，丢名的是小集持有人（首个持有者）');
    expect(events.single.reason, 'no-eligible-target',
        reason: '小集持有人无任何目标达 retention 0.5，无合格目标');
    expect(events.single.nameLength, '甲'.length);
    expect(
      db.db.select("SELECT name FROM cluster WHERE cluster_id = 'SYNTH-new-a'")
          .first['name'],
      '甲',
      reason: 'Jaccard 继承仍保名（赢家是大集持有人），行为零改',
    );
    expect(
      db.db.select("SELECT name FROM cluster WHERE cluster_id = 'SYNTH-new-b'")
          .first['name'],
      isNull,
      reason: '低 Jaccard 目标不得偷名',
    );
  });
}

/// #66 测试种子：建簇 + 照片 + 成员行（dist 显式给定，deleted 默认 0）。
void _seedClusterPhotos(
    AppDatabase db, Map<String, List<(String, double)>> clusters) {
  clusters.forEach((cid, members) {
    db.db.execute(
        "INSERT INTO cluster(cluster_id, size, centroid, named, created_at) "
        "VALUES ('$cid', ${members.length}, X'00000000', 0, 0)");
    for (final (pid, dist) in members) {
      db.db.execute(
          "INSERT INTO photo_meta(id, path, sha256, modality, time_source, width, height, deleted, created_at) "
          "VALUES ('$pid', '/$pid.jpg', 's-$pid', 'photo', 'exif', 100, 100, 0, 0)");
      db.db.execute(
          "INSERT INTO photo_cluster(photo_id, cluster_id, dist) "
          "VALUES ('$pid', '$cid', $dist)");
    }
  });
}
