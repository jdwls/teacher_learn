import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../database/app_database.dart';
import '../database/schema.dart';

/// 班级与学生仓库
///
/// 取代原来的 `information/<班级>/use_list.json`：
///   - `classes` 表维护班级清单（替代「扫目录 + existsSync(use_list.json)」）
///   - `students` 表按 (class_id, id) 存学生，拆列所有权：
///       · HttpServerService 负责 name / password / points 等资料列
///       · ServerService 只 UPDATE last_heartbeat / computer_name / ip
///     两个写入者各写自己的列，不再需要旧的「读旧文件合并字段」防御逻辑。
///
/// 在线状态（is_online）、最后登录（last_login）与未知字段（extra_json）
/// 都不再落库：在线状态只在教师端内存维护，避免重启后残留「假在线」。
///
/// 对外仍以 `Map<String, dynamic>` 形式返回，保持与旧 JSON 结构一致
/// （key: id / name / password / class_id / computer_name / ip / points /
///  register_time / last_heartbeat），让上层页面与 API 无需改动。
class ClassRepository {
  ClassRepository(this._database);

  final AppDatabase _database;

  static ClassRepository? _instance;

  static ClassRepository get instance =>
      _instance ??= ClassRepository(AppDatabase.instance);

  Database get _db => _database.db;

  /// 学生字段白名单（未列出的字段不再保存）
  static const Set<String> _studentColumns = <String>{
    'class_id',
    'id',
    'name',
    'password',
    'computer_name',
    'ip',
    'points',
    'register_time',
    'last_heartbeat',
    'ai_quota_day',
    'ai_quota_used',
  };
  /// 学生 UPSERT：只更新资料列，保留已有行的 rowid 与未传入的 AI 配额
  ///
  /// 不能用 `INSERT OR REPLACE`：REPLACE 会删除旧行再插入，
  /// 导致 `ai_quota_day/ai_quota_used` 被默认值清零（学生登录即可重置每日额度），
  /// 同时 rowid 改变会让学生列表顺序跳动。
  static const String _upsertStudentSql = '''
INSERT INTO students (
  class_id, id, name, password, computer_name, ip, points,
  register_time, last_heartbeat, ai_quota_day, ai_quota_used
) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
ON CONFLICT(class_id, id) DO UPDATE SET
  name = excluded.name,
  password = excluded.password,
  computer_name = excluded.computer_name,
  ip = excluded.ip,
  points = excluded.points,
  register_time = COALESCE(excluded.register_time, students.register_time),
  last_heartbeat = COALESCE(excluded.last_heartbeat, students.last_heartbeat),
  ai_quota_day = COALESCE(excluded.ai_quota_day, students.ai_quota_day),
  ai_quota_used = CASE
    WHEN excluded.ai_quota_day IS NOT NULL THEN excluded.ai_quota_used
    ELSE students.ai_quota_used
  END
''';

  static List<Object?> _upsertStudentArgs(
      String classId, Map<String, dynamic> student) {
    final row = studentToRow(classId, student);
    return <Object?>[
      classId,
      row['id'] ?? '',
      row['name'] ?? '',
      row['password'] ?? '',
      row['computer_name'] ?? '',
      row['ip'] ?? '',
      row['points'] ?? 0,
      row['register_time'],
      row['last_heartbeat'],
      row['ai_quota_day'],
      row['ai_quota_used'] ?? 0,
    ];
  }

  static Future<void> _upsertWith(
    DatabaseExecutor executor,
    String classId,
    Map<String, dynamic> student,
  ) async {
    await executor.rawInsert(
      _upsertStudentSql,
      _upsertStudentArgs(classId, student),
    );
  }



  // ============ 班级 ============

