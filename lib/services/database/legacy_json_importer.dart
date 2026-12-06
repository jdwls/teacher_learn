import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as path;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../utils/app_logger.dart';
import '../../utils/app_path.dart';
import '../database/app_database.dart';
import '../database/schema.dart';
import '../repositories/ai_repository.dart';
import '../repositories/class_repository.dart';
import '../repositories/exchange_repository.dart';
import '../repositories/score_repository.dart';

/// 一次性旧 JSON 数据导入器
///
/// 把 `information/` 下的业务 JSON 搬进 SQLite：
///   - 每个班级目录下的 use_list.json / 5 个成绩类 JSON
///   - manage/ 下的 points_exchange / exam_control / typing_config /
///     question_bank_config / version_teacher / online_update_config /
///     ai_config / ai_history / ai_quota / schedule
///   - type_articles/ 与 manage/type_articles/ 下的打字文章
///
/// 安全保证：
///   1. 全程单事务，任一失败整体回滚，JSON 原样保留
///   2. 全部使用 `INSERT OR IGNORE` / replace 语义，重复执行不产生重复数据
///   3. 导入成功后把原文件移动到 `information/_legacy_backup_<时间戳>/`（移动不删除）
///   4. 写 `meta.legacy_imported_at` 标记，后续启动直接跳过
class LegacyJsonImporter {
  LegacyJsonImporter._();

  /// 导入结果统计
  static int importedClasses = 0;
  static int importedStudents = 0;
  static int importedRecords = 0;
  static int importedArticles = 0;

  /// 备份目录名
  static String? backupDirPath;

  /// 测试用：覆盖 information 目录，避免测试污染真实数据
  static String? informationDirOverride;

  /// 实际使用的 information 目录
  static String get _informationDirPath =>
      informationDirOverride ?? AppPath.informationDir;

  /// 执行导入（幂等：已导入过则直接返回）
  ///
  /// 返回 true 表示「数据已就绪」（本次导入成功或此前已导入）。
  static Future<bool> runIfNeeded() async {
    final database = AppDatabase.instance;
    try {
      final importedAt =
          await database.readMeta(DbSchema.metaLegacyImportedAt);
      if (importedAt != null && importedAt.isNotEmpty) {
        backupDirPath =
            await database.readMeta(DbSchema.metaLegacyBackupDir);
        AppLogger.log('旧 JSON 数据已导入过（$importedAt），跳过');
        return true;
      }

      final informationDir = Directory(_informationDirPath);
      if (!informationDir.existsSync()) {
        AppLogger.log('information 目录不存在，无需导入');
        await database.writeMeta(
            DbSchema.metaLegacyImportedAt, DateTime.now().toIso8601String());
        return true;
      }

      // 先确定本次导入的备份时间戳，保证 meta 与真实备份目录一致
      final now = DateTime.now();
      final stamp = _timestamp(now);

      await _importAll(database, informationDir, stamp);

      final backupDir = Directory(
          path.join(informationDir.path, '_legacy_backup_$stamp'));

      await database.writeMeta(
          DbSchema.metaLegacyImportedAt, now.toIso8601String());
      await database.writeMeta(
          DbSchema.metaLegacyBackupDir, backupDir.path);
      backupDirPath = backupDir.path;

      AppLogger.log('旧 JSON 导入完成: 班级 $importedClasses / 学生 $importedStudents '
          '/ 记录 $importedRecords / 文章 $importedArticles');
      AppLogger.log('备份目录: ${backupDir.path}');
      return true;
    } catch (e, stack) {
      AppLogger.log('旧 JSON 导入失败，保留原文件: $e');
      AppLogger.log('$stack');
      return false;
    }
  }

  // ============ 主流程 ============

  static Future<void> _importAll(
      AppDatabase database, Directory informationDir, String backupStamp) async {
    // 全部导入动作放在一个事务里，失败整体回滚
    await database.transaction((txn) async {
      await _importClasses(txn, informationDir);
      await _importManageConfigs(txn, informationDir);
      await _importAiData(txn, informationDir);
      await _importTypingArticles(txn, informationDir);
    });

    // 事务提交成功后再移动原文件，避免回滚后数据与文件不一致
    await _moveLegacyFiles(informationDir, backupStamp);
  }

