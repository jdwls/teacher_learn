import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../utils/app_logger.dart';
import '../database/app_database.dart';
import '../database/schema.dart';

/// 积分兑换仓库
///
/// 取代 `information/manage/points_exchange.json`：
///   items             -> points_exchange_items
///   exchange_records  -> points_exchange_records
///
/// 兑换流程（扣库存 + 写记录 + 回写学生积分）在单事务内完成，
/// 不再依赖旧的 `_pointsExchangeLock` + 手工回滚。
class ExchangeRepository {
  ExchangeRepository(this._database);

  final AppDatabase _database;

  static ExchangeRepository? _instance;

  static ExchangeRepository get instance =>
      _instance ??= ExchangeRepository(AppDatabase.instance);

  Database get _db => _database.db;

  // ============ 商品 ============

  /// 全部商品（按 id 正序）
  Future<List<Map<String, dynamic>>> items() async {
    final rows = await _db.query(
      DbSchema.exchangeItemsTable,
      orderBy: 'id ASC',
    );
    return rows.map(itemFromRow).toList();
  }

  /// 用 [items] 整体替换商品清单
  Future<void> replaceItems(List<Map<String, dynamic>> items) async {
    await _db.transaction((txn) async {
      await txn.delete(DbSchema.exchangeItemsTable);
      final batch = txn.batch();
      for (final item in items) {
        batch.insert(
          DbSchema.exchangeItemsTable,
          itemToRow(item),
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
      await batch.commit(noResult: true);
    });
  }

  // ============ 兑换记录 ============

  /// 兑换记录（按时间正序，与旧 JSON 一致）
  Future<List<Map<String, dynamic>>> records() async {
    final rows = await _db.query(
      DbSchema.exchangeRecordsTable,
      orderBy: 'id ASC',
    );
    return rows.map(recordFromRow).toList();
  }

  /// 某学生的兑换记录
  Future<List<Map<String, dynamic>>> recordsOfStudent(String studentId) async {
    final rows = await _db.query(
      DbSchema.exchangeRecordsTable,
      where: 'student_id = ?',
      whereArgs: [studentId],
      orderBy: 'id ASC',
    );
    return rows.map(recordFromRow).toList();
  }

  /// 某学生累计兑换消耗的积分（按班级隔离）
  ///
  /// v050 起兑换消耗同时写进 points_ledger（负数行），这里保留成独立查询，
  /// 供兑换记录页展示「已花掉多少」，不再参与总积分计算。
  Future<int> totalCostOfStudent(String classId, String studentId) async {
    final rows = await _db.rawQuery(
      'SELECT SUM(points_cost) AS total FROM ${DbSchema.exchangeRecordsTable} '
      'WHERE class_id = ? AND student_id = ?',
      [classId, studentId],
    );
    final value = rows.isEmpty ? null : rows.first['total'];
    if (value is num) return value.toInt();
    return int.tryParse(value?.toString() ?? '') ?? 0;
  }

  // ============ 兑换事务 ============

  /// 执行一次兑换（单事务：校验 → 扣库存 → 写记录 → 回写学生积分）
  ///
  /// 返回错误信息，null 表示成功。
  Future<String?> redeem({
    required String classId,
    required String studentId,
    required String studentName,
    required int itemId,
    required int remainingPoints,
    required DateTime exchangeTime,
  }) async {
    return _db.transaction<String?>((txn) async {
      final itemRows = await txn.query(
        DbSchema.exchangeItemsTable,
        where: 'id = ?',
        whereArgs: [itemId],
        limit: 1,
      );
      if (itemRows.isEmpty) return '兑换商品不存在';

      final item = itemRows.first;
      final enabled = item['enabled'];
      if (enabled != 1 && enabled != true) return '该商品已下架';

      final stock = (item['stock'] as num?)?.toInt() ?? 0;
      final cost = (item['points_cost'] as num?)?.toInt() ?? 0;
      // stock < 0 表示不限库存
      if (stock == 0) return '库存不足';
      if (remainingPoints < cost) return '积分不足';

      if (stock > 0) {
        final updated = await txn.update(
          DbSchema.exchangeItemsTable,
          {'stock': stock - 1},
          where: 'id = ? AND stock = ?',
          whereArgs: [itemId, stock],
        );
        // 并发下库存被别的事务改掉，视为失败
        if (updated == 0) return '库存不足';
      }

      final itemName = item['name']?.toString() ?? '';
      await txn.insert(DbSchema.exchangeRecordsTable, {
        'class_id': classId,
        'student_id': studentId,
        'student_name': studentName,
        'item_id': itemId,
        'item_name': itemName,
        'points_cost': cost,
        'exchange_time': exchangeTime.toIso8601String(),
      });

      // v050：兑换消耗记进积分账本（负数行），总积分只 SUM 这一张表。
      await txn.insert(DbSchema.pointsLedgerTable, {
        'class_id': classId,
        'student_id': studentId,
        'student_name': studentName,
        'points': -cost,
        'score': 0,
        'source': 'exchange',
        'type': 'exchange',
        'exam_name': itemName,
        'date': exchangeTime.toIso8601String(),
      });

      await txn.update(
        DbSchema.studentsTable,
        {'points': remainingPoints - cost},
        where: 'class_id = ? AND id = ?',
        whereArgs: [classId, studentId],
      );

      AppLogger.log('兑换成功: $studentId -> ${item['name']} (消耗 $cost 积分)');
      return null;
    });
  }

  // ============ 行 <-> Map 转换 ============

  static Map<String, dynamic> itemFromRow(Map<String, Object?> row) {
    return <String, dynamic>{
      'id': row['id'],
      'name': row['name']?.toString() ?? '',
      'points_cost': (row['points_cost'] as num?)?.toInt() ?? 0,
      'stock': (row['stock'] as num?)?.toInt() ?? 0,
      'enabled': row['enabled'] == 1 || row['enabled'] == true,
    };
  }

  static Map<String, Object?> itemToRow(Map<String, dynamic> item) {
    final enabled = item['enabled'];
    return {
      'id': asInt(item['id']),
      'name': item['name']?.toString() ?? '',
      'points_cost': asInt(item['points_cost']),
      'stock': asInt(item['stock']),
      'enabled': (enabled == true || enabled == 1 || enabled == '1') ? 1 : 0,
    };
  }

  static Map<String, dynamic> recordFromRow(Map<String, Object?> row) {
    return <String, dynamic>{
      'class_id': row['class_id']?.toString() ?? '',
      'student_id': row['student_id']?.toString() ?? '',
      'student_name': row['student_name']?.toString() ?? '',
      'item_id': row['item_id'],
      'item_name': row['item_name']?.toString() ?? '',
      'points_cost': (row['points_cost'] as num?)?.toInt() ?? 0,
      'exchange_time': row['exchange_time']?.toString() ?? '',
    };
  }

  /// 数值安全转换
  static int asInt(Object? value) {
    if (value is num) return value.toInt();
    return int.tryParse(value?.toString() ?? '') ?? 0;
  }
}
