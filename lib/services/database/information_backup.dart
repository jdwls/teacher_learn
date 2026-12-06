import 'dart:io';

import 'package:path/path.dart' as path;

import '../../utils/app_logger.dart';
import '../../utils/app_path.dart';
import '../repositories/log_repository.dart';
import 'app_database.dart';
import 'schema.dart';

/// information 目录压缩备份
///
/// 需求：初始化数据库时若「结构与期望完全一致」，就把 information 目录
/// 压缩成一份 zip 备份；结构不一致时先重建（由 SchemaRepair 负责），
/// 备份交给下一次启动（那时结构已一致）。
///
/// 约定：
///   - 备份文件放在 `information/` **同级**，避免压缩时把自身打进去
///   - 文件名 `information_backup_yyyyMMdd_HHmmss.zip`
///   - 只保留最近 [keepCount] 份，更早的自动删除
///   - 备份前先 `PRAGMA wal_checkpoint(TRUNCATE)`，保证 db-wal 内容并入主库
class InformationBackup {
  InformationBackup._();

  /// 保留的备份份数
  static const int keepCount = 3;

  /// 备份文件名前缀
  static const String filePrefix = 'information_backup_';

  /// 测试用：覆盖 information 目录
  static String? informationDirOverride;

  static String get informationDir =>
      informationDirOverride ?? AppPath.informationDir;

  /// 备份输出目录（information 的同级目录）
  static String get outputDir => Directory(informationDir).parent.path;

  /// 执行一次备份
  ///
  /// 返回生成的 zip 路径；失败或无需备份时返回 null。
  static Future<String?> run({bool force = false}) async {
    final source = Directory(informationDir);
    if (!source.existsSync()) {
      AppLogger.log('information 目录不存在，跳过备份');
      return null;
    }

    // 目录里除数据库外没有任何内容时不值得备份
    final hasContent = source
        .listSync()
        .where((e) => e is File || e is Directory)
        .any((e) => path.basename(e.path) != AppDatabase.fileName);
    if (!hasContent && !force) {
      AppLogger.log('information 目录仅有数据库文件，跳过备份');
      return null;
    }

    final zipPath = path.join(outputDir, '$filePrefix${_timestamp()}.zip');
    Directory? staging;

    try {
      // 先把 WAL 落盘，否则备份到的 db 可能缺最新写入
      await _checkpointWal();

      // 数据库文件被本进程独占，不能直接打包；
      // 先把内容复制到临时目录（数据库用 VACUUM INTO 取一致快照）再压缩。
      staging = await _prepareStaging(source);
      if (staging == null) {
        AppLogger.log('information 备份失败: 无法创建临时快照目录');
        await _log('information 备份失败', level: 'error', detail: {
          'reason': 'staging_failed',
        });
        return null;
      }

      final ok = await compressDirectory(staging.path, zipPath);
      if (!ok) {
        AppLogger.log('information 压缩备份失败: $zipPath');
        await _log('information 备份失败', level: 'error', detail: {
          'target': zipPath,
        });
        return null;
      }

      final size = File(zipPath).lengthSync();
      AppLogger.log('information 已备份: $zipPath (${_formatSize(size)})');
      await _log('information 备份完成', detail: {
        'target': zipPath,
        'bytes': size,
      });

      await _pruneOldBackups();
      return zipPath;
    } catch (e) {
      AppLogger.log('information 备份异常: $e');
      return null;
    } finally {
      // 临时快照目录用完即删
      try {
        if (staging != null && staging.existsSync()) {
          staging.deleteSync(recursive: true);
        }
      } catch (_) {}
    }
  }

