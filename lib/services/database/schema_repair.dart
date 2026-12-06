import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../utils/app_logger.dart';
import 'schema.dart';

/// 一列的结构信息（来自 `PRAGMA table_info`）
class ColumnInfo {
  const ColumnInfo({
    required this.name,
    required this.type,
    required this.notNull,
    required this.defaultValue,
    required this.pk,
  });

  final String name;
  final String type;
  final bool notNull;
  final String? defaultValue;
  final int pk;

  /// 与另一列结构是否等价（类型比较忽略大小写）
  bool sameAs(ColumnInfo other) =>
      name == other.name &&
      type.toUpperCase() == other.type.toUpperCase() &&
      notNull == other.notNull &&
      (defaultValue ?? '') == (other.defaultValue ?? '') &&
      pk == other.pk;

  String describe() => '$name $type'
      '${notNull ? ' NOT NULL' : ''}'
      '${defaultValue == null ? '' : ' DEFAULT $defaultValue'}'
      '${pk > 0 ? ' PK' : ''}';
}

/// 一张表的索引信息
class IndexInfo {
  const IndexInfo({required this.name, required this.unique});

  final String name;
  final bool unique;

  bool sameAs(IndexInfo other) => name == other.name && unique == other.unique;

  @override
  String toString() => unique ? '$name (UNIQUE)' : name;
}

/// 数据库结构快照：表 -> 列 / 索引
class SchemaSnapshot {
  SchemaSnapshot({required this.columns, required this.indexes});

  final Map<String, List<ColumnInfo>> columns;
  final Map<String, Set<IndexInfo>> indexes;

  Set<String> get tables => columns.keys.toSet();
}

/// 单表结构差异
class TableDiff {
  TableDiff({
    required this.table,
    this.missing = false,
    this.missingColumns = const <String>[],
    this.extraColumns = const <String>[],
    this.changedColumns = const <String>[],
    this.missingIndexes = const <String>[],
    this.extraIndexes = const <String>[],
  });

  final String table;

  /// 整表缺失
  final bool missing;
  final List<String> missingColumns;
  final List<String> extraColumns;
  final List<String> changedColumns;
  final List<String> missingIndexes;
  final List<String> extraIndexes;

  bool get isClean =>
      !missing &&
      missingColumns.isEmpty &&
      extraColumns.isEmpty &&
      changedColumns.isEmpty &&
      missingIndexes.isEmpty &&
      extraIndexes.isEmpty;

  String describe() {
    if (missing) return '$table: 整表缺失';
    final parts = <String>[];
    if (missingColumns.isNotEmpty) parts.add('缺列[${missingColumns.join(',')}]');
    if (extraColumns.isNotEmpty) parts.add('多列[${extraColumns.join(',')}]');
    if (changedColumns.isNotEmpty) parts.add('列定义不符[${changedColumns.join(',')}]');
    if (missingIndexes.isNotEmpty) parts.add('缺索引[${missingIndexes.join(',')}]');
    if (extraIndexes.isNotEmpty) parts.add('多索引[${extraIndexes.join(',')}]');
    return '$table: ${parts.join(' ')}';
  }
}

/// 整体结构差异
class SchemaDiff {
  SchemaDiff({
    required this.missingTables,
    required this.extraTables,
    required this.tableDiffs,
  });

  final List<String> missingTables;
  final List<String> extraTables;
  final List<TableDiff> tableDiffs;

  /// 结构完全一致
  bool get isClean =>
      missingTables.isEmpty &&
      extraTables.isEmpty &&
      tableDiffs.every((d) => d.isClean);

  /// 存在需要重建/补齐的差异
  bool get needsRepair => !isClean;

  List<String> get problems => <String>[
        for (final table in missingTables) '$table: 整表缺失',
        for (final table in extraTables) '$table: 多余表（将被删除）',
        for (final diff in tableDiffs)
          if (!diff.isClean) diff.describe(),
      ];

  String describe() =>
      isClean ? '结构一致' : problems.join('; ');
}

