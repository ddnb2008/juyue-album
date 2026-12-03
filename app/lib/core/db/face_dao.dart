/// 人脸三表 DAO（schema v27，2026-10-20）。
library;

import 'dart:math' as math;
import 'dart:typed_data';

import 'package:sqlite3/sqlite3.dart';

import 'vec_store.dart';

class FaceMetaRow {
  const FaceMetaRow({required this.photoId, required this.status, required this.nFaces});
  final String photoId;
  final String status;
  final int nFaces;
}

class FaceRow {
  const FaceRow({
    required this.id,
    required this.photoId,
    required this.personId,
    required this.vec,
    required this.score,
    required this.bbox,
    this.alignedPath,
    this.eyeRatio = 1.0,
  });
  final String id;
  final String photoId;
  final String personId;
  final Float32List vec;
  final double score;
  final List<double> bbox; // x1,y1,x2,y2
  final String? alignedPath;
  final double eyeRatio; // 双眼欧氏距/框宽，展示层过滤用
}

class PersonRow {
  const PersonRow({
    required this.id,
    this.name,
    required this.centroid,
    required this.size,
    this.coverFaceId,
    this.userTouched = false,
  });
  final String id;
  final String? name;
  final Float32List centroid;
  final int size;
  final String? coverFaceId;
  /// 用户显式拆分/合并过的人物；后台自动聚类不得改写（schema v35）。
  final bool userTouched;
}

class FaceDao {
  FaceDao(this.db);
  final Database db;

  Set<String> faceMetaIds() => {
        for (final r in db.select('SELECT photo_id FROM face_meta'))
          r['photo_id'] as String,
      };

  /// 已完成集合（断点续跑跳过口径）：status='done' 才算，failed 要重试
  /// （仿 OcrMetaDao.donePhotoIds idiom）。
  Set<String> donePhotoIds() => {
        for (final r in db.select(
            "SELECT photo_id FROM face_meta WHERE status = 'done'"))
          r['photo_id'] as String,
      };

  /// 单张已完成判定（O(1) 索引查找，替代全表扫描）。
  /// 与 `faceMetaIds()` 判据一致：任意 face_meta 行存在即算完成（不限 status）。
  bool hasDone(String photoId) {
    final rows = db.select(
      'SELECT 1 FROM face_meta WHERE photo_id = ?',
      [photoId],
    );
    return rows.isNotEmpty;
  }

  void upsertMeta(FaceMetaRow m) {
    db.execute(
        'INSERT INTO face_meta (photo_id, status, n_faces, created_at) '
        'VALUES (?, ?, ?, ?) '
        'ON CONFLICT(photo_id) DO UPDATE SET status=excluded.status, n_faces=excluded.n_faces',
        [m.photoId, m.status, m.nFaces, DateTime.now().millisecondsSinceEpoch]);
  }

  void insertFaces(List<FaceRow> faces, {required String photoId}) {
    db.execute('BEGIN');
    try {
      // 删除前枚举受影响人物：旧脸归属 + 旧封面归属 + 新脸归属。
      // 封面归属必须单独取（moveFaceToPerson 可让封面与脸易主分家）。
      final affected = <String>{
        for (final r in db.select(
            'SELECT person_id FROM face WHERE photo_id = ?', [photoId]))
          r['person_id'] as String,
        for (final r in db.select(
            'SELECT id FROM person WHERE cover_face_id IN '
            '(SELECT id FROM face WHERE photo_id = ?)', [photoId]))
          r['id'] as String,
        for (final f in faces) f.personId,
      };
      deleteFacesOfPhoto(photoId);
      final now = DateTime.now().millisecondsSinceEpoch;
      for (final f in faces) {
        db.execute(
            'INSERT INTO face (id, photo_id, person_id, vec, score, x1, y1, x2, y2, aligned_path, eye_ratio, created_at) '
            'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
            [f.id, f.photoId, f.personId, VecStore.encodeFloat32(f.vec), f.score,
             f.bbox[0], f.bbox[1], f.bbox[2], f.bbox[3], f.alignedPath, f.eyeRatio, now]);
      }
      // 同一事务内只重算受影响人物；旧库损坏的跨人物封面由读时自愈兜底。
      repairPersons(affected);
      db.execute('COMMIT');
    } catch (e) {
      db.execute('ROLLBACK');
      rethrow;
    }
  }

  void deleteFacesOfPhoto(String photoId) =>
      db.execute('DELETE FROM face WHERE photo_id = ?', [photoId]);

