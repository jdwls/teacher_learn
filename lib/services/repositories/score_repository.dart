import 'dart:convert';

import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../utils/app_logger.dart';
import '../database/app_database.dart';
import '../database/schema.dart';
import 'log_repository.dart';

/// 成绩 / 积分账本 / 错题仓库
///
/// 取代原来的 5 个按班级存放的 JSON 文件：
///   小测成绩表.json            -> exam_records
///   中英文打字成绩表.json      -> typing_records
///   积分增加详细表.json        -> points_ledger
///   积分调整表.json            -> points_adjustments
///   错题记录.json              -> wrong_questions
///
/// 关键变化：
///   1. 业务表不再保存 `submission_id`：提交幂等由 [LogRepository] 的流水承担
///      （`logs` 表 + 部分唯一索引），见 [insertRecord]。
///   2. 积分汇总只查 points_ledger 一张表（一条窗口函数 SQL 完成去重）。
class ScoreRepository {
  ScoreRepository(this._database);

  final AppDatabase _database;

  static ScoreRepository? _instance;

  static ScoreRepository get instance =>
      _instance ??= ScoreRepository(AppDatabase.instance);

  Database get _db => _database.db;

  LogRepository get _logs => LogRepository(_database);

  /// 每张表实际拥有的列（与 schema 严格一致）
  ///
  /// 之所以按表区分：旧 JSON 各文件的字段并不统一，
  /// 例如打字记录有 `type`/`speed`/`accuracy`，错题记录是嵌套数组，
  /// 若共用一份白名单会写入表中不存在的列而报错。
  static const Map<String, Set<String>> _tableColumns = <String, Set<String>>{
    DbSchema.examRecordsTable: <String>{
      'class_id',
      'student_id',
      'student_name',
      'exam_name',
      'score',
      'points',
      'submit_time',
    },
    DbSchema.typingRecordsTable: <String>{
      'class_id',
      'student_id',
      'student_name',
      'type',
      'speed',
      'accuracy',
      'score',
      'points',
      'elapsed_seconds',
      'correct_chars',
      'total_chars',
      'error_count',
      'submit_time',
    },
    DbSchema.webTaskRecordsTable: <String>{
      'class_id',
      'student_id',
      'student_name',
      'task_name',
      'score',
      'max_score',
      'points',
      'duration_seconds',
      'submit_time',
    },
    DbSchema.pointsLedgerTable: <String>{
      'class_id',
      'student_id',
      'student_name',
      'points',
      'score',
      'source',
      'type',
      'exam_name',
      'date',
    },
    DbSchema.pointsAdjustmentsTable: <String>{
      'class_id',
      'student_id',
      'student_name',
      'delta',
      'reason',
      'date',
    },
    DbSchema.wrongQuestionsTable: <String>{
      'class_id',
      'student_id',
      'student_name',
      'exam_name',
      'wrong_count',
      'total_count',
      'submit_time',
    },
  };

  /// 需要按 JSON 文本存储的列（嵌套数组结构）
  static const Set<String> _jsonColumns = <String>{
    'wrong_questions_json',
  };

  /// 取某张表的列白名单；未知表回退到 exam_records 的集合
  static Set<String> columnsOf(String table) =>
      _tableColumns[table] ?? _tableColumns[DbSchema.examRecordsTable]!;

  /// 旧 JSON 文件名 -> 表名
  static const Map<String, String> legacyFileToTable = <String, String>{
    '小测成绩表.json': DbSchema.examRecordsTable,
    '中英文打字成绩表.json': DbSchema.typingRecordsTable,
    '积分增加详细表.json': DbSchema.pointsLedgerTable,
    '积分调整表.json': DbSchema.pointsAdjustmentsTable,
    '错题记录.json': DbSchema.wrongQuestionsTable,
  };

