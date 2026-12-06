import 'dart:convert';

import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../utils/app_logger.dart';
import '../database/app_database.dart';
import '../database/schema.dart';

/// 整文档配置仓库
///
/// 原来 information/manage 下这些文件的代码模式都是
/// 「整体读 → 改字段 → 整体写」，因此统一用 `config_kv` 表存 JSON 文档，
/// 既消除散落文件，又把风险与改动量压到最小。
///
/// 迁移来源（旧文件）：
///   exam_control.json / typing_config.json / question_bank_config.json /
///   version_teacher.json / online_update_config.json / ai_config.json /
///   schedule.json
class ConfigRepository {
  ConfigRepository(this._database);

  final AppDatabase _database;

  static ConfigRepository? _instance;

  /// 全局单例（依赖 AppDatabase.instance）
  static ConfigRepository get instance =>
      _instance ??= ConfigRepository(AppDatabase.instance);

  Database get _db => _database.db;

  /// 读取整文档配置；不存在或解析失败返回 null
  Future<Map<String, dynamic>?> read(String key) async {
    try {
      final rows = await _db.query(
        DbSchema.configKvTable,
        columns: ['value_json'],
        where: 'key = ?',
        whereArgs: [key],
        limit: 1,
      );
      if (rows.isEmpty) return null;
      final raw = rows.first['value_json'] as String?;
      if (raw == null || raw.trim().isEmpty) return null;
      final decoded = json.decode(raw);
      if (decoded is Map<String, dynamic>) return decoded;
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
      return null;
    } catch (e) {
      AppLogger.log('读取配置 $key 失败: $e');
      return null;
    }
  }

  /// 读取整文档配置，不存在时返回 [fallback]
  Future<Map<String, dynamic>> readOr(
      String key, Map<String, dynamic> fallback) async {
    final data = await read(key);
    if (data == null) return Map<String, dynamic>.from(fallback);
    return data;
  }

  /// 覆盖写入整文档配置
  Future<bool> write(String key, Map<String, dynamic> value) async {
    try {
      await _db.insert(
        DbSchema.configKvTable,
        {
          'key': key,
          'value_json': json.encode(value),
          'updated_at': DateTime.now().toIso8601String(),
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      return true;
    } catch (e) {
      AppLogger.log('写入配置 $key 失败: $e');
      return false;
    }
  }

  /// 增量更新：读取现有文档 → 合并 [patch] → 写回。
  /// 返回更新后的完整文档。
  Future<Map<String, dynamic>> merge(
      String key, Map<String, dynamic> patch) async {
    final current = await readOr(key, <String, dynamic>{});
    final merged = <String, dynamic>{...current, ...patch};
    merged['updated_at'] = DateTime.now().toIso8601String();
    await write(key, merged);
    return merged;
  }

  /// 删除配置
  Future<void> delete(String key) async {
    await _db.delete(
      DbSchema.configKvTable,
      where: 'key = ?',
      whereArgs: [key],
    );
  }

  /// 是否存在该配置
  Future<bool> contains(String key) async {
    final rows = await _db.query(
      DbSchema.configKvTable,
      columns: ['key'],
      where: 'key = ?',
      whereArgs: [key],
      limit: 1,
    );
    return rows.isNotEmpty;
  }
}