  /// 该照片当前仍被引用的对齐裁片路径（m11 派生数据清理用）；过滤 NULL
  /// （无裁片行的历史脸不得进入保留集合，否则旧裁片会漏删）。
  List<String> alignedPathsOfPhoto(String photoId) => [
        for (final r in db.select(
            'SELECT aligned_path FROM face WHERE photo_id = ?', [photoId]))
          if (r['aligned_path'] != null) r['aligned_path'] as String,
      ];

  /// 封面自愈（单条 SQL）：封面指向已删脸/已软删照片/脸已易主
  /// （moveFaceToPerson 不重写 cover_face_id）→ 改选本人活脸中质量最高者，
  /// 无活脸则清空。空封面不改写（由摄入链选封面，避免误抢质量更高者）。
  void repairCovers([Set<String>? personIds]) {
    final ids = personIds?.toList() ?? const <String>[];
    final filter = ids.isEmpty
        ? ''
        : ' AND person.id IN (${List.filled(ids.length, '?').join(',')})';
    db.execute(
        'UPDATE person SET cover_face_id = ('
        '  SELECT f.id FROM face f '
        '  JOIN photo_meta pm ON f.photo_id = pm.id '
        '  WHERE f.person_id = person.id AND pm.deleted = 0 '
        '  ORDER BY f.score * f.eye_ratio * (f.x2 - f.x1) * (f.y2 - f.y1) DESC '
        '  LIMIT 1'
        ') WHERE cover_face_id IS NOT NULL AND NOT EXISTS ('
        '  SELECT 1 FROM face f '
        '  JOIN photo_meta pm ON f.photo_id = pm.id '
        '  WHERE f.id = person.cover_face_id '
        '    AND f.person_id = person.id AND pm.deleted = 0'
        ') $filter', [...ids]);
  }

  List<PersonRow> listPersons() {
    repairCovers();
    return [
        for (final r in db.select(
            'SELECT * FROM person ORDER BY CASE WHEN name IS NULL THEN 1 ELSE 0 END, size DESC'))
          PersonRow(
            id: r['id'] as String,
            name: r['name'] as String?,
            centroid: VecStore.decodeFloat32(
                r['centroid'] as Uint8List, (r['centroid'] as Uint8List).length ~/ 4),
            size: r['size'] as int,
            coverFaceId: r['cover_face_id'] as String?,
            userTouched: (r['user_touched'] as int?) == 1,
          ),
    ];
  }

  void insertPerson(PersonRow p, {bool userTouched = false}) {
    final now = DateTime.now().millisecondsSinceEpoch;
    db.execute(
        'INSERT INTO person (id, name, centroid, size, cover_face_id, user_touched, created_at, updated_at) '
        'VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
        [p.id, p.name, VecStore.encodeFloat32(p.centroid), p.size, p.coverFaceId,
         (userTouched || p.userTouched) ? 1 : 0, now, now]);
  }

  /// 仅置用户意图标记（与 updated_at 一起写，零其它副作用）。
  void markPersonUserTouched(String id) {
    db.execute('UPDATE person SET user_touched = 1, updated_at = ? WHERE id = ?',
        [DateTime.now().millisecondsSinceEpoch, id]);
  }

  void updatePerson(String id,
      {Float32List? centroid, int? size, String? coverFaceId, bool? userTouched}) {
    // 非空字段合成一条动态 SET + updated_at 并入（原 4 条 UPDATE 折叠）。
    final sets = <String>[];
    final params = <Object?>[];
    if (centroid != null) {
      sets.add('centroid = ?');
      params.add(VecStore.encodeFloat32(centroid));
    }
    if (size != null) {
      sets.add('size = ?');
      params.add(size);
    }
    if (coverFaceId != null) {
      sets.add('cover_face_id = ?');
      params.add(coverFaceId);
    }
    if (userTouched != null) {
      sets.add('user_touched = ?');
      params.add(userTouched ? 1 : 0);
    }
    sets.add('updated_at = ?');
    params.add(DateTime.now().millisecondsSinceEpoch);
    db.execute('UPDATE person SET ${sets.join(', ')} WHERE id = ?',
        [...params, id]);
  }

  void setPersonName(String id, String name) {
    db.execute('UPDATE person SET name = ?, updated_at = ? WHERE id = ?',
        [name, DateTime.now().millisecondsSinceEpoch, id]);
  }

