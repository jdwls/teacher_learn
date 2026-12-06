import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../database/app_database.dart';
import '../database/schema.dart';

/// AI 助手数据仓库
///
/// 取代：
///   information/manage/ai_history.json  -> ai_history
///   information/manage/ai_quota.json    -> ai_quota
///
/// 关键变化：
///   1. 配额扣减改为 `UPDATE ... WHERE used < limit` 原子操作，
///      不再需要 `_quotaLock` 串行化。
///   2. 历史裁剪改为一条 DELETE ... NOT IN (子查询)，
///      不再「全量读入内存 → 裁剪 → 全量写回」。
class AiRepository {
  AiRepository(this._database);

  final AppDatabase _database;

  static AiRepository? _instance;

  static AiRepository get instance =>
      _instance ??= AiRepository(AppDatabase.instance);

  Database get _db => _database.db;

  /// 历史记录字段白名单
  static const Set<String> _historyColumns = <String>{
    'id',
    'session_id',
    'student_id',
    'student_name',
    'class_id',
    'role',
    'content',
    'model',
    'created_at',
  };

  // ============ 历史记录 ============

  /// 按学生读取历史（时间正序）
  Future<List<Map<String, dynamic>>> historyOfStudent(String studentId,
      {int? limit}) async {
    final rows = await _db.query(
      DbSchema.aiHistoryTable,
      where: 'student_id = ?',
      whereArgs: [studentId],
      orderBy: 'created_at ASC, id ASC',
      limit: limit,
    );
    return rows.map(rowToHistory).toList();
  }

  /// 按班级读取历史
  Future<List<Map<String, dynamic>>> historyOfClass(String classId) async {
    final rows = await _db.query(
      DbSchema.aiHistoryTable,
      where: 'class_id = ?',
      whereArgs: [classId],
      orderBy: 'created_at ASC, id ASC',
    );
    return rows.map(rowToHistory).toList();
  }

  /// 全部历史
  Future<List<Map<String, dynamic>>> allHistory() async {
    final rows = await _db.query(
      DbSchema.aiHistoryTable,
      orderBy: 'created_at ASC, id ASC',
    );
    return rows.map(rowToHistory).toList();
  }

  /// 某学生的最近 [count] 条消息（构建上下文用，时间正序返回）
  Future<List<Map<String, dynamic>>> recentMessages(
      String studentId, int count) async {
    if (count <= 0) return <Map<String, dynamic>>[];
    final rows = await _db.query(
      DbSchema.aiHistoryTable,
      where: 'student_id = ?',
      whereArgs: [studentId],
      orderBy: 'created_at DESC, id DESC',
      limit: count,
    );
    final list = rows.map(rowToHistory).toList();
    return list.reversed.toList();
  }

  /// 会话列表（按会话分组，取首条提问时间与最后一条时间）
  Future<List<Map<String, dynamic>>> sessionsOfStudent(String studentId) async {
    final rows = await _db.rawQuery(
      '''
SELECT session_id,
       MIN(created_at) AS started_at,
       MAX(created_at) AS last_at,
       COUNT(*) AS message_count
FROM ${DbSchema.aiHistoryTable}
WHERE student_id = ?
GROUP BY session_id
ORDER BY last_at DESC
''',
      [studentId],
    );
    return rows
        .map((row) => <String, dynamic>{
              'session_id': row['session_id']?.toString() ?? '',
              'started_at': row['started_at']?.toString() ?? '',
              'last_at': row['last_at']?.toString() ?? '',
              'message_count': (row['message_count'] as num?)?.toInt() ?? 0,
            })
        .toList();
  }

  /// 出现过的班级 ID 列表
  Future<List<String>> historyClassIds() async {
    final rows = await _db.rawQuery(
      'SELECT DISTINCT class_id FROM ${DbSchema.aiHistoryTable} '
      "WHERE class_id IS NOT NULL AND class_id <> '' ORDER BY class_id ASC",
    );
    return rows.map((r) => r['class_id'] as String).toList();
  }

