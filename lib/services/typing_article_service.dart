import 'dart:math';

import '../utils/app_logger.dart';
import 'database/app_database.dart';
import 'database/schema.dart';

/// 打字文章服务 - 文章存储于 SQLite typing_articles 表
///
/// 原实现读写 information/type_articles/*.json 且全部使用同步 IO，
/// 现改为数据库查询 + 内存缓存。
class TypingArticleService {
  static final Random _random = Random();
  static List<Map<String, dynamic>>? _chineseArticles;
  static List<Map<String, dynamic>>? _englishArticles;

  static Future<List<Map<String, dynamic>>> _load(String type) async {
    try {
      final rows = await AppDatabase.instance.db.query(
        DbSchema.typingArticlesTable,
        where: 'type = ?',
        whereArgs: [type],
        orderBy: 'seq ASC',
      );
      return rows
          .map((row) => <String, dynamic>{
                'title': row['title']?.toString() ?? '',
                'content': row['content']?.toString() ?? '',
              })
          .toList();
    } catch (e) {
      AppLogger.log('加载${type == 'chinese' ? '中文' : '英文'}打字文章失败: $e');
      return <Map<String, dynamic>>[];
    }
  }

  /// 根据类型获取文章列表（带缓存）
  static Future<List<Map<String, dynamic>>> _getArticles(String type) async {
    if (type == 'chinese') {
      _chineseArticles ??= await _load(type);
      return _chineseArticles!;
    }
    _englishArticles ??= await _load(type);
    return _englishArticles!;
  }

  /// 刷新缓存（当文章库更新后调用）
  static void refreshCache() {
    _chineseArticles = null;
    _englishArticles = null;
  }

  /// 获取文章数量
  static Future<int> getArticleCount(String type) async {
    return (await _getArticles(type)).length;
  }

  /// 获取随机一篇文章
  static Future<String?> getRandomArticle(String type) async {
    final articles = await _getArticles(type);
    if (articles.isEmpty) return null;
    final article = articles[_random.nextInt(articles.length)];
    return article['content'] as String?;
  }

  /// 获取指定文章
  static Future<String?> getArticle(String type, int index) async {
    final articles = await _getArticles(type);
    if (index < 0 || index >= articles.length) return null;
    return articles[index]['content'] as String?;
  }

  /// 获取所有文章列表（供 API 使用）
  static Future<List<Map<String, dynamic>>> getAllArticles(String type) =>
      _getArticles(type);

  /// 保存文章列表（整体替换该类型的全部文章）
  static Future<bool> saveArticles(
      String type, List<Map<String, dynamic>> articles) async {
    try {
      final db = AppDatabase.instance.db;
      await db.transaction((txn) async {
        await txn.delete(
          DbSchema.typingArticlesTable,
          where: 'type = ?',
          whereArgs: [type],
        );
        if (articles.isNotEmpty) {
          final batch = txn.batch();
          for (var i = 0; i < articles.length; i++) {
            final article = articles[i];
            batch.insert(DbSchema.typingArticlesTable, {
              'type': type,
              'seq': i,
              'title': article['title']?.toString() ??
                  article['标题']?.toString() ??
                  '',
              'content': article['content']?.toString() ??
                  article['内容']?.toString() ??
                  '',
            });
          }
          await batch.commit(noResult: true);
        }
      });
      refreshCache();
      return true;
    } catch (e) {
      AppLogger.log('保存${type == 'chinese' ? '中文' : '英文'}打字文章失败: $e');
      return false;
    }
  }
}