  int nextPersonNumber() {
    // ponytail: max-scan 取号——管线 face 阶段单线程串行，无并发插入路径；
    // 若将来允许并行指派，改事务包裹或 SQLite AUTOINCREMENT 辅表。
    var max = 0;
    for (final r in db.select('SELECT id FROM person')) {
      final n = int.tryParse((r['id'] as String).replaceFirst('p', ''));
      if (n != null && n > max) max = n;
    }
    return max + 1;
  }

  List<FaceRow> facesOfPerson(String personId) => [
        for (final r in db.select(
            'SELECT f.* FROM face f '
            'JOIN photo_meta pm ON f.photo_id = pm.id '
            'WHERE f.person_id = ? AND pm.deleted = 0 '
            'ORDER BY f.score DESC',
            [personId]))
          _rowToFace(r),
      ];

  /// 该人物的未软删照片 id 集（JOIN photo_meta.deleted=0）。
  Set<String> photoIdsOfPerson(String personId) => {
        for (final r in db.select(
            'SELECT f.photo_id FROM face f JOIN photo_meta pm ON f.photo_id = pm.id '
            'WHERE f.person_id = ? AND pm.deleted = 0',
            [personId]))
          r['photo_id'] as String,
      };

  /// 多人合影交集：返回同时包含所有 personIds 中人物的照片 id 集。
  /// SQL: GROUP BY photo_id HAVING COUNT(DISTINCT person_id) = N
  Set<String> photoIdsOfPersons(Set<String> personIds) {
    if (personIds.isEmpty) return {};
    if (personIds.length == 1) return photoIdsOfPerson(personIds.first);
    final placeholders = personIds.map((_) => '?').join(',');
    return {
      for (final r in db.select(
          'SELECT f.photo_id FROM face f '
          'JOIN photo_meta pm ON f.photo_id = pm.id '
          'WHERE f.person_id IN ($placeholders) AND pm.deleted = 0 '
          'GROUP BY f.photo_id HAVING COUNT(DISTINCT f.person_id) = ?',
          [...personIds, personIds.length]))
        r['photo_id'] as String,
    };
  }

  FaceRow? findFaceById(String id) {
    final rows = db.select('SELECT * FROM face WHERE id = ?', [id]);
    return rows.isEmpty ? null : _rowToFace(rows.first);
  }

  /// 受影响人物簿记重算（size / centroid / cover），insertFaces 事务内调用。
  /// 具名空人物保留原 centroid：全灭重摄入后重试用它按相似度归位，
  /// 不能被零长质心抹掉身份证据；无名空壳直接删除，不留污染行。
  void repairPersons(Set<String> personIds) {
    if (personIds.isEmpty) return;
    repairCovers(personIds);
    for (final id in personIds) {
      final rows = db.select(
          'SELECT f.vec FROM face f '
          'JOIN photo_meta pm ON f.photo_id = pm.id '
          'WHERE f.person_id = ? AND pm.deleted = 0', [id]);
      final anyFace = db.select(
          'SELECT EXISTS(SELECT 1 FROM face WHERE person_id = ?) AS has',
          [id]).first['has'] as int;
      if (rows.isEmpty) {
        // 仅软删照片上还有脸时留行，恢复后不能变成孤儿 person_id。
        final named = db.select('SELECT name FROM person WHERE id = ?', [id]);
        if (anyFace == 0 && (id == '__unassigned__' ||
            named.isEmpty || named.first['name'] == null)) {
          db.execute('DELETE FROM person WHERE id = ?', [id]);
        } else {
          updatePerson(id, size: 0);
        }
        continue;
      }
      final vecs = [
        for (final r in rows)
          VecStore.decodeFloat32(
              r['vec'] as Uint8List, (r['vec'] as Uint8List).length ~/ 4),
      ];
      updatePerson(id, size: vecs.length, centroid: _centroidOfList(vecs));
    }
  }

  FaceRow faceById(String id) {
    final r = db.select('SELECT * FROM face WHERE id = ?', [id]).first;
    return _rowToFace(r);
  }

  void wipe() {
    db.execute('DELETE FROM face');
    db.execute('DELETE FROM person');
    db.execute('DELETE FROM face_meta');
  }

  FaceRow _rowToFace(Row r) => FaceRow(
        id: r['id'] as String,
        photoId: r['photo_id'] as String,
        personId: r['person_id'] as String,
        vec: VecStore.decodeFloat32(
            r['vec'] as Uint8List, (r['vec'] as Uint8List).length ~/ 4),
        score: (r['score'] as num).toDouble(),
        bbox: [
          (r['x1'] as num).toDouble(), (r['y1'] as num).toDouble(),
          (r['x2'] as num).toDouble(), (r['y2'] as num).toDouble(),
        ],
        alignedPath: r['aligned_path'] as String?,
        eyeRatio: (r['eye_ratio'] as num).toDouble(),
      );