  /// 追加若干条历史记录
  Future<int> appendHistory(List<Map<String, dynamic>> records) async {
    if (records.isEmpty) return 0;
    var inserted = 0;
    await _db.transaction((txn) async {
      final batch = txn.batch();
      for (final record in records) {
        batch.insert(
          DbSchema.aiHistoryTable,
          historyToRow(record),
          conflictAlgorithm: ConflictAlgorithm.ignore,
        );
      }
      final results = await batch.commit();
      for (final result in results) {
        if (result is int && result > 0) inserted++;
      }
    });
    return inserted;
  }

  /// 按学生裁剪历史，只保留最近 [keep] 条（时间正序语义）
  Future<void> pruneStudentHistory(String studentId, int keep) async {
    if (keep <= 0) {
      await _db.delete(
        DbSchema.aiHistoryTable,
        where: 'student_id = ?',
        whereArgs: [studentId],
      );
      return;
    }
    await _db.rawDelete(
      '''
DELETE FROM ${DbSchema.aiHistoryTable}
WHERE student_id = ?
  AND id NOT IN (
    SELECT id FROM ${DbSchema.aiHistoryTable}
    WHERE student_id = ?
    ORDER BY created_at DESC, id DESC
    LIMIT ?
  )
''',
      [studentId, studentId, keep],
    );
  }

  /// 清空历史（可按学生或班级过滤）
  Future<int> clearHistory({String? studentId, String? classId}) async {
    final where = StringBuffer('1 = 1');
    final args = <Object?>[];
    if (studentId != null && studentId.isNotEmpty) {
      where.write(' AND student_id = ?');
      args.add(studentId);
    }
    if (classId != null && classId.isNotEmpty) {
      where.write(' AND class_id = ?');
      args.add(classId);
    }
    return _db.delete(
      DbSchema.aiHistoryTable,
      where: where.toString(),
      whereArgs: args,
    );
  }

  // ============ 每日配额（已并入 students 表） ============
  //
  // 原 `ai_quota` 表按 (day, student_id) 存每日已用次数；学生 ID 全局唯一，
  // 因此改为 students 表上的两列：`ai_quota_day` + `ai_quota_used`，
  // 跨天由 SQL 的 CASE 表达式自动归零，不再需要额外的表与清理语句。