  /// 参与「班级升级迁移 / 汇总」的全部成绩类表
  ///
  /// 旧 JSON 那 5 张表来自 [legacyFileToTable]；
  /// [DbSchema.webTaskRecordsTable] 没有对应的旧 JSON 文件（v3 新增），
  /// 但它同样按班级归档，班级升级时必须一起迁移。
  static List<String> get migratableTables => <String>[
        ...legacyFileToTable.values,
        DbSchema.webTaskRecordsTable,
      ];

  // ============ 通用读取 ============

  /// 读取某班级某张表的全部记录（按 id 正序，与旧 JSON 数组顺序一致）
  Future<List<Map<String, dynamic>>> recordsOf(
      String classId, String table) async {
    final rows = await _db.query(
      table,
      where: 'class_id = ?',
      whereArgs: [classId],
      orderBy: 'id ASC',
    );
    return rows.map(rowToRecord).toList();
  }

  /// 旧接口兼容：返回 `{'records': [...]}` 结构
  Future<Map<String, dynamic>> recordsDocument(
      String classId, String table) async {
    return {'records': await recordsOf(classId, table)};
  }

  /// 某班级全部成绩类记录（统计页汇总用）
  Future<Map<String, List<Map<String, dynamic>>>> allRecordsOfClass(
      String classId) async {
    final result = <String, List<Map<String, dynamic>>>{};
    for (final table in migratableTables) {
      result[table] = await recordsOf(classId, table);
    }
    return result;
  }

  // ============ 通用写入（幂等） ============

  /// 插入一条记录
  ///
  /// [submissionId] 非空时先到 logs 表登记流水：
  ///   - 首次登记成功 → 写入业务表，返回 true
  ///   - 已登记过     → 视为重复提交，跳过写入并返回 true（幂等命中）
  ///
  /// 返回 true 表示「该记录确实已存在于库中」，语义等价于旧的 `_writeAndVerifyRecord`。
  Future<bool> insertRecord(
    String table,
    String classId,
    Map<String, dynamic> record, {
    String submissionId = '',
  }) async {
    try {
      if (submissionId.isNotEmpty) {
        final firstTime = await _logs.tryBeginSubmission(
          classId: classId,
          submissionId: submissionId,
          message: '提交记录: $table',
          studentId: record['student_id']?.toString(),
          detail: {
            'table': table,
            'score': record['score'],
            'points': record['points'],
            'kind': _kindOfTable(table),
          },
        );
        if (!firstTime) return true; // 重复提交：幂等命中
      }
      await _db.insert(
        table,
        recordToRow(table, classId, record),
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );
      return true;
    } catch (e) {
      AppLogger.log('写入 $table 失败: $e');
      return false;
    }
  }