  /// 全库所有脸（稳定序 faceId），收尾自省重分配消费。
  List<FaceRow> listAllFaces() => [
        for (final r in db.select(
            'SELECT f.* FROM face f '
            'JOIN photo_meta pm ON f.photo_id = pm.id '
            'WHERE pm.deleted = 0 '
            'ORDER BY f.id'))
          _rowToFace(r),
      ];

  /// 挪脸到另一个 person（UPDATE face.person_id）。
  /// enforceUserTouched=true 供后台自省调用：源/目标任一被用户显式
  /// 拆分/合并过即拒绝，绝不写库。默认 false 保留用户动作/合并路径行为。
  void moveFaceToPerson(String faceId, String newPersonId,
      {bool enforceUserTouched = false}) {
    if (enforceUserTouched) {
      final src = db.select(
          'SELECT user_touched FROM person WHERE id IN '
          '(SELECT person_id FROM face WHERE id = ?)', [faceId]);
      final dst = db.select(
          'SELECT user_touched FROM person WHERE id = ?', [newPersonId]);
      if ((src.isNotEmpty && (src.first['user_touched'] as int) == 1) ||
          (dst.isNotEmpty && (dst.first['user_touched'] as int) == 1)) {
        throw StateError('人物已由用户拆分/合并，自动聚类不改写');
      }
    }
    db.execute('UPDATE face SET person_id = ? WHERE id = ?', [newPersonId, faceId]);
  }

  /// 删除空 person 行。enforceUserTouched=true 时保留被用户标记的人物壳。
  void deletePerson(String personId, {bool enforceUserTouched = false}) {
    if (enforceUserTouched) {
      final rows = db.select('SELECT user_touched FROM person WHERE id = ?', [personId]);
      if (rows.isNotEmpty && (rows.first['user_touched'] as int) == 1) return;
    }
    db.execute('DELETE FROM person WHERE id = ?', [personId]);
  }

  /// 合并人物：把 dropId 所有脸挪到 keepId + 删 dropId 行 + 重算 keepId 簿记。
  /// B1 人物管理批消费；A 批重名 UI 合并按钮也消费。
  void mergePersons({required String keepId, required String dropId,
      bool markUserTouched = false}) {
    db.execute('BEGIN');
    try {
      // 挪脸
      db.execute('UPDATE face SET person_id = ? WHERE person_id = ?', [keepId, dropId]);
      // 重算 keepId size
      final sizeRow = db.select(
          'SELECT COUNT(*) AS c FROM face f '
          'JOIN photo_meta pm ON f.photo_id = pm.id '
          'WHERE f.person_id = ? AND pm.deleted = 0',
          [keepId]);
      final newSize = sizeRow.first['c'] as int;
      // 重算 centroid（活脸均值+L2 归一）
      final faceRows = db.select(
          'SELECT f.vec FROM face f '
          'JOIN photo_meta pm ON f.photo_id = pm.id '
          'WHERE f.person_id = ? AND pm.deleted = 0',
          [keepId]);
      final vecs = [
        for (final r in faceRows)
          VecStore.decodeFloat32(
              r['vec'] as Uint8List, (r['vec'] as Uint8List).length ~/ 4),
      ];
      final centroid = _centroidOfList(vecs);
      // 重算 cover（quality 最大）
      final coverRow = db.select(
          'SELECT f.id FROM face f '
          'JOIN photo_meta pm ON f.photo_id = pm.id '
          'WHERE f.person_id = ? AND pm.deleted = 0 '
          'ORDER BY f.score * f.eye_ratio * (f.x2 - f.x1) * (f.y2 - f.y1) DESC '
          'LIMIT 1',
          [keepId]);
      final newCover = coverRow.isEmpty ? null : coverRow.first['id'] as String?;
      // 写回
      updatePerson(keepId, size: newSize, centroid: centroid, coverFaceId: newCover);
      // 用户显式合并：在同一事务内置位，失败则连同脸/簿记一起回滚。
      if (markUserTouched) markPersonUserTouched(keepId);
      // 删 drop 行（用户合并时即使 dropId 被标记也必须删净，默认 false）。
      deletePerson(dropId);
      db.execute('COMMIT');
    } catch (e) {
      db.execute('ROLLBACK');
      rethrow;
    }
  }

