import 'dart:convert';

import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../database/app_database.dart';
import '../database/schema.dart';

/// 日志仓库
///
/// 取代两张「只增不改」的小表：
///   - `collect_requests`（收卷请求）  -> category = collect_request
///   - 成绩表的 `submission_id` 幂等键 -> category = submission
///
/// 关键变化：提交幂等不再靠各业务表的部分唯一索引，而是**一次提交一条流水**。
/// 由 `ux_logs_submission`（class_id + submission_id 部分唯一索引）保证：
///   - 同一 submission_id 重复提交时 [tryBeginSubmission] 返回 false
///   - 业务表可以彻底不保存 submission_id
class LogRepository {
  LogRepository(this._database);

  final AppDatabase _database;

  static LogRepository? _instance;

  static LogRepository get instance =>
      _instance ??= LogRepository(AppDatabase.instance);

  Database get _db => _database.db;

  // ============ 通用写入 ============

  /// 追加一条日志
  Future<int> append({
    required String category,
    required String message,
    String level = 'info',
    String? studentId,
    String? classId,
    String? submissionId,
    Map<String, dynamic>? detail,
    DatabaseExecutor? executor,
    DateTime? createdAt,
  }) async {
    return (executor ?? _db).insert(
      DbSchema.logsTable,
      {
        'category': category,
        'level': level,
        'message': message,
        'student_id': _nullIfEmpty(studentId),
        'class_id': _nullIfEmpty(classId),
        'submission_id': _nullIfEmpty(submissionId),
        'detail_json': detail == null ? null : json.encode(detail),
        'created_at': (createdAt ?? DateTime.now()).toIso8601String(),
      },
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
  }

  /// 记录收卷请求（每个学生一条，便于按学生追溯）
  Future<void> logCollectRequest({
    required String classId,
    required List<String> studentIds,
    required String action,
    String message = '',
    String level = 'info',
  }) async {
    if (studentIds.isEmpty) return;
    final now = DateTime.now().toIso8601String();
    await _db.transaction((txn) async {
      final batch = txn.batch();
      for (final studentId in studentIds) {
        batch.insert(DbSchema.logsTable, {
          'category': DbSchema.logCategoryCollectRequest,
          'level': level,
          'message': message.isEmpty ? '收卷请求: $action' : message,
          'student_id': studentId,
          'class_id': classId,
          'submission_id': null,
          'detail_json': json.encode({'action': action}),
          'created_at': now,
        });
      }
      await batch.commit(noResult: true);
    });
  }

  // ============ 提交幂等 ============

  /// 尝试登记一次提交。
  ///
  /// 返回 true 表示「首次提交，可以继续写入业务表」；
  /// 返回 false 表示「该 submission_id 已登记过，属于重复提交」。
  Future<bool> tryBeginSubmission({
    required String classId,
    required String submissionId,
    required String message,
    String? studentId,
    Map<String, dynamic>? detail,
  }) async {
    if (submissionId.isEmpty) return true;
    try {
      final id = await append(
        category: DbSchema.logCategorySubmission,
        message: message,
        studentId: studentId,
        classId: classId,
        submissionId: submissionId,
        detail: detail,
      );
      return id != 0;
    } catch (e) {
      final message = e.toString();
      // 只有唯一索引冲突才是“重复提交”；数据库锁/磁盘错误必须向上抛，
      // 否则调用方会把写入失败误判为幂等命中，导致成绩被静默丢弃。
      if (message.contains('UNIQUE constraint failed')) return false;
      rethrow;
    }
  }

  /// 该 submission_id 是否已登记（替代旧的回读核验）
  Future<bool> hasSubmission(String classId, String submissionId) async {
    if (submissionId.isEmpty) return false;
    final rows = await _db.query(
      DbSchema.logsTable,
      columns: ['id'],
      where: 'category = ? AND class_id = ? AND submission_id = ?',
      whereArgs: [DbSchema.logCategorySubmission, classId, submissionId],
      limit: 1,
    );
    return rows.isNotEmpty;
  }

  /// 读取某次提交的流水（`/api/submission/verify` 用）
  Future<Map<String, dynamic>?> findSubmission(
      String classId, String submissionId) async {
    if (submissionId.isEmpty) return null;
    final rows = await _db.query(
      DbSchema.logsTable,
      where: 'category = ? AND class_id = ? AND submission_id = ?',
      whereArgs: [DbSchema.logCategorySubmission, classId, submissionId],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return rowToLog(rows.first);
  }

  /// 历史成绩补登记（结构重建前调用）
  ///
  /// 旧成绩表的 `submission_id` 被删除后，历史记录无法再按它核验。
  /// 这里按 `class_id + student_id + submit_time` 反推一个稳定键补登记，
  /// 保证 `/api/submission/verify` 对历史数据仍然可用。
  Future<void> backfillSubmissionLogs({
    required String table,
    required String kind,
    DatabaseExecutor? executor,
  }) async {
    final db = executor ?? _db;
    try {
      final rows = await db.query(
        table,
        columns: ['class_id', 'student_id', 'submit_time', 'points', 'score'],
        where: "submit_time IS NOT NULL AND submit_time <> ''",
      );
      final now = DateTime.now().toIso8601String();
      for (final row in rows) {
        final classId = row['class_id']?.toString() ?? '';
        final studentId = row['student_id']?.toString() ?? '';
        final submitTime = row['submit_time']?.toString() ?? '';
        if (classId.isEmpty || studentId.isEmpty || submitTime.isEmpty) continue;
        final submissionId = '${studentId}_${kind}_legacy_$submitTime';
        await db.insert(
          DbSchema.logsTable,
          {
            'category': DbSchema.logCategorySubmission,
            'level': 'info',
            'message': '历史$kind记录补登记',
            'student_id': studentId,
            'class_id': classId,
            'submission_id': submissionId,
            'detail_json': json.encode({
              'kind': kind,
              'score': row['score'],
              'points': row['points'],
              'submit_time': submitTime,
              'backfilled': true,
            }),
            'created_at': submitTime.isEmpty ? now : submitTime,
          },
          conflictAlgorithm: ConflictAlgorithm.ignore,
        );
      }
    } catch (_) {
      // 补登记失败不影响主流程
    }
  }

  // ============ 读取 ============

  /// 按分类读取日志（时间倒序）
  Future<List<Map<String, dynamic>>> byCategory(
    String category, {
    int limit = 200,
  }) async {
    final rows = await _db.query(
      DbSchema.logsTable,
      where: 'category = ?',
      whereArgs: [category],
      orderBy: 'created_at DESC, id DESC',
      limit: limit,
    );
    return rows.map(rowToLog).toList();
  }

  /// 最近日志（教师端排障用）
  Future<List<Map<String, dynamic>>> recent({int limit = 200}) async {
    final rows = await _db.query(
      DbSchema.logsTable,
      orderBy: 'created_at DESC, id DESC',
      limit: limit,
    );
    return rows.map(rowToLog).toList();
  }

  /// 清理早于 [before] 的日志（控制体积）
  Future<int> purgeBefore(DateTime before, {String? category}) async {
    final where = StringBuffer('created_at < ?');
    final args = <Object?>[before.toIso8601String()];
    if (category != null && category.isNotEmpty) {
      where.write(' AND category = ?');
      args.add(category);
    }
    return _db.delete(
      DbSchema.logsTable,
      where: where.toString(),
      whereArgs: args,
    );
  }

  // ============ 行 <-> Map ============

  static Map<String, dynamic> rowToLog(Map<String, Object?> row) {
    final detailRaw = row['detail_json'] as String?;
    Object? detail;
    if (detailRaw != null && detailRaw.trim().isNotEmpty) {
      try {
        detail = json.decode(detailRaw);
      } catch (_) {
        detail = null;
      }
    }
    return {
      'id': row['id'],
      'category': row['category']?.toString() ?? '',
      'level': row['level']?.toString() ?? 'info',
      'message': row['message']?.toString() ?? '',
      'student_id': row['student_id']?.toString() ?? '',
      'class_id': row['class_id']?.toString() ?? '',
      'submission_id': row['submission_id']?.toString() ?? '',
      'detail': detail,
      'created_at': row['created_at']?.toString() ?? '',
    };
  }

  static String? _nullIfEmpty(String? value) {
    if (value == null) return null;
    final trimmed = value.trim();
    return trimmed.isEmpty ? null : trimmed;
  }
}