  /// 读取某天全部学生的已用次数
  Future<Map<String, int>> quotasOfDay(String day) async {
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
  Future<int> quotaOf(String day, String studentId) async {
    final rows = await _db.query(
      DbSchema.studentsTable,
      columns: ['ai_quota_day', 'ai_quota_used'],
      where: 'id = ?',
      whereArgs: [studentId],
      limit: 1,
    );
    if (rows.isEmpty) return 0;
    if (rows.first['ai_quota_day']?.toString() != day) return 0;
    return (rows.first['ai_quota_used'] as num?)?.toInt() ?? 0;
  }

  /// 原子占用一次配额
  ///
  /// 返回 null 表示占用成功，否则返回失败原因。
  /// 单条 UPDATE 同时完成「跨天重置 + 递增 + 上限校验」，天然防并发超发。
  ///
  /// 未在 students 表登记的学生（数据异常或测试环境）不做限制：
  /// 旧实现 `ai_quota` 表本身不约束学生，这里保持同等降级行为，
  /// 避免学生行缺失时把 AI 功能整体拦死。
  Future<String?> tryConsumeQuota(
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
    if (affected > 0) return null;

    // 未更新：区分「配额已用完」与「学生未登记」
    final rows = await _db.query(
      DbSchema.studentsTable,
      columns: ['id'],
      where: 'id = ?',
      whereArgs: [studentId],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return '今日提问次数已用完';
  }

  /// 退还一次配额（上游调用失败时回滚）
  Future<void> refundQuota(String day, String studentId) async {
    await _db.rawUpdate(
      '''
UPDATE ${DbSchema.studentsTable}
SET ai_quota_used = CASE WHEN ai_quota_used > 0 THEN ai_quota_used - 1 ELSE 0 END
WHERE id = ? AND ai_quota_day = ?
''',
      [studentId, day],
    );
  }

  /// 清理旧日期的配额记录（跨天归零）
  Future<int> purgeQuotasBefore(String day) async {
    return _db.rawUpdate(
      '''
UPDATE ${DbSchema.studentsTable}
SET ai_quota_day = NULL, ai_quota_used = 0
WHERE ai_quota_day IS NOT NULL AND ai_quota_day < ?
''',
      [day],
    );
  }

  // ============ 统计聚合 ============
  //
  // 统计口径（与教师端「统计 → AI 助手」一致）：
  //   · 提问 = role='user' 的记录，回答 = role='assistant'
  //   · 会话 = DISTINCT session_id；旧数据（session_id 为空）按
  //     `legacy_<student_id>` 归并，避免所有旧记录挤成一个会话
  //   · 时间过滤直接用 created_at 字符串比较（ISO8601，本地时间）
  //
  // 全部聚合在 SQL 层完成，不把整表读进内存。

  /// 会话键表达式（旧数据按学生归并）
  static const String _sessionKeyExpr =
      "COALESCE(NULLIF(session_id, ''), 'legacy_' || student_id)";

  /// 拼接 `class_id / created_at` 过滤条件
  static ({String where, List<Object?> args}) _statsFilter({
    String? classId,
    String? start,
    String? end,
  }) {
    final where = StringBuffer('1 = 1');
    final args = <Object?>[];
    if (classId != null && classId.isNotEmpty) {
      where.write(' AND class_id = ?');
      args.add(classId);
    }
    if (start != null && start.isNotEmpty) {
      where.write(' AND created_at >= ?');
      args.add(start);
    }
    if (end != null && end.isNotEmpty) {
      where.write(' AND created_at < ?');
      args.add(end);
    }
    return (where: where.toString(), args: args);
  }

  /// 概览：提问数 / 回答数 / 会话数 / 提问学生数 / 最近提问时间
  Future<Map<String, dynamic>> statsOverview({
    String? classId,
    String? start,
    String? end,
  }) async {
    final filter = _statsFilter(classId: classId, start: start, end: end);
    final rows = await _db.rawQuery(
      '''
SELECT
  SUM(CASE WHEN role = 'user' THEN 1 ELSE 0 END) AS question_count,
  SUM(CASE WHEN role = 'assistant' THEN 1 ELSE 0 END) AS reply_count,
  COUNT(DISTINCT CASE WHEN role = 'user' THEN $_sessionKeyExpr END)
      AS session_count,
  COUNT(DISTINCT CASE WHEN role = 'user' THEN student_id END)
      AS student_count,
  MAX(CASE WHEN role = 'user' THEN created_at END) AS last_active_at
FROM ${DbSchema.aiHistoryTable}
WHERE ${filter.where}
''',
      filter.args,
    );
    final row = rows.isEmpty ? const <String, Object?>{} : rows.first;
    return <String, dynamic>{
      'question_count': (row['question_count'] as num?)?.toInt() ?? 0,
      'reply_count': (row['reply_count'] as num?)?.toInt() ?? 0,
      'session_count': (row['session_count'] as num?)?.toInt() ?? 0,
      'student_count': (row['student_count'] as num?)?.toInt() ?? 0,
      'last_active_at': row['last_active_at']?.toString() ?? '',
    };
  }

  /// 按天统计提问数与活跃学生数
  Future<List<Map<String, dynamic>>> statsDaily({
    String? classId,
    String? start,
    String? end,
  }) async {
    final filter = _statsFilter(classId: classId, start: start, end: end);
    final rows = await _db.rawQuery(
      '''
SELECT substr(created_at, 1, 10) AS day,
       COUNT(*) AS questions,
       COUNT(DISTINCT student_id) AS students
FROM ${DbSchema.aiHistoryTable}
WHERE role = 'user' AND ${filter.where}
GROUP BY day
ORDER BY day ASC
''',
      filter.args,
    );
    return rows
        .map((row) => <String, dynamic>{
              'date': row['day']?.toString() ?? '',
              'questions': (row['questions'] as num?)?.toInt() ?? 0,
              'students': (row['students'] as num?)?.toInt() ?? 0,
            })
        .toList();
  }

  /// 按学生统计提问数 / 会话数 / 最近提问时间（提问数倒序）
  Future<List<Map<String, dynamic>>> statsByStudent({
    String? classId,
    String? start,
    String? end,
  }) async {
    final filter = _statsFilter(classId: classId, start: start, end: end);
    final rows = await _db.rawQuery(
      '''
SELECT student_id,
       MAX(student_name) AS student_name,
       MAX(class_id) AS class_id,
       COUNT(*) AS questions,
       COUNT(DISTINCT $_sessionKeyExpr) AS sessions,
       MAX(created_at) AS last_at
FROM ${DbSchema.aiHistoryTable}
WHERE role = 'user' AND ${filter.where}
GROUP BY student_id
ORDER BY questions DESC, last_at DESC
''',
      filter.args,
    );
    return rows
        .map((row) => <String, dynamic>{
              'student_id': row['student_id']?.toString() ?? '',
              'student_name': row['student_name']?.toString() ?? '',
              'class_id': row['class_id']?.toString() ?? '',
              'questions': (row['questions'] as num?)?.toInt() ?? 0,
              'sessions': (row['sessions'] as num?)?.toInt() ?? 0,
              'last_at': row['last_at']?.toString() ?? '',
            })
        .toList();
  }

  /// 按模型统计回答数（回答数为 0 的记录不计入）
  Future<List<Map<String, dynamic>>> statsByModel({
    String? classId,
    String? start,
    String? end,
  }) async {
    final filter = _statsFilter(classId: classId, start: start, end: end);
    final rows = await _db.rawQuery(
      '''
SELECT model, COUNT(*) AS count
FROM ${DbSchema.aiHistoryTable}
WHERE role = 'assistant' AND ${filter.where}
GROUP BY model
ORDER BY count DESC
''',
      filter.args,
    );
    return rows
        .map((row) => <String, dynamic>{
              'model': row['model']?.toString() ?? '',
              'count': (row['count'] as num?)?.toInt() ?? 0,
            })
        .toList();
  }

  /// 某天各学生的配额已用次数（`students.ai_quota_day` 只保留当天）
  Future<Map<String, int>> statsQuotaOfDay(String day, {String? classId}) async {
    final where = StringBuffer('ai_quota_day = ?');
    final args = <Object?>[day];
    if (classId != null && classId.isNotEmpty) {
      where.write(' AND class_id = ?');
      args.add(classId);
    }
    final rows = await _db.query(
      DbSchema.studentsTable,
      columns: ['id', 'ai_quota_used'],
      where: where.toString(),
      whereArgs: args,
    );
    return {
      for (final row in rows)
        row['id']?.toString() ?? '': (row['ai_quota_used'] as num?)?.toInt() ?? 0,
    };
  }

  // ============ 行 <-> Map 转换 ============

  /// DB 行转旧 JSON 历史结构
  static Map<String, dynamic> rowToHistory(Map<String, Object?> row) {
    return {
      'id': row['id']?.toString() ?? '',
      'session_id': row['session_id']?.toString() ?? '',
      'student_id': row['student_id']?.toString() ?? '',
      'student_name': row['student_name']?.toString() ?? '',
      'class_id': row['class_id']?.toString() ?? '',
      'role': row['role']?.toString() ?? '',
      'content': row['content']?.toString() ?? '',
      'model': row['model']?.toString() ?? '',
      'created_at': row['created_at']?.toString() ?? '',
    };
  }

  /// 旧 JSON 历史记录转 DB 行
  static Map<String, Object?> historyToRow(Map<String, dynamic> record) {
    return {
      'id': record['id']?.toString() ?? '',
      'session_id': record['session_id']?.toString(),
      'student_id': record['student_id']?.toString() ?? '',
      'student_name': record['student_name']?.toString() ?? '',
      'class_id': record['class_id']?.toString() ?? '',
      'role': record['role']?.toString() ?? '',
      'content': record['content']?.toString() ?? '',
      'model': record['model']?.toString() ?? '',
      'created_at': record['created_at']?.toString() ??
          DateTime.now().toIso8601String(),
    };
  }

  /// 该字段集合是否包含全部历史列（供导入器校验）
  static bool isKnownHistoryKey(String key) => _historyColumns.contains(key);
}
