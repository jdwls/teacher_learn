import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as path;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../utils/app_logger.dart';
import '../../utils/app_path.dart';
import 'schema.dart';
import 'schema_repair.dart';

/// 教师端 SQLite 数据库访问入口
///
/// 职责：
///   1. 初始化 FFI（桌面端）并打开 `information/teacher.db`
///   2. 统一 PRAGMA（WAL / busy_timeout / foreign_keys）
///   3. 建表与版本升级
///   4. 提供事务助手 [transaction]
///
/// 测试可通过 [overridePath] 指向临时文件，或用 [openInMemory] 使用内存库。
class AppDatabase {
  AppDatabase._();

  static final AppDatabase instance = AppDatabase._();

  /// 当前结构版本号，变更表结构时必须 +1 并同步 [migrations] 中的升级语句
  ///
  /// v1 → v2（2026-11-15）：
  ///   - 删除 `extra_json` 兜底列（字段全部显式建列）
  ///   - 删除成绩表的 `submission_id`（幂等改由 logs 表承担）
  ///   - 删除 `collect_requests` / `student_versions` / `ai_quota` 三张表
  ///   - `ai_quota` 并入 students（ai_quota_day / ai_quota_used）
  ///   - `typing_records.extra_json` 拆成 4 个显式列
  ///   - `classes` 去掉 created_at / updated_at
  ///   - 新增 `logs` 表
  ///
  /// v2 → v3（2026-11-28）：
  ///   - 新增 `web_task_records` 表（学生端「任务测试」网页回传的成绩）
  ///
  /// 注意：v2 之后的结构变更不再手写 ALTER，统一由 [SchemaRepair] 在
  /// 启动自检（`main.dart` 的 `_initDatabase`）与升级时按 [DbSchema]
  /// 比对后补建缺失的表/列，所以 [schemaVersion] 的提升只用于记录意图。
  static const int schemaVersion = 4;

  /// 数据库文件名
  static const String fileName = 'teacher.db';

  Database? _db;

  /// 测试用：覆盖数据库文件绝对路径
  String? overridePath;

  /// 测试用：使用内存数据库（不落盘）
  bool useInMemory = false;

  /// 是否已打开
  bool get isOpen => _db != null;

  /// 当前数据库实例；未打开时抛出 [StateError]
  Database get db {
    final database = _db;
    if (database == null) {
      throw StateError('AppDatabase 尚未打开，请先调用 AppDatabase.instance.open()');
    }
    return database;
  }

  /// 数据库文件路径（未打开时按 AppPath 推算）
  String get databasePath =>
      overridePath ?? path.join(AppPath.informationDir, fileName);

  /// 打开数据库（幂等）
  Future<Database> open() async {
    final existing = _db;
    if (existing != null) return existing;

    _ensureFactoryInitialized();

    final dbPath = useInMemory ? inMemoryDatabasePath : databasePath;
    if (!useInMemory) {
      final dir = Directory(path.dirname(dbPath));
      if (!dir.existsSync()) {
        dir.createSync(recursive: true);
      }
    }

    final database = await databaseFactory.openDatabase(
      dbPath,
      options: OpenDatabaseOptions(
        version: schemaVersion,
        onConfigure: (db) async {
          // 注意：SQLite 在事务内会静默忽略 `PRAGMA foreign_keys`。
          // onUpgrade 跑在事务里，且 v2 迁移需要 DROP 被 students 引用的
          // classes 表（DROP 会触发 ON DELETE CASCADE 清空学生），
          // 因此外键检查延后到 onOpen（迁移已提交）再打开。
          await db.execute('PRAGMA foreign_keys = OFF');
        },
        onCreate: (db, version) async {
          for (final statement in DbSchema.createStatements) {
            await db.execute(statement);
          }
          AppLogger.log('数据库已创建: $dbPath (schema v$version)');
        },
        onUpgrade: (db, oldVersion, newVersion) async {
          await DbMigrations.upgrade(db, oldVersion, newVersion);
        },
        onOpen: (db) async {
          // WAL 提升并发读写表现；busy_timeout 避免多实例/多事务直接报 database is locked
          await db.execute('PRAGMA journal_mode = WAL');
          await db.execute('PRAGMA synchronous = NORMAL');
          await db.execute('PRAGMA busy_timeout = 5000');
          // 迁移/建表完成后才启用外键（见 onConfigure 的说明）
          await db.execute('PRAGMA foreign_keys = ON');
        },
      ),
    );

    _db = database;
    AppLogger.log('数据库已打开: $dbPath');
    return database;
  }

  /// 在一个事务内执行 [action]
  Future<T> transaction<T>(Future<T> Function(Transaction txn) action) {
    return db.transaction<T>(action);
  }

