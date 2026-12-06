import '../utils/app_logger.dart';
import 'database/schema.dart';
import 'repositories/config_repository.dart';

/// 教师端版本管理
///
/// 版本号存储在 SQLite config_kv 表的 version_teacher 键，
/// 修改后重启教师端生效（原实现读写 information/manage/version_teacher.json）。
class VersionService {
  static const String defaultVersion = '1.0.0';

  static String? _cachedVersion;

  /// 版本配置的逻辑标识（实际存储于 SQLite）
  static String get versionFilePath => 'db:version_teacher';

  /// 读取版本号；配置不存在时自动写入默认值
  static Future<String> loadVersion({bool forceReload = false}) async {
    if (!forceReload && _cachedVersion != null) return _cachedVersion!;

    try {
      final data =
          await ConfigRepository.instance.read(DbSchema.configTeacherVersion);
      if (data == null) {
        await _writeDefaultVersion();
        _cachedVersion = defaultVersion;
        return defaultVersion;
      }

      final version = data['version']?.toString().trim() ?? '';
      if (version.isEmpty) {
        AppLogger.log('版本配置缺少 version 字段，使用默认版本 $defaultVersion');
        _cachedVersion = defaultVersion;
      } else {
        _cachedVersion = version;
      }
    } catch (e) {
      AppLogger.log('读取版本配置失败，使用默认版本: $e');
      _cachedVersion = defaultVersion;
    }

    return _cachedVersion!;
  }

  /// 清理内存缓存（下次读取重新访问数据库）
  static void clearCache() {
    _cachedVersion = null;
  }

  static Future<void> _writeDefaultVersion() async {
    try {
      await ConfigRepository.instance.write(DbSchema.configTeacherVersion, {
        'version': defaultVersion,
        'updated_at': DateTime.now().toIso8601String(),
      });
      AppLogger.log('已创建教师端默认版本配置: $defaultVersion');
    } catch (e) {
      AppLogger.log('创建版本配置失败: $e');
    }
  }
}