  /// 确保班级存在（不存在则创建）
  Future<void> ensureClass(String classId,
      {DatabaseExecutor? executor}) async {
    await (executor ?? _db).insert(
      DbSchema.classesTable,
      {'class_id': classId},
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
  }

  /// 全部班级 ID（按名称排序，与旧「扫目录」顺序一致）
  Future<List<String>> allClassIds() async {
    final rows = await _db.query(
      DbSchema.classesTable,
      columns: ['class_id'],
      orderBy: 'class_id ASC',
    );
    return rows.map((r) => r['class_id'] as String).toList();
  }

  /// 删除班级（级联删除该班学生）
  Future<void> deleteClass(String classId, {DatabaseExecutor? executor}) async {
    await (executor ?? _db).delete(
      DbSchema.classesTable,
      where: 'class_id = ?',
      whereArgs: [classId],
    );
  }

  // ============ 学生读取 ============

  /// 读取某班级全部学生
  Future<List<Map<String, dynamic>>> studentsOf(String classId) async {
    final rows = await _db.query(
      DbSchema.studentsTable,
      where: 'class_id = ?',
      whereArgs: [classId],
      orderBy: 'rowid ASC',
    );
    return rows.map(rowToStudent).toList();
  }

  /// 一次性读取全部班级学生（启动预热用，避免 N 次查询）
  Future<Map<String, List<Map<String, dynamic>>>> allStudentsByClass() async {
    final rows = await _db.query(
      DbSchema.studentsTable,
      orderBy: 'class_id ASC, rowid ASC',
    );
    final result = <String, List<Map<String, dynamic>>>{};
    for (final row in rows) {
      final classId = row['class_id'] as String;
      result
          .putIfAbsent(classId, () => <Map<String, dynamic>>[])
          .add(rowToStudent(row));
    }
    return result;
  }

  /// 按班级统计人数
  Future<Map<String, int>> studentCounts() async {
    final rows = await _db.rawQuery(
      'SELECT class_id, COUNT(*) AS c FROM ${DbSchema.studentsTable} '
      'GROUP BY class_id',
    );
    return {
      for (final row in rows) row['class_id'] as String: row['c'] as int,
    };
  }

  /// 按学生 ID 跨班级查找（学生 ID 全局唯一）
  Future<Map<String, dynamic>?> findStudent(String studentId) async {
    final rows = await _db.query(
      DbSchema.studentsTable,
      where: 'id = ?',
      whereArgs: [studentId],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return rowToStudent(rows.first);
  }

  /// 最大学生 ID（初始化自增计数器用）
  Future<int> maxStudentId() async {
    final rows = await _db.rawQuery(
      'SELECT MAX(CAST(id AS INTEGER)) AS m FROM ${DbSchema.studentsTable}',
    );
    final value = rows.isEmpty ? null : rows.first['m'];
    if (value is num) return value.toInt();
    return int.tryParse(value?.toString() ?? '') ?? 0;
  }

  // ============ 学生写入 ============

  /// 新增或更新单个学生（按 class_id + id）
  ///
  /// 使用 UPSERT 而不是 REPLACE，保留未传入的 AI 配额与 rowid。
  Future<void> upsertStudent(
    String classId,
    Map<String, dynamic> student, {
    DatabaseExecutor? executor,
  }) async {
    final db = executor ?? _db;
    await ensureClass(classId, executor: db);
    await _upsertWith(db, classId, student);
  }

  /// 批量新增或更新
  Future<void> upsertStudents(
      String classId, List<Map<String, dynamic>> students) async {
    if (students.isEmpty) return;
    await _db.transaction((txn) async {
      await ensureClass(classId, executor: txn);
      for (final student in students) {
        await _upsertWith(txn, classId, student);
      }
    });
  }

  /// 用 [students] 整体替换班级名单
  ///
  /// 只删除「不在新名单里的学生」，其余学生走 UPSERT：
  ///   - 保留已有行的 AI 配额与 rowid（旧实现整班 delete + insert 会清零配额）
  ///   - 名单为空时才删除该班全部学生
  Future<void> replaceStudents(
      String classId, List<Map<String, dynamic>> students) async {
    await _db.transaction((txn) async {
      await ensureClass(classId, executor: txn);
      final ids = students
          .map((s) => s['id']?.toString() ?? '')
          .where((id) => id.isNotEmpty)
          .toList();

      if (ids.isEmpty) {
        await txn.delete(
          DbSchema.studentsTable,
          where: 'class_id = ?',
          whereArgs: [classId],
        );
      } else {
        final placeholders = List.filled(ids.length, '?').join(', ');
        await txn.delete(
          DbSchema.studentsTable,
          where: 'class_id = ? AND id NOT IN ($placeholders)',
          whereArgs: [classId, ...ids],
        );
      }

      for (final student in students) {
        await _upsertWith(txn, classId, student);
      }
    });
  }

  /// 删除单个学生
  Future<void> deleteStudent(
    String classId,
    String studentId, {
    DatabaseExecutor? executor,
  }) async {
    await (executor ?? _db).delete(
      DbSchema.studentsTable,
      where: 'class_id = ? AND id = ?',
      whereArgs: [classId, studentId],
    );
  }

  /// 只更新在线状态相关列（ServerService 专用，不触碰资料列）
  ///
  /// `is_online` 不再落库：在线状态由内存连接表 + 心跳超时决定，
  /// 教师端重启后统一从离线开始，避免库里残留「假在线」。
  Future<void> updatePresence(
    String classId,
    String studentId, {
    DateTime? lastHeartbeat,
    String? computerName,
    String? ip,
  }) async {
    final values = <String, Object?>{};
    if (lastHeartbeat != null) {
      values['last_heartbeat'] = lastHeartbeat.toIso8601String();
    }
    if (computerName != null) values['computer_name'] = computerName;
    if (ip != null) values['ip'] = ip;
    if (values.isEmpty) return;
    await _db.update(
      DbSchema.studentsTable,
      values,
      where: 'class_id = ? AND id = ?',
      whereArgs: [classId, studentId],
    );
  }

  // ============ AI 每日配额（原 ai_quota 表，已并入 students） ============

  /// 读取某天全部学生的已用次数
  Future<Map<String, int>> aiQuotasOfDay(String day) async {
    final rows = await _db.query(
      DbSchema.studentsTable,
      columns: ['id', 'ai_quota_used'],
      where: 'ai_quota_day = ?',
      whereArgs: [day],
    );
    return {
      for (final row in rows)
        row['id']?.toString() ?? '': (row['ai_quota_used'] as num?)?.toInt() ?? 0,
    };
  }

  /// 读取某学生某天的已用次数
  Future<int> aiQuotaOf(String day, String studentId) async {
    final rows = await _db.query(
      DbSchema.studentsTable,
      columns: ['ai_quota_day', 'ai_quota_used'],
      where: 'id = ?',
      whereArgs: [studentId],
      limit: 1,
    );
    if (rows.isEmpty) return 0;
    final row = rows.first;
    if (row['ai_quota_day']?.toString() != day) return 0;
    return (row['ai_quota_used'] as num?)?.toInt() ?? 0;
  }

  /// 原子占用一次配额
  ///
  /// 返回 null 表示占用成功，否则返回失败原因。
  /// 单条 UPDATE 完成「跨天重置 + 次数递增 + 上限校验」，天然防并发超发。
  /// 学生不存在时（尚未入库）视为占用失败。
  Future<String?> tryConsumeAiQuota(
    String day,
    String studentId,
    int limit,
  ) async {
    if (limit <= 0) return '今日提问次数已用完';
    final affected = await _db.rawUpdate(
      '''
UPDATE ${DbSchema.studentsTable}
SET ai_quota_used = CASE WHEN ai_quota_day = ? THEN ai_quota_used + 1 ELSE 1 END,
    ai_quota_day = ?
WHERE id = ?
  AND (ai_quota_day IS NULL OR ai_quota_day <> ? OR ai_quota_used < ?)
''',
      [day, day, studentId, day, limit],
    );
    if (affected == 0) return '今日提问次数已用完';
    return null;
  }

  /// 退还一次配额（上游调用失败时回滚）
  Future<void> refundAiQuota(String day, String studentId) async {
    await _db.rawUpdate(
      '''
UPDATE ${DbSchema.studentsTable}
SET ai_quota_used = CASE WHEN ai_quota_used > 0 THEN ai_quota_used - 1 ELSE 0 END
WHERE id = ? AND ai_quota_day = ?
''',
      [studentId, day],
    );
  }

  /// 清理旧日期的配额（跨天归零）
  Future<int> purgeAiQuotasBefore(String day) async {
    return _db.rawUpdate(
      '''
UPDATE ${DbSchema.studentsTable}
SET ai_quota_day = NULL, ai_quota_used = 0
WHERE ai_quota_day IS NOT NULL AND ai_quota_day < ?
''',
      [day],
    );
  }

  /// 更新学生积分（HttpServerService 专用列）
  Future<void> updatePoints(
      String classId, String studentId, int points) async {
    await _db.update(
      DbSchema.studentsTable,
      {'points': points},
      where: 'class_id = ? AND id = ?',
      whereArgs: [classId, studentId],
    );
  }

  /// 班级升级 / 跨班移动：单事务迁移学生
  ///
  /// [studentIds] 为空时迁移整班；否则只迁移指定学生。
  /// [deleteOldClass] 为 true 时迁移后若无剩余学生则删除旧班级记录。
  Future<int> moveStudents({
    required String oldClassId,
    required String newClassId,
    List<String>? studentIds,
    bool deleteOldClass = false,
    DatabaseExecutor? executor,
  }) async {
    Future<int> run(DatabaseExecutor txn) async {
      await ensureClass(newClassId, executor: txn);

      final where = StringBuffer('class_id = ?');
      final args = <Object?>[oldClassId];
      if (studentIds != null && studentIds.isNotEmpty) {
        final placeholders = List.filled(studentIds.length, '?').join(', ');
        where.write(' AND id IN ($placeholders)');
        args.addAll(studentIds);
      }

      final rows = await txn.query(
        DbSchema.studentsTable,
        where: where.toString(),
        whereArgs: args,
      );
      if (rows.isEmpty) return 0;

      final batch = txn.batch();
      for (final row in rows) {
        final values = Map<String, Object?>.from(row)..['class_id'] = newClassId;
        batch.insert(
          DbSchema.studentsTable,
          values,
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
      batch.delete(
        DbSchema.studentsTable,
        where: where.toString(),
        whereArgs: args,
      );
      await batch.commit(noResult: true);

      if (deleteOldClass) {
        final remaining = await txn.query(
          DbSchema.studentsTable,
          columns: ['id'],
          where: 'class_id = ?',
          whereArgs: [oldClassId],
          limit: 1,
        );
        if (remaining.isEmpty) {
          await txn.delete(
            DbSchema.classesTable,
            where: 'class_id = ?',
            whereArgs: [oldClassId],
          );
        }
      }
      return rows.length;
    }

    if (executor != null) return run(executor);
    return _db.transaction<int>(run);
  }

  // ============ 行 <-> Map 转换 ============

  /// DB 行转旧 JSON 结构（保持上层兼容）
  ///
  /// `is_online` 不来自数据库：在线状态由 ServerService 内存维护，
  /// 这里固定返回 false，页面应使用 StudentStatusProvider 的实时状态。
  static Map<String, dynamic> rowToStudent(Map<String, Object?> row) {
    return <String, dynamic>{
      'id': row['id']?.toString() ?? '',
      'name': row['name']?.toString() ?? '',
      'password': row['password']?.toString() ?? '',
      'class_id': row['class_id']?.toString() ?? '',
      'computer_name': row['computer_name']?.toString() ?? '',
      'ip': row['ip']?.toString() ?? '',
      'points': row['points'] is num ? (row['points'] as num).toInt() : 0,
      'register_time': row['register_time'],
      'last_heartbeat': row['last_heartbeat'],
      // AI 每日配额并入 students 表：必须随学生资料一起返回/回写，
      // 否则登录时整行 REPLACE 会把当天已用次数清零（可绕过每日限额）。
      'ai_quota_day': row['ai_quota_day'],
      'ai_quota_used':
          row['ai_quota_used'] is num ? (row['ai_quota_used'] as num).toInt() : 0,
      'is_online': false,
    };
  }

  /// 数值安全转换
  static int asInt(Object? value) {
    if (value is num) return value.toInt();
    return int.tryParse(value?.toString() ?? '') ?? 0;
  }

  /// 旧 JSON 结构转 DB 行（只保留白名单列，未知字段丢弃）
  static Map<String, Object?> studentToRow(
      String classId, Map<String, dynamic> student) {
    final points = student['points'];
    final row = <String, Object?>{
      'class_id': classId,
      'id': student['id']?.toString() ?? '',
      'name': student['name']?.toString() ?? '',
      'password': student['password']?.toString() ?? '',
      'computer_name': student['computer_name']?.toString() ?? '',
      'ip': student['ip']?.toString() ?? '',
      'points': points is num
          ? points.toInt()
          : (int.tryParse(points?.toString() ?? '') ?? 0),
      'register_time': student['register_time']?.toString(),
      'last_heartbeat': student['last_heartbeat']?.toString(),
      'ai_quota_day': student['ai_quota_day']?.toString(),
      'ai_quota_used': asInt(student['ai_quota_used']),
    };
    // 白名单校验：避免上层传入多余字段导致 INSERT 列不匹配
    return {
      for (final entry in row.entries)
        if (_studentColumns.contains(entry.key)) entry.key: entry.value,
    };
  }
}