/// 数据库结构自检与重建
///
/// 需求：初始化数据库时比对实际结构与 [DbSchema] 是否完全一致；
///   - 不一致 → 按 [DbSchema.createStatements] 重建（数据按同名同列迁移）
///   - 一致   → 不做任何结构操作（由调用方继续做 information 备份）
///
/// 重建策略（SQLite 不支持 DROP COLUMN 的旧版本也能工作）：
///   1. `CREATE TABLE <name>__new (...)` 建新表
///   2. `INSERT INTO new (交集列) SELECT 交集列 FROM old`（只迁移仍然存在的列）
///   3. `DROP TABLE old` → `ALTER TABLE new RENAME TO old`
///   4. 按定义重建索引
///
/// 被删除的列（如 extra_json / submission_id）按需求丢弃，不做额外搬运。
class SchemaRepair {
  SchemaRepair._();

  /// 重建时使用的临时表后缀
  static const String _tempSuffix = '__new';

  /// 读取当前数据库的结构快照
  static Future<SchemaSnapshot> snapshot(Database db) async {
    final tableRows = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'table' "
      "AND name NOT LIKE 'sqlite_%' ORDER BY name",
    );

    final columns = <String, List<ColumnInfo>>{};
    final indexes = <String, Set<IndexInfo>>{};

    for (final row in tableRows) {
      final table = row['name'] as String;
      if (table.endsWith(_tempSuffix)) continue;

      final infoRows = await db.rawQuery('PRAGMA table_info("$table")');
      columns[table] = infoRows
          .map((r) => ColumnInfo(
                name: r['name']?.toString() ?? '',
                type: r['type']?.toString() ?? '',
                notNull: (r['notnull'] as num?)?.toInt() == 1,
                defaultValue: r['dflt_value']?.toString(),
                pk: (r['pk'] as num?)?.toInt() ?? 0,
              ))
          .toList();

      final indexRows = await db.rawQuery('PRAGMA index_list("$table")');
      final set = <IndexInfo>{};
      for (final indexRow in indexRows) {
        final name = indexRow['name']?.toString() ?? '';
        // sqlite_autoindex_* 是主键/唯一约束自动生成的内部索引，不参与比对
        if (name.isEmpty || name.startsWith('sqlite_autoindex_')) continue;
        set.add(IndexInfo(
          name: name,
          unique: (indexRow['unique'] as num?)?.toInt() == 1,
        ));
      }
      indexes[table] = set;
    }