  /// 把 information 内容复制到临时快照目录
  ///
  /// 数据库文件正被本进程打开，直接压缩会报「文件正由另一进程使用」，
  /// 因此用 `VACUUM INTO` 取一份一致的 db 快照，其余文件直接复制。
  static Future<Directory?> _prepareStaging(Directory source) async {
    try {
      final staging = Directory(
          path.join(Directory.systemTemp.path, 'information_staging_${_timestamp()}'));
      if (staging.existsSync()) staging.deleteSync(recursive: true);
      staging.createSync(recursive: true);

      final dbSnapshot = path.join(staging.path, AppDatabase.fileName);
      var dbHandled = false;
      if (AppDatabase.instance.isOpen) {
        try {
          // VACUUM INTO 生成一致快照（含 WAL 中已提交的数据）
          await AppDatabase.instance.db
              .execute("VACUUM INTO '${dbSnapshot.replaceAll("'", "''")}'");
          dbHandled = File(dbSnapshot).existsSync();
        } catch (e) {
          AppLogger.log('数据库快照失败，改用文件复制: $e');
        }
      }

      for (final entity in source.listSync(recursive: true)) {
        if (entity is! File) continue;
        final relative = path.relative(entity.path, from: source.path);
        final baseName = path.basename(entity.path);
        // 数据库三件套交给 VACUUM INTO 处理，避免复制到不一致的 WAL
        if (baseName == AppDatabase.fileName ||
            baseName == '${AppDatabase.fileName}-wal' ||
            baseName == '${AppDatabase.fileName}-shm') {
          continue;
        }
        final target = File(path.join(staging.path, relative));
        target.parent.createSync(recursive: true);
        try {
          await entity.copy(target.path);
        } catch (e) {
          AppLogger.log('复制备份文件失败（忽略）: $relative -> $e');
        }
      }

      // 数据库未打开或快照失败时，退化为普通文件复制
      if (!dbHandled) {
        final dbFile = File(path.join(source.path, AppDatabase.fileName));
        if (dbFile.existsSync()) {
          try {
            await dbFile.copy(dbSnapshot);
          } catch (e) {
            AppLogger.log('复制数据库文件失败: $e');
          }
        }
      }

      return staging;
    } catch (e) {
      AppLogger.log('创建备份快照目录失败: $e');
      return null;
    }
  }

  /// 等待数据库 WAL 合并进主库
  static Future<void> _checkpointWal() async {
    try {
      if (!AppDatabase.instance.isOpen) return;
      await AppDatabase.instance.db.rawQuery('PRAGMA wal_checkpoint(TRUNCATE)');
    } catch (e) {
      AppLogger.log('WAL checkpoint 失败（继续备份）: $e');
    }
  }

  /// 调用 PowerShell + .NET `ZipFile` 打包
  ///
  /// 项目未引入 archive 依赖，这里复用系统自带能力（同 ImageService 的做法）。
  /// 不用 `Compress-Archive`：它在输出被重定向（`Process.run`）时会因进度条
  /// 写入失败而报错，`ZipFile.CreateFromDirectory` 无输出、更稳定。
  ///
  /// 公开出来是给「班级删除备份」等其它快照场景复用。
  ///
  /// [includeBaseDirectory] 为 true 时 zip 内多一层源目录名（整库备份需要，
  /// 单班级快照不需要，直接平铺在根目录更便于人工查看）。
  static Future<bool> compressDirectory(
    String sourceDir,
    String zipPath, {
    bool includeBaseDirectory = true,
  }) async {
    // 目标文件已存在时先删除，CreateFromDirectory 默认拒绝覆盖
    final target = File(zipPath);
    if (target.existsSync()) target.deleteSync();

    String quote(String value) => "'${value.replaceAll("'", "''")}'";
    final flag = includeBaseDirectory ? '\$true' : '\$false';
    final script = '''
Add-Type -AssemblyName System.IO.Compression.FileSystem
[System.IO.Compression.ZipFile]::CreateFromDirectory(
  ${quote(sourceDir)},
  ${quote(zipPath)},
  [System.IO.Compression.CompressionLevel]::Optimal,
  $flag)
''';
    final result = await Process.run(
      'powershell.exe',
      ['-NoProfile', '-NonInteractive', '-Command', script],
      runInShell: false,
    );
    if (result.exitCode != 0) {
      AppLogger.log('备份打包退出码 ${result.exitCode}: ${result.stderr}');
      return false;
    }
    return target.existsSync() && target.lengthSync() > 0;
  }

  /// 只保留最近 [keepCount] 份备份
  static Future<void> _pruneOldBackups() async {
    try {
      final dir = Directory(outputDir);
      if (!dir.existsSync()) return;
      final backups = dir
          .listSync()
          .whereType<File>()
          .where((f) => path.basename(f.path).startsWith(filePrefix))
          .where((f) => path.extension(f.path).toLowerCase() == '.zip')
          .toList()
        ..sort((a, b) => b.statSync().modified.compareTo(a.statSync().modified));

      for (var i = keepCount; i < backups.length; i++) {
        try {
          backups[i].deleteSync();
          AppLogger.log('已清理旧备份: ${path.basename(backups[i].path)}');
        } catch (e) {
          AppLogger.log('清理旧备份失败: $e');
        }
      }
    } catch (e) {
      AppLogger.log('清理旧备份异常: $e');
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

  static String _timestamp() {
    final now = DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    return '${now.year}${two(now.month)}${two(now.day)}'
        '_${two(now.hour)}${two(now.minute)}${two(now.second)}';
  }

  static String _formatSize(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
  }
}