  /// 读取 meta 表的值
  Future<String?> readMeta(String key) async {
    final rows = await db.query(
      DbSchema.metaTable,
      columns: ['value'],
      where: 'key = ?',
      whereArgs: [key],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return rows.first['value'] as String?;
  }

  /// 写入 meta 表的值
  Future<void> writeMeta(String key, String value) async {
    await db.insert(
      DbSchema.metaTable,
      {'key': key, 'value': value},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  /// 关闭数据库
  Future<void> close() async {
    final database = _db;
    _db = null;
    if (database == null) return;
    await database.close();
    AppLogger.log('数据库已关闭');
  }

  /// 初始化 sqflite FFI（桌面端必需，重复调用安全）
  static bool _ffiInitialized = false;

  static void _ensureFactoryInitialized() {
    if (_ffiInitialized) return;
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    _ffiInitialized = true;
  }

  /// 显式初始化 FFI，供测试或非 Flutter 环境调用
  static void initFfi() => _ensureFactoryInitialized();
}

/// 数据库结构升级
class DbMigrations {
  DbMigrations._();

  /// 按版本逐级升级
  ///
  /// v1 → v2 不做手写 ALTER：统一交给 [SchemaRepair] 按 [DbSchema] 比对后重建，
  /// 这样「版本迁移」与「启动自检」共用同一份结构定义，不会出现两套脚本。
  static Future<void> upgrade(
      Database db, int oldVersion, int newVersion) async {
    AppLogger.log('数据库升级: v$oldVersion -> v$newVersion');

    if (oldVersion < 1) {
      for (final statement in DbSchema.createStatements) {
        await db.execute(statement);
      }
      return;
    }

    if (oldVersion < 2) {
      await _migrateToV2(db);
    }

    if (oldVersion < 3) {
      // v3 只是新增 web_task_records：与 v2 相同，交给 SchemaRepair 按
      // DbSchema 比对后补建，避免再写一套手写 DDL。
      await _migrateStructureToLatest(db, 'v3');
    }

    if (oldVersion < 4) {
      // v4 让积分只认 points_ledger 一张账本：
      //   - points_ledger 新增 score 列（去重取最高分要用）；
      //   - points_exchange_records 新增 class_id 列（兑换按班级隔离）。
      // 结构由 SchemaRepair 补齐，数据重建在 HttpServerService 启动时做。
      await _migrateStructureToLatest(db, 'v4');
    }
  }

  /// 按 [DbSchema] 补齐缺失的表 / 列（v2 之后的结构升级共用入口）
  static Future<void> _migrateStructureToLatest(
      Database db, String versionLabel) async {
    final diff = await SchemaRepair.verify(db);
    if (!diff.needsRepair) {
      AppLogger.log('$versionLabel 迁移: 结构已符合预期，无需重建');
      return;
    }
    AppLogger.log('$versionLabel 迁移: 检测到结构差异 -> ${diff.describe()}');
    await SchemaRepair.rebuild(db, diff);
    AppLogger.log('$versionLabel 迁移完成');
  }

  /// v2：结构精简（删列 / 删表 / 拆列 / 新增 logs）
  static Future<void> _migrateToV2(Database db) async {
    final diff = await SchemaRepair.verify(db);
    if (!diff.needsRepair) {
      AppLogger.log('v2 迁移: 结构已符合预期，无需重建');
      return;
    }
    AppLogger.log('v2 迁移: 检测到结构差异 -> ${diff.describe()}');

    await SchemaRepair.rebuild(
      db,
      diff,
      beforeRebuild: (database) async {
        // 成绩表即将丢掉 submission_id，先把历史记录补登记成 logs 流水，
        // 保证老数据的「已落库核验」不失效。
        await _backfillSubmissionLogs(database,
            table: DbSchema.examRecordsTable, kind: 'exam');
        await _backfillSubmissionLogs(database,
            table: DbSchema.typingRecordsTable, kind: 'typing');
        await database.insert(DbSchema.logsTable, {
          'category': DbSchema.logCategorySchema,
          'level': 'info',
          'message': 'v2 结构迁移: ${diff.describe()}',
          'detail_json': json.encode({'problems': diff.problems}),
          'created_at': DateTime.now().toIso8601String(),
        });
      },
    );
    AppLogger.log('v2 迁移完成');
  }

  /// 把旧成绩记录补登记成 logs 提交流水
  ///
  /// 旧表被重建后不再有 submission_id，这里按
  /// `class_id + student_id + submit_time` 反推稳定键，保证核验接口仍可命中。
  static Future<void> _backfillSubmissionLogs(
    Database db, {
    required String table,
    required String kind,
  }) async {
    try {
      final rows = await db.query(
        table,
        columns: ['class_id', 'student_id', 'submit_time', 'points', 'score'],
        where: "submit_time IS NOT NULL AND submit_time <> ''",
      );
      if (rows.isEmpty) return;
      final batch = db.batch();
      for (final row in rows) {
        final classId = row['class_id']?.toString() ?? '';
        final studentId = row['student_id']?.toString() ?? '';
        final submitTime = row['submit_time']?.toString() ?? '';
        if (classId.isEmpty || studentId.isEmpty || submitTime.isEmpty) continue;
        batch.insert(
          DbSchema.logsTable,
          {
            'category': DbSchema.logCategorySubmission,
            'level': 'info',
            'message': '历史$kind记录补登记',
            'student_id': studentId,
            'class_id': classId,
            'submission_id': '${studentId}_${kind}_legacy_$submitTime',
            'detail_json': json.encode({
              'kind': kind,
              'score': row['score'],
              'points': row['points'],
              'submit_time': submitTime,
              'backfilled': true,
            }),
            'created_at': submitTime,
          },
          conflictAlgorithm: ConflictAlgorithm.ignore,
        );
      }
      await batch.commit(noResult: true);
      AppLogger.log('v2 迁移: 补登记历史$kind流水 ${rows.length} 条');
    } catch (e) {
      AppLogger.log('v2 迁移: 补登记历史$kind流水失败（忽略）: $e');
    }
  }
}