    return SchemaSnapshot(columns: columns, indexes: indexes);
  }

  /// 解析 [DbSchema.createStatements] 得到「期望结构」
  static Future<SchemaSnapshot> expectedSnapshot(Database db) async {
    // 在独立的内存库里跑一遍建表语句，避免手写解析 CREATE TABLE 文本
    final temp = await databaseFactory.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(singleInstance: false),
    );
    try {
      for (final statement in DbSchema.createStatements) {
        await temp.execute(statement);
      }
      return await snapshot(temp);
    } finally {
      await temp.close();
    }
  }

  /// 比对实际结构与期望结构
  static SchemaDiff diff(SchemaSnapshot actual, SchemaSnapshot expected) {
    final missingTables = <String>[];
    final extraTables = <String>[];
    final tableDiffs = <TableDiff>[];

    for (final table in expected.tables) {
      if (!actual.columns.containsKey(table)) {
        missingTables.add(table);
      }
    }
    for (final table in actual.tables) {
      if (!expected.columns.containsKey(table)) {
        extraTables.add(table);
      }
    }

    for (final table in expected.tables) {
      final actualColumns = actual.columns[table];
      final expectedColumns = expected.columns[table];
      if (actualColumns == null || expectedColumns == null) continue;

      final actualByName = {for (final c in actualColumns) c.name: c};
      final expectedByName = {for (final c in expectedColumns) c.name: c};

      final missing = <String>[];
      final changed = <String>[];
      for (final entry in expectedByName.entries) {
        final current = actualByName[entry.key];
        if (current == null) {
          missing.add(entry.key);
        } else if (!current.sameAs(entry.value)) {
          changed.add(entry.key);
        }
      }
      final extra = actualByName.keys
          .where((name) => !expectedByName.containsKey(name))
          .toList();

      final actualIndexes = actual.indexes[table] ?? const <IndexInfo>{};
      final expectedIndexes = expected.indexes[table] ?? const <IndexInfo>{};
      final missingIndexes = expectedIndexes
          .where((e) => !actualIndexes.any((a) => a.sameAs(e)))
          .map((e) => e.toString())
          .toList();
      final extraIndexes = actualIndexes
          .where((a) => !expectedIndexes.any((e) => e.sameAs(a)))
          .map((e) => e.toString())
          .toList();

      tableDiffs.add(TableDiff(
        table: table,
        missingColumns: missing,
        extraColumns: extra,
        changedColumns: changed,
        missingIndexes: missingIndexes,
        extraIndexes: extraIndexes,
      ));
    }

    return SchemaDiff(
      missingTables: missingTables,
      extraTables: extraTables,
      tableDiffs: tableDiffs,
    );
  }

  /// 比对当前数据库与 [DbSchema] 的结构
  static Future<SchemaDiff> verify(Database db) async {
    final actual = await snapshot(db);
    final expected = await expectedSnapshot(db);
    return diff(actual, expected);
  }

  // ============ 重建 ============

  /// 被删列 → 新列的数据迁移表达式
  ///
  /// 需求 10：`typing_records.extra_json` 里的 4 个键值对拆成独立列。
  /// 重建时新表没有 extra_json，这里用 [json_extract] 把值搬到新列，
  /// 保证「删列」与「拆列」在一次重建里完成，数据不丢。
  static const Map<String, Map<String, String>> _columnMigration = {
    DbSchema.typingRecordsTable: <String, String>{
      'elapsed_seconds': r"json_extract(extra_json, '$.elapsed_seconds')",
      'correct_chars': r"json_extract(extra_json, '$.correct_chars')",
      'total_chars': r"json_extract(extra_json, '$.total_chars')",
      'error_count': r"json_extract(extra_json, '$.error_count')",
    },
  };

  /// 按 [DbSchema] 重建结构与期望不一致的表
  ///
  /// 返回实际重建的表名列表（空列表表示无需重建）。
  ///
  /// [beforeRebuild] 在关闭外键之后、建表/重建之前执行，供调用方在
  /// 结构变化前抢救数据（此时缺失表已创建，可安全写入 logs 等新表）。
  ///
  /// 说明：重建过程会 `DROP TABLE`，若 `PRAGMA foreign_keys` 为 ON，
  /// 被引用表（classes）无法删除，因此整个重建期间临时关闭外键检查。
  static Future<List<String>> rebuild(
    Database db,
    SchemaDiff diff, {
    Future<void> Function(Database db)? beforeRebuild,
  }) async {
    final rebuilt = <String>[];

    await db.execute('PRAGMA foreign_keys = OFF');
    try {
      await db.transaction((txn) async {
        // 1. 先建缺失的表（如新增的 logs），后续抢救步骤才能写入
        for (final table in diff.missingTables) {
          final statements = DbSchema.statementsByTable[table];
          if (statements == null || statements.isEmpty) continue;
          await _createTableAndIndexes(txn, statements);
          AppLogger.log('结构重建: 新建缺失表 $table');
          rebuilt.add(table);
        }
      });

      if (beforeRebuild != null) {
        await beforeRebuild(db);
      }

      await db.transaction((txn) async {
        // 2. 删多余表（如 collect_requests / student_versions / ai_quota）
        for (final table in diff.extraTables) {
          await txn.execute('DROP TABLE IF EXISTS "$table"');
          AppLogger.log('结构重建: 删除多余表 $table');
          rebuilt.add(table);
        }

        // 3. 逐表重建：缺列 / 多列 / 列定义不符 / 索引不符
        for (final tableDiff in diff.tableDiffs) {
          if (tableDiff.isClean) continue;
          final table = tableDiff.table;
          final statements = DbSchema.statementsByTable[table];
          if (statements == null || statements.isEmpty) continue;

          final exists = await _tableExists(txn, table);
          if (!exists) {
            // 整表缺失：直接按定义创建
            await _createTableAndIndexes(txn, statements);
            AppLogger.log('结构重建: 新建表 $table');
            rebuilt.add(table);
            continue;
          }

          // 纯索引差异（列完全一致）→ 只补/删索引，不动数据
          final onlyIndexDiff = tableDiff.missingColumns.isEmpty &&
              tableDiff.extraColumns.isEmpty &&
              tableDiff.changedColumns.isEmpty;
          if (onlyIndexDiff) {
            await _syncIndexes(txn, statements);
            AppLogger.log('结构重建: 修正索引 $table');
            rebuilt.add(table);
            continue;
          }

          await _rebuildTable(txn, table, statements, tableDiff);
          AppLogger.log('结构重建: 重建表 $table');
          rebuilt.add(table);
        }
      });
    } finally {
      await db.execute('PRAGMA foreign_keys = ON');
    }

    return rebuilt;
  }

  /// 重建单表：建新表 → 迁移交集列 → 删旧表 → 改名 → 重建索引
  static Future<void> _rebuildTable(
    DatabaseExecutor txn,
    String table,
    List<String> statements,
    TableDiff diff,
  ) async {
    final createTable = statements.first;
    final indexStatements = statements.skip(1).toList();
    final tempTable = '$table$_tempSuffix';

    // 旧表的真实列（用于求交集，避免写入不存在的列）
    final oldInfoRows = await txn.rawQuery('PRAGMA table_info("$table")');
    final oldColumns =
        oldInfoRows.map((r) => r['name']?.toString() ?? '').toSet();

    // 建临时表：把 CREATE TABLE <table> 改成 CREATE TABLE <table>__new
    final tempCreate = createTable.replaceFirst(
      RegExp('CREATE\\s+TABLE\\s+$table\\b', caseSensitive: false),
      'CREATE TABLE $tempTable',
    );
    await txn.execute('DROP TABLE IF EXISTS "$tempTable"');
    await txn.execute(tempCreate);

    // 新表的列（交集才能直接搬运；新列按 [_columnMigration] 从旧列取值）
    final newInfoRows = await txn.rawQuery('PRAGMA table_info("$tempTable")');
    final newColumns =
        newInfoRows.map((r) => r['name']?.toString() ?? '').toList();

    final targetColumns = <String>[];
    final sourceExpressions = <String>[];
    for (final column in newColumns) {
      if (oldColumns.contains(column)) {
        targetColumns.add(column);
        sourceExpressions.add('"$column"');
        continue;
      }
      final expression = _columnMigration[table]?[column];
      if (expression != null && oldColumns.contains('extra_json')) {
        targetColumns.add(column);
        sourceExpressions.add(expression);
      }
    }

    if (targetColumns.isNotEmpty) {
      final columnList = targetColumns.map((c) => '"$c"').join(', ');
      final selectList = sourceExpressions.join(', ');
      await txn.execute(
        'INSERT INTO "$tempTable" ($columnList) SELECT $selectList FROM "$table"',
      );
    }

    await txn.execute('DROP TABLE "$table"');
    await txn.execute('ALTER TABLE "$tempTable" RENAME TO "$table"');

    // 旧索引随旧表一起被删除，这里按定义重建
    for (final statement in indexStatements) {
      await txn.execute(statement);
    }

    if (diff.extraColumns.isNotEmpty) {
      AppLogger.log('结构重建: $table 丢弃列 ${diff.extraColumns.join(',')}');
    }
    if (diff.missingColumns.isNotEmpty) {
      AppLogger.log('结构重建: $table 新增列 ${diff.missingColumns.join(',')}');
    }
  }

  /// 按定义同步索引（列结构一致时）
  static Future<void> _syncIndexes(
    DatabaseExecutor txn,
    List<String> statements,
  ) async {
    for (final statement in statements.skip(1)) {
      final name = _indexNameOf(statement);
      if (name == null) continue;
      await txn.execute('DROP INDEX IF EXISTS "$name"');
      await txn.execute(statement);
    }
  }

  /// 从 `CREATE [UNIQUE] INDEX <name> ON ...` 提取索引名
  static String? _indexNameOf(String statement) {
    final match = RegExp(r'^CREATE\s+(?:UNIQUE\s+)?INDEX\s+(\w+)',
            caseSensitive: false)
        .firstMatch(statement.trim());
    return match?.group(1);
  }

  /// 按定义建表并建索引（表已存在时先删，保证结构正确）
  static Future<void> _createTableAndIndexes(
    DatabaseExecutor txn,
    List<String> statements,
  ) async {
    await txn.execute(statements.first);
    for (final statement in statements.skip(1)) {
      await txn.execute(statement);
    }
  }

  static Future<bool> _tableExists(DatabaseExecutor txn, String table) async {
    final rows = await txn.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'table' AND name = ?",
      [table],
    );
    return rows.isNotEmpty;
  }
}