  /// 内存质心计算（复用 face_service._centroidOf 逻辑）。
  static Float32List _centroidOfList(List<Float32List> vecs) {
    if (vecs.isEmpty) return Float32List(0);
    final dim = vecs.first.length;
    final sum = Float32List(dim);
    for (final v in vecs) {
      for (var i = 0; i < dim; i++) {
        sum[i] += v[i];
      }
    }
    var n = 0.0;
    for (final x in sum) {
      n += x * x;
    }
    n = math.sqrt(n);
    if (n <= 0) return Float32List.fromList(sum);
    return Float32List.fromList([for (final x in sum) x / n]);
  }

  /// 存活且有正脸的人物（展示层过滤：__unassigned__ 哨兵 + 纯侧/背人物排除）。
  /// 消费面：_livePeople（agent 工具面，全量）与 displayPersons（展示层，≥2 张）。
  List<PersonRow> livePersons() => [
        for (final p in listPersons())
          if (p.id != '__unassigned__')
            if (photoIdsOfPerson(p.id).isNotEmpty)
              if (hasFrontalFace(p.id)) p,
      ];

  /// 活人物名册（agent 工具面，P5）：与 livePersons 同口径——排除
  /// __unassigned__、≥1 张活照片、有正脸（eye_ratio ≥ 0.22）；张数=活照片数
  /// （同一人多脸的照片只算一张，R2-8 照片口径）。一条 SQL 代替逐人三条查询；
  /// 排序沿用 listPersons（已命名在前、规模降序）。
  List<(String id, String? name, int photoCount)> livePeopleLite() {
    repairCovers();
    return [
      for (final r in db.select('''
        SELECT * FROM (
          SELECT p.id AS id, p.name AS name, p.size AS size,
                 (SELECT COUNT(DISTINCT f.photo_id) FROM face f
                   JOIN photo_meta pm ON pm.id = f.photo_id AND pm.deleted = 0
                   WHERE f.person_id = p.id) AS photos,
                 EXISTS(SELECT 1 FROM face f
                   JOIN photo_meta pm ON pm.id = f.photo_id
                   WHERE f.person_id = p.id AND pm.deleted = 0
                     AND f.eye_ratio >= 0.22) AS frontal
          FROM person p WHERE p.id != '__unassigned__')
        WHERE photos > 0 AND frontal = 1
        ORDER BY CASE WHEN name IS NULL THEN 1 ELSE 0 END, size DESC
      '''))
        (r['id'] as String, r['name'] as String?, r['photos'] as int),
    ];
  }

  /// 未命名且活照片数 ≥ [minPhotos] 的人物 id（空态问候征询，P6），按规模
  /// 降序。口径 = 旧 provider 的 listPersons 逐人 photoIdsOfPerson 过滤：排除
  /// __unassigned__、按照片数（非脸数）判「常出现」、不看正脸。一条 SQL。
  List<String> unnamedPeopleWithMinPhotos(int minPhotos) {
    repairCovers();
    return [
      for (final r in db.select('''
        SELECT p.id AS id FROM person p
        WHERE p.id != '__unassigned__' AND p.name IS NULL
          AND (SELECT COUNT(DISTINCT f.photo_id) FROM face f
               JOIN photo_meta pm ON pm.id = f.photo_id AND pm.deleted = 0
               WHERE f.person_id = p.id) >= ?
        ORDER BY p.size DESC
      ''', [minPhotos]))
        r['id'] as String,
    ];
  }

  /// 展示层专用：livePersons 之上再叠「存活照片 >= 2」（单例人物多为误检噪点，
  /// 不入横滑栏/全部人物页；agent 工具面继续用 livePersons 全量）。
  List<PersonRow> displayPersons() => [
        for (final p in livePersons())
          if (photoIdsOfPerson(p.id).length >= 2) p,
      ];

  /// 该 person 是否有至少一张正脸（eye_ratio ≥ 0.22）。
  /// 展示层过滤消费：纯侧/背人物不进横滑栏。
  bool hasFrontalFace(String personId) {
    final r = db.select(
        'SELECT EXISTS('
        '  SELECT 1 FROM face f '
        '  JOIN photo_meta pm ON f.photo_id = pm.id '
        '  WHERE f.person_id = ? AND pm.deleted = 0 AND f.eye_ratio >= 0.22'
        ') AS has',
        [personId]).first;
    return (r['has'] as int) == 1;
  }
}