  /// 扫描并导入班级与学生
  static Future<void> _importClasses(
      DatabaseExecutor txn, Directory informationDir) async {
    for (final entity in informationDir.listSync()) {
      if (entity is! Directory) continue;
      final className = path.basename(entity.path);
      // 跳过 manage / type_articles / 备份目录
      if (className == 'manage' ||
          className == 'type_articles' ||
          className.startsWith('_legacy_backup_')) {
        continue;
      }

      final useListFile = File(path.join(entity.path, 'use_list.json'));
      if (!useListFile.existsSync()) continue;

      final data = _readJsonMap(useListFile);
      if (data == null) {
        AppLogger.log('跳过损坏的班级文件: ${useListFile.path}');
        continue;
      }

      final classId = (data['class_id']?.toString().trim().isNotEmpty ?? false)
          ? data['class_id'].toString().trim()
          : className;

      await txn.insert(
        DbSchema.classesTable,
        {'class_id': classId},
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );
      importedClasses++;

      final students = (data['students'] as List<dynamic>?)
              ?.whereType<Map>()
              .map((s) => Map<String, dynamic>.from(s))
              .toList() ??
          <Map<String, dynamic>>[];
      for (final student in students) {
        final row = ClassRepository.studentToRow(classId, student);
        if ((row['id'] as String).isEmpty) continue;
        await txn.insert(
          DbSchema.studentsTable,
          row,
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
        importedStudents++;
      }

      // 该班级目录下的 5 个成绩类 JSON
      for (final entry in ScoreRepository.legacyFileToTable.entries) {
        final file = File(path.join(entity.path, entry.key));
        if (!file.existsSync()) continue;
        final records = _readRecords(file);
        if (records.isEmpty) continue;
        for (final record in records) {
          final submissionId = record['submission_id']?.toString() ?? '';
          // 幂等：成绩表已无 submission_id 唯一索引，这里显式查重
          if (await _recordExists(txn, entry.value, classId, record)) continue;
          await txn.insert(
            entry.value,
            ScoreRepository.recordToRow(entry.value, classId, record),
            conflictAlgorithm: ConflictAlgorithm.ignore,
          );
          // 旧 JSON 的 submission_id 转存为 logs 流水（业务表不再保存该列）
          if (submissionId.isNotEmpty) {
            await _insertSubmissionLog(
              txn,
              classId: classId,
              studentId: record['student_id']?.toString() ?? '',
              submissionId: submissionId,
              kind: _kindOfTable(entry.value),
              score: record['score'],
              points: record['points'],
              submitTime: record['submit_time']?.toString() ?? '',
            );
          }
          importedRecords++;
        }
      }
    }
  }

  /// 导入 information/manage 下的整文档配置
  static Future<void> _importManageConfigs(
      DatabaseExecutor txn, Directory informationDir) async {
    final manageDir = Directory(path.join(informationDir.path, 'manage'));
    if (!manageDir.existsSync()) return;

    // 整文档配置：文件名 -> config_kv key
    const configFiles = <String, String>{
      'exam_control.json': DbSchema.configExamControl,
      'typing_config.json': DbSchema.configTypingConfig,
      'question_bank_config.json': DbSchema.configQuestionBank,
      'version_teacher.json': DbSchema.configTeacherVersion,
      'online_update_config.json': DbSchema.configOnlineUpdate,
      'ai_config.json': DbSchema.configAi,
      'schedule.json': DbSchema.configSchedule,
    };

    for (final entry in configFiles.entries) {
      final file = File(path.join(manageDir.path, entry.key));
      if (!file.existsSync()) continue;
      final data = _readJsonMap(file);
      if (data == null) continue;
      await txn.insert(
        DbSchema.configKvTable,
        {
          'key': entry.value,
          'value_json': json.encode(data),
          'updated_at': DateTime.now().toIso8601String(),
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }

    // 收卷请求（exam_collect.json）→ 写入 logs（原 collect_requests 表已删除）
    final collectFile = File(path.join(manageDir.path, 'exam_collect.json'));
    if (collectFile.existsSync()) {
      final data = _readJsonMap(collectFile);
      final requests = (data?['requests'] as List<dynamic>?) ?? const [];
      for (final raw in requests) {
        if (raw is! Map) continue;
        final studentId = raw['student_id']?.toString() ?? '';
        if (studentId.isEmpty) continue;
        await txn.insert(DbSchema.logsTable, {
          'category': DbSchema.logCategoryCollectRequest,
          'level': 'info',
          'message': '历史收卷请求（迁移自 exam_collect.json）',
          'student_id': studentId,
          'class_id': null,
          'submission_id': null,
          'detail_json': json.encode({'action': 'legacy_import'}),
          'created_at': raw['requested_at']?.toString() ??
              DateTime.now().toIso8601String(),
        });
      }
    }

    // 积分兑换（points_exchange.json）
    final exchangeFile = File(path.join(manageDir.path, 'points_exchange.json'));
    if (exchangeFile.existsSync()) {
      final data = _readJsonMap(exchangeFile);
      if (data != null) {
        final items = (data['items'] as List<dynamic>?) ?? const [];
        for (final raw in items) {
          if (raw is! Map) continue;
          final item = Map<String, dynamic>.from(raw);
          await txn.insert(
            DbSchema.exchangeItemsTable,
            ExchangeRepository.itemToRow(item),
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
        }
        final records =
            (data['exchange_records'] as List<dynamic>?) ?? const [];
        for (final raw in records) {
          if (raw is! Map) continue;
          final record = Map<String, dynamic>.from(raw);
          await txn.insert(DbSchema.exchangeRecordsTable, {
            'student_id': record['student_id']?.toString() ?? '',
            'student_name': record['student_name']?.toString() ?? '',
            'item_id': ExchangeRepository.asInt(record['item_id']),
            'item_name': record['item_name']?.toString() ?? '',
            'points_cost': ExchangeRepository.asInt(record['points_cost']),
            'exchange_time': record['exchange_time']?.toString() ??
                DateTime.now().toIso8601String(),
          });
          importedRecords++;
        }
      }
    }

    // 学生端版本上报（student_versions.json）
    //
    // student_versions 表已删除：版本号只在教师端内存维护（学生端每次
    // /check 上报即刷新）。历史文件只做一次性日志留痕，不再入库。
    final versionsFile =
        File(path.join(manageDir.path, 'student_versions.json'));
    if (versionsFile.existsSync()) {
      final data = _readJsonMap(versionsFile);
      final students =
          (data?['students'] as Map<String, dynamic>?) ?? <String, dynamic>{};
      if (students.isNotEmpty) {
        await txn.insert(DbSchema.logsTable, {
          'category': DbSchema.logCategorySchema,
          'level': 'info',
          'message': '历史学生端版本上报（${students.length} 条，已不再入库）',
          'detail_json': json.encode({
            'source': 'student_versions.json',
            'count': students.length,
          }),
          'created_at': data?['updated_at']?.toString() ??
              DateTime.now().toIso8601String(),
        });
      }
    }
  }

  /// 导入 AI 历史与配额
  static Future<void> _importAiData(
      DatabaseExecutor txn, Directory informationDir) async {
    final manageDir = Directory(path.join(informationDir.path, 'manage'));
    if (!manageDir.existsSync()) return;

    // 历史记录
    final historyFile = File(path.join(manageDir.path, 'ai_history.json'));
    if (historyFile.existsSync()) {
      final records = _readRecords(historyFile);
      for (final record in records) {
        final row = AiRepository.historyToRow(record);
        if ((row['id'] as String).isEmpty) continue;
        await txn.insert(
          DbSchema.aiHistoryTable,
          row,
          conflictAlgorithm: ConflictAlgorithm.ignore,
        );
        importedRecords++;
      }
    }

    // 每日配额（ai_quota.json）→ 并入 students 表（只保留最新日期）
    final quotaFile = File(path.join(manageDir.path, 'ai_quota.json'));
    if (quotaFile.existsSync()) {
      final data = _readJsonMap(quotaFile);
      final quotas = (data?['quotas'] as Map<String, dynamic>?) ??
          <String, dynamic>{};
      // 跨天归零：旧数据只保留日期最大的一天
      String? latestDay;
      for (final day in quotas.keys) {
        if (latestDay == null || day.compareTo(latestDay) > 0) latestDay = day;
      }
      if (latestDay != null) {
        final perStudent = quotas[latestDay];
        if (perStudent is Map) {
          for (final entry in perStudent.entries) {
            await txn.update(
              DbSchema.studentsTable,
              {
                'ai_quota_day': latestDay,
                'ai_quota_used': ExchangeRepository.asInt(entry.value),
              },
              where: 'id = ?',
              whereArgs: [entry.key.toString()],
            );
          }
        }
      }
    }
  }

  /// 导入打字文章（information/type_articles 与 manage/type_articles）
  static Future<void> _importTypingArticles(
      DatabaseExecutor txn, Directory informationDir) async {
    final candidates = <Directory>[
      Directory(path.join(informationDir.path, 'type_articles')),
      Directory(path.join(informationDir.path, 'manage', 'type_articles')),
    ];

    const fileToType = <String, String>{
      'chinese_typing_articles.json': 'chinese',
      'english_typing_articles.json': 'english',
    };

    // 同名文件在多处出现时，以「第一个成功读取」为准，避免重复导入
    final importedTypes = <String>{};

    for (final dir in candidates) {
      if (!dir.existsSync()) continue;
      for (final entry in fileToType.entries) {
        final type = entry.value;
        if (importedTypes.contains(type)) continue;
        final file = File(path.join(dir.path, entry.key));
        if (!file.existsSync()) continue;

        final data = _readJsonValue(file);
        final rawArticles = data is Map
            ? (data['articles'] as List<dynamic>?)
            : (data is List ? data : null);
        if (rawArticles == null) continue;

        var seq = 0;
        for (final raw in rawArticles) {
          if (raw is! Map) continue;
          final article = Map<String, dynamic>.from(raw);
          await txn.insert(
            DbSchema.typingArticlesTable,
            {
              'type': type,
              'seq': seq++,
              'title': article['title']?.toString() ??
                  article['标题']?.toString() ??
                  '',
              'content': article['content']?.toString() ??
                  article['内容']?.toString() ??
                  '',
            },
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
          importedArticles++;
        }
        importedTypes.add(type);
      }
    }
  }

  // ============ 旧文件备份（移动，不删除） ============

  /// 把已导入的旧 JSON 文件移动到备份目录，保留目录结构
  static Future<void> _moveLegacyFiles(
      Directory informationDir, String stamp) async {
    final backupRoot =
        Directory(path.join(informationDir.path, '_legacy_backup_$stamp'));

    // 需要迁移的文件名集合
    final managedFileNames = <String>{
      'use_list.json',
      ...ScoreRepository.legacyFileToTable.keys,
      'exam_control.json',
      'exam_collect.json',
      'points_exchange.json',
      'typing_config.json',
      'question_bank_config.json',
      'version_teacher.json',
      'online_update_config.json',
      'student_versions.json',
      'ai_config.json',
      'ai_history.json',
      'ai_quota.json',
      'schedule.json',
      'chinese_typing_articles.json',
      'english_typing_articles.json',
    };

    try {
      var moved = 0;
      for (final entity in informationDir.listSync(recursive: true)) {
        if (entity is! File) continue;
        final name = path.basename(entity.path);
        // 只搬白名单内的文件，且跳过已生成的备份目录
        if (!managedFileNames.contains(name)) continue;
        if (entity.path.contains('_legacy_backup_')) continue;

        final relative = path.relative(entity.path, from: informationDir.path);
        final target = File(path.join(backupRoot.path, relative));
        final targetDir = Directory(path.dirname(target.path));
        if (!targetDir.existsSync()) {
          targetDir.createSync(recursive: true);
        }
        await entity.rename(target.path);
        moved++;
      }
      if (moved > 0) {
        AppLogger.log('已备份 $moved 个旧 JSON 文件到 ${backupRoot.path}');
      }
    } catch (e) {
      // 备份失败不影响已完成的导入
      AppLogger.log('备份旧 JSON 文件失败（数据已入库，可忽略）: $e');
    }
  }

  // ============ JSON 读取辅助 ============

  /// 判断成绩类记录是否已存在（导入幂等用）
  ///
  /// 成绩表不再有 submission_id，改用业务键判重，保证重复导入不产生重复行：
  ///   - 小测 / 打字 / 错题：student_id + submit_time（+ exam_name / type）
  ///   - 积分调整：student_id + date + delta（无 submit_time）
  static Future<bool> _recordExists(
    DatabaseExecutor txn,
    String table,
    String classId,
    Map<String, dynamic> record,
  ) async {
    final studentId = record['student_id']?.toString() ?? '';
    if (studentId.isEmpty) return false;

    final where = StringBuffer('class_id = ? AND student_id = ?');
    final args = <Object?>[classId, studentId];

    if (table == DbSchema.pointsAdjustmentsTable) {
      final date = record['date']?.toString() ?? '';
      if (date.isEmpty) return false;
      where.write(' AND date = ? AND delta = ?');
      args
        ..add(date)
        ..add(ExchangeRepository.asInt(record['delta']));
    } else {
      final submitTime = record['submit_time']?.toString() ?? '';
      if (submitTime.isEmpty) return false;
      where.write(' AND submit_time = ?');
      args.add(submitTime);
      final examName = record['exam_name']?.toString() ?? '';
      if (examName.isNotEmpty) {
        where.write(' AND exam_name = ?');
        args.add(examName);
      }
      final type = record['type']?.toString() ?? '';
      if (type.isNotEmpty) {
        where.write(' AND type = ?');
        args.add(type);
      }
    }

    final rows = await txn.query(
      table,
      columns: ['id'],
      where: where.toString(),
      whereArgs: args,
      limit: 1,
    );
    return rows.isNotEmpty;
  }

  /// 写入一条提交流水（旧 JSON 的 submission_id 转存到 logs）
  static Future<void> _insertSubmissionLog(
    DatabaseExecutor txn, {
    required String classId,
    required String studentId,
    required String submissionId,
    required String kind,
    Object? score,
    Object? points,
    String submitTime = '',
  }) async {
    await txn.insert(
      DbSchema.logsTable,
      {
        'category': DbSchema.logCategorySubmission,
        'level': 'info',
        'message': '历史提交（迁移自旧 JSON）',
        'student_id': studentId.isEmpty ? null : studentId,
        'class_id': classId,
        'submission_id': submissionId,
        'detail_json': json.encode({
          'kind': kind,
          'score': score,
          'points': points,
          'submit_time': submitTime,
        }),
        'created_at': submitTime.isNotEmpty
            ? submitTime
            : DateTime.now().toIso8601String(),
      },
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
  }

  /// 表名 -> 提交类型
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

  /// 读取 `{"key": ...}` 结构；失败返回 null
  static Map<String, dynamic>? _readJsonMap(File file) {
    final value = _readJsonValue(file);
    if (value is Map<String, dynamic>) return value;
    if (value is Map) return Map<String, dynamic>.from(value);
    return null;
  }

  /// 读取 `{"records": [...]}` 结构；失败返回空列表
  static List<Map<String, dynamic>> _readRecords(File file) {
    final value = _readJsonValue(file);
    if (value is Map && value['records'] is List) {
      return (value['records'] as List)
          .whereType<Map>()
          .map((r) => Map<String, dynamic>.from(r))
          .toList();
    }
    return const [];
  }

  /// 读取并解析 JSON；文件缺失或格式错误返回 null
  static Object? _readJsonValue(File file) {
    try {
      if (!file.existsSync()) return null;
      final content = file.readAsStringSync();
      if (content.trim().isEmpty) return null;
      return json.decode(content);
    } catch (e) {
      AppLogger.log('解析 JSON 失败: ${file.path} -> $e');
      return null;
    }
  }

  /// 生成 `yyyyMMdd_HHmmss` 时间戳
  static String _timestamp(DateTime time) {
    String two(int value) => value.toString().padLeft(2, '0');
    return '${time.year}${two(time.month)}${two(time.day)}'
        '_${two(time.hour)}${two(time.minute)}${two(time.second)}';
  }
}
