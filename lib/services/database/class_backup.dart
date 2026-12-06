import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as path;

import '../../utils/app_logger.dart';
import '../../utils/app_path.dart';
import '../repositories/log_repository.dart';
import 'app_database.dart';
import 'information_backup.dart';
import 'schema.dart';

/// 单班级数据备份
///
/// 用途：删除班级前，把这个班级的全部数据（学生名单 + 成绩 + 打字记录 +
/// 积分账本 + 错题 + AI 对话 + 兑换记录 + 日志）导出成一份 zip。
///
/// 约定：
///   - 备份落在 `信息目录` 之外的 `class_backup/`，**不在软件界面展示**，
///     只在需要人工恢复时由老师自己去文件夹里取。
///   - 打包内容是一个 `class_snapshot.json`，结构见 [_buildSnapshot]。
///   - 备份失败不阻止删除，但会写 logs 留痕（`category = backup`）。
///   - 只保留最近 [keepCount] 份同班级备份，避免无限增长。
class ClassBackup {
  ClassBackup._();

  /// 每个班级保留的备份份数
  static const int keepCount = 10;

  /// 备份文件名前缀
  static const String filePrefix = 'class_backup_';

  /// 测试用：覆盖输出目录
  static String? outputDirOverride;

  /// 备份输出目录（与 information 同级，避免被整库备份重复打包）
  static String get outputDir =>
      outputDirOverride ?? path.join(AppPath.projectRoot, 'class_backup');

  /// 按班级分区、需要一起导出的表（不含 classes / students，那两个单独取）
  static const List<String> classScopedTables = [
    DbSchema.examRecordsTable,
    DbSchema.typingRecordsTable,
    DbSchema.webTaskRecordsTable,
    DbSchema.pointsLedgerTable,
    DbSchema.pointsAdjustmentsTable,
    DbSchema.wrongQuestionsTable,
    DbSchema.aiHistoryTable,
    DbSchema.exchangeRecordsTable,
    DbSchema.logsTable,
  ];

  /// 导出并打包一个班级的数据
  ///
  /// 返回生成的 zip 路径；失败返回 null（调用方自行决定是否继续删除）。
  static Future<String?> exportClass(String classId) async {
    final id = classId.trim();
    if (id.isEmpty) return null;
    Directory? staging;
    try {
      final snapshot = await _buildSnapshot(id);
      final stamp = _timestamp();
      final stagingName = '${_safeName(id)}_$stamp';
      staging = Directory(path.join(
          Directory.systemTemp.path, 'class_backup_staging', stagingName));
      if (staging.existsSync()) staging.deleteSync(recursive: true);
      staging.createSync(recursive: true);

      File(path.join(staging.path, 'class_snapshot.json')).writeAsStringSync(
        const JsonEncoder.withIndent('  ').convert(snapshot),
        flush: true,
      );

      final targetDir = Directory(outputDir)..createSync(recursive: true);
      final zipPath =
          path.join(targetDir.path, '$filePrefix${_slug(id)}_$stamp.zip');
      final ok = await InformationBackup.compressDirectory(
        staging.path,
        zipPath,
        includeBaseDirectory: false,
      );
      if (!ok) {
        AppLogger.log('班级备份打包失败: $id -> $zipPath');
        await _log('班级备份失败', level: 'error',
            detail: {'class_id': id, 'target': zipPath});
        return null;
      }

      final bytes = File(zipPath).lengthSync();
      AppLogger.log('班级已备份: $id -> $zipPath ($bytes 字节)');
      // 注意：日志不能带 class_id —— 删除班级时会按 class_id 清掉 logs，
      // 这条「备份过什么」的记录必须留下来作为事后追溯依据。
      await _log('班级备份完成', detail: {
        'class_id': id,
        'target': zipPath,
        'bytes': bytes,
        'students': snapshot['student_count'],
        'records': snapshot['record_count'],
      });
      await _pruneOldBackups(id);
      return zipPath;
    } catch (e) {
      AppLogger.log('班级备份异常($id): $e');
      return null;
    } finally {
      try {
        if (staging != null && staging.existsSync()) {
          staging.deleteSync(recursive: true);
        }
      } catch (_) {}
    }
  }

  /// 收集一个班级的全部数据（JSON 可序列化）
  static Future<Map<String, dynamic>> _buildSnapshot(String classId) async {
    final db = AppDatabase.instance.db;
    final tables = <String, List<Map<String, dynamic>>>{};
    var recordCount = 0;

    for (final table in classScopedTables) {
      try {
        final rows = await db.query(
          table,
          where: 'class_id = ?',
          whereArgs: [classId],
        );
        tables[table] = rows;
        recordCount += rows.length;
      } catch (e) {
        // 表不存在或结构不符时跳过，不影响其余数据导出
        AppLogger.log('导出 $table 失败（跳过）: $e');
        tables[table] = const [];
      }
    }

    final students = await db.query(
      DbSchema.studentsTable,
      where: 'class_id = ?',
      whereArgs: [classId],
      orderBy: 'rowid ASC',
    );

    return {
      'class_id': classId,
      'exported_at': DateTime.now().toIso8601String(),
      'schema_version': AppDatabase.schemaVersion,
      'student_count': students.length,
      'record_count': recordCount,
      'students': students,
      'tables': tables,
    };
  }

  /// 只保留该班级最近 [keepCount] 份备份
  static Future<void> _pruneOldBackups(String classId) async {
    try {
      final dir = Directory(outputDir);
      if (!dir.existsSync()) return;
      final slug = _slug(classId);
      final backups = dir
          .listSync()
          .whereType<File>()
          .where((f) => path.basename(f.path).startsWith('$filePrefix$slug'))
          .where((f) => path.extension(f.path).toLowerCase() == '.zip')
          .toList()
        ..sort((a, b) => b.statSync().modified.compareTo(a.statSync().modified));
      for (var i = keepCount; i < backups.length; i++) {
        try {
          backups[i].deleteSync();
          AppLogger.log('已清理旧班级备份: ${path.basename(backups[i].path)}');
        } catch (e) {
          AppLogger.log('清理旧班级备份失败: $e');
        }
      }
    } catch (e) {
      AppLogger.log('清理旧班级备份异常: $e');
    }
  }

  static Future<void> _log(
    String message, {
    String level = 'info',
    Map<String, dynamic>? detail,
  }) async {
    try {
      if (!AppDatabase.instance.isOpen) return;
      await LogRepository.instance.append(
        category: DbSchema.logCategoryBackup,
        message: message,
        level: level,
        detail: detail,
      );
    } catch (_) {
      // 日志失败不影响备份
    }
  }

  /// 文件名安全化：去掉 Windows 不允许的字符
  static String _slug(String value) {
    return value
        .replaceAll(RegExp(r'[\\/:*?"<>|\s]'), '_')
        .replaceAll(RegExp(r'_+'), '_');
  }

  static String _safeName(String value) => _slug(value);

  static String _timestamp() {
    final now = DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    return '${now.year}${two(now.month)}${two(now.day)}'
        '_${two(now.hour)}${two(now.minute)}${two(now.second)}';
  }
}