  /// 批量插入（幂等）
  Future<int> insertRecords(
    String table,
    String classId,
    List<Map<String, dynamic>> records,
  ) async {
    if (records.isEmpty) return 0;
    var inserted = 0;
    await _db.transaction((txn) async {
      final batch = txn.batch();
      for (final record in records) {
        batch.insert(
          table,
          recordToRow(table, classId, record),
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

  /// 该 submission_id 是否已登记（替代旧的回读核验）
  Future<bool> hasSubmission(
          String table, String classId, String submissionId) =>
      _logs.hasSubmission(classId, submissionId);

  /// 表名 -> 提交类型（写进 logs.detail_json，便于核验接口回填）
  static String _kindOfTable(String table) {
    switch (table) {
      case DbSchema.typingRecordsTable:
        return 'typing';
      case DbSchema.examRecordsTable:
        return 'exam';
      default:
        return table;
    }
  }

  /// 删除某班级某张表的全部记录
  Future<void> clearClass(String classId, String table) async {
    await _db.delete(
      table,
      where: 'class_id = ?',
      whereArgs: [classId],
    );
  }

  /// 班级升级：把某班级的记录整体迁移到新班级
  ///
  /// 传入 [executor] 时可与班级/学生迁移放进同一个事务。
  Future<int> moveClassRecords({
    required String oldClassId,
    required String newClassId,
    DatabaseExecutor? executor,
  }) async {
    Future<int> run(DatabaseExecutor txn) async {
      var moved = 0;
      for (final table in migratableTables) {
        final rows = await txn.query(
          table,
          where: 'class_id = ?',
          whereArgs: [oldClassId],
        );
        if (rows.isEmpty) continue;
        final batch = txn.batch();
        for (final row in rows) {
          final values = Map<String, Object?>.from(row)
            ..remove('id')
            ..['class_id'] = newClassId;
          batch.insert(
            table,
            values,
            conflictAlgorithm: ConflictAlgorithm.ignore,
          );
        }
        batch.delete(
          table,
          where: 'class_id = ?',
          whereArgs: [oldClassId],
        );
        await batch.commit(noResult: true);
        moved += rows.length;
      }
      return moved;
    }

    if (executor != null) return run(executor);
    return _db.transaction<int>(run);
  }

  // ============ 积分汇总 ============

  /// 计算某学生在某班级的权威总积分。
  ///
  /// v050 起**只认 [DbSchema.pointsLedgerTable] 一张账本**：小测、打字、网页任务、
  /// 手动调整、兑换消耗全部落这一张表，教师端与学生端读同一个数。
  ///
  /// 每行的语义：
  ///   - `points` 这一次产生（或变化）的积分，兑换消耗为负数；
  ///   - `score`  这一次任务的得分，只用于「同一任务取最高分」的排序；
  ///   - `source` exam / typing / web_task / adjust / exchange。
  ///
  /// 去重口径「同一任务只计最高分那一次」：
  ///   - 小测：按 `exam_name` 分组；
  ///   - 打字：按 `type` 分组（chinese / english，提交载荷不带文章 id）；
  ///   - 网页任务：按 `exam_name`（任务名）分组；
  ///   - 手动调整 / 兑换：每行独立，逐条累加。
  /// 分组键为空的历史行用 `#row-<id>` 兜底，避免把不同任务错误合并成一次。
  /// 注意网页任务的 `type` 恒为 `'web'`、不是任务身份，所以空任务名必须落回
  /// `#row-<id>`；只有打字才用 `type` 当分组键。
  Future<int> studentTotalPoints(String classId, String studentId) async {
    final rows = await _db.rawQuery(
      '''
SELECT SUM(points) AS total FROM (
  SELECT points, ROW_NUMBER() OVER (
    PARTITION BY source,
      CASE
        WHEN source = 'typing' THEN COALESCE(NULLIF(type, ''), '#row-' || id)
        WHEN source = 'adjust' OR source = 'exchange' THEN '#row-' || id
        ELSE COALESCE(NULLIF(exam_name, ''), '#row-' || id)
      END
    ORDER BY score DESC, points DESC, id ASC
  ) AS rn
  FROM ${DbSchema.pointsLedgerTable}
  WHERE class_id = ? AND student_id = ?
) WHERE rn = 1
''',
      [classId, studentId],
    );
    var total = _intOf(rows.isEmpty ? null : rows.first['total']);
    if (total < 0) total = 0;
    return total;
  }

  /// 某班级全体学生的账本总积分（一条 SQL，供教师端切班时整体刷新）。
  Future<Map<String, int>> ledgerTotalsOfClass(String classId) async {
    final rows = await _db.rawQuery(
      '''
SELECT student_id, SUM(points) AS total FROM (
  SELECT student_id, points, ROW_NUMBER() OVER (
    PARTITION BY student_id, source,
      CASE
        WHEN source = 'typing' THEN COALESCE(NULLIF(type, ''), '#row-' || id)
        WHEN source = 'adjust' OR source = 'exchange' THEN '#row-' || id
        ELSE COALESCE(NULLIF(exam_name, ''), '#row-' || id)
      END
    ORDER BY score DESC, points DESC, id ASC
  ) AS rn
  FROM ${DbSchema.pointsLedgerTable}
  WHERE class_id = ?
) WHERE rn = 1 GROUP BY student_id
''',
      [classId],
    );
    final result = <String, int>{};
    for (final row in rows) {
      final studentId = row['student_id']?.toString() ?? '';
      if (studentId.isEmpty) continue;
      final total = _intOf(row['total']);
      result[studentId] = total < 0 ? 0 : total;
    }
    return result;
  }

  /// 直接往账本追加一行（不经过「整班重写旧 JSON」那条路径）。
  ///
  /// [executor] 非空时用调用方的事务，保证「改成绩 + 记账本」在同一事务里。
  Future<int> insertLedgerRow(
    String classId, {
    required String studentId,
    required String studentName,
    required int points,
    required String source,
    double score = 0,
    String? type,
    String? examName,
    Object? date,
    DatabaseExecutor? executor,
  }) {
    final row = recordToRow(DbSchema.pointsLedgerTable, classId, {
      'student_id': studentId,
      'student_name': studentName,
      'points': points,
      'score': score,
      'source': source,
      'type': type,
      'exam_name': examName,
      'date': (date ?? DateTime.now()).toString(),
    });
    return (executor ?? _db).insert(DbSchema.pointsLedgerTable, row);
  }

  static int _intOf(Object? value) {
    if (value is num) return value.toInt();
    return int.tryParse(value?.toString() ?? '') ?? 0;
  }

  /// 某班级某场考试的最高分记录（统计页用）
  Future<Map<String, dynamic>?> bestExamRecord(
      String classId, String studentId, String examName) async {
    final rows = await _db.query(
      DbSchema.examRecordsTable,
      where: 'class_id = ? AND student_id = ? AND exam_name = ?',
      whereArgs: [classId, studentId, examName],
      orderBy: 'score DESC, id ASC',
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return rowToRecord(rows.first);
  }

  // ============ 行 <-> Map 转换 ============

  /// DB 行转旧 JSON 记录结构
  static Map<String, dynamic> rowToRecord(Map<String, Object?> row) {
    final result = <String, dynamic>{};
    for (final entry in row.entries) {
      if (entry.key == 'id') continue;
      if (_jsonColumns.contains(entry.key)) continue;
      result[entry.key] = entry.value;
    }

    // 数值列统一转 num，避免上层 `as int` / `as double` 断言失败
    for (final key in const [
      'points',
      'wrong_count',
      'total_count',
      'elapsed_seconds',
      'correct_chars',
      'total_chars',
      'error_count',
    ]) {
      final value = result[key];
      if (value is num) result[key] = value.toInt();
    }
    for (final key in const ['score', 'speed', 'accuracy', 'delta']) {
      final value = result[key];
      if (value is num) result[key] = value.toDouble();
    }

    // 还原嵌套数组列（错题明细）
    for (final key in _jsonColumns) {
      final raw = row[key] as String?;
      if (raw == null || raw.trim().isEmpty) continue;
      try {
        result[key.replaceAll('_json', '')] = json.decode(raw);
      } catch (_) {
        // 损坏时忽略
      }
    }

    return result;
  }

  /// 旧 JSON 记录转 DB 行（只保留白名单列，其余字段丢弃）
  ///
  /// [table] 决定哪些列可写，避免把表中不存在的列带进 INSERT。
  static Map<String, Object?> recordToRow(
      String table, String classId, Map<String, dynamic> record) {
    final columns = columnsOf(table);
    final row = <String, Object?>{'class_id': classId};
    for (final entry in record.entries) {
      if (!columns.contains(entry.key)) continue;
      if (entry.key == 'class_id') continue;
      row[entry.key] = entry.value;
    }

    // 嵌套数组列（错题明细）序列化为 JSON 文本
    if (table == DbSchema.wrongQuestionsTable) {
      final wrongQuestions = record['wrong_questions'];
      if (wrongQuestions != null) {
        row['wrong_questions_json'] = json.encode(wrongQuestions);
      }
    }

    return row;
  }
}
