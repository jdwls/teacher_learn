import 'dart:async';
import '../utils/app_logger.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as path;
import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:shelf_router/shelf_router.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'typing_article_service.dart';
import 'ai_assistant_service.dart';
import 'database/app_database.dart';
import 'database/class_backup.dart';
import 'database/schema.dart';
import 'repositories/class_repository.dart';
import 'repositories/config_repository.dart';
import 'repositories/exchange_repository.dart';
import 'repositories/log_repository.dart';
import 'repositories/score_repository.dart';
import '../utils/app_path.dart';

/// HTTP API 服务器服务
class HttpServerService {
  static HttpServerService? _instance;
  static HttpServerService get instance => _instance ??= HttpServerService._();

  HttpServer? _server;
  bool _isTeacherActive = false;
  String? _activeBank; // 当前激活的题库
  String _activeClass = ''; // 默认活跃班级（空表示还没有班级，启动后由第一个真实班级填充）
  int _examTimeLimit = 30; // 考试时间限制（分钟）
  int _earlySubmitMinutes = 25; // 提前交卷时间（考试开始多少分钟后可交卷）

  // ============ 数据仓库（SQLite） ============
  /// 班级与学生
  final ClassRepository _classRepo = ClassRepository.instance;

  /// 成绩 / 积分账本 / 错题
  final ScoreRepository _scoreRepo = ScoreRepository.instance;

  /// 整文档配置（exam_control / typing_config 等）
  final ConfigRepository _configRepo = ConfigRepository.instance;

  /// 积分兑换
  final ExchangeRepository _exchangeRepo = ExchangeRepository.instance;

  /// 日志（收卷请求 / 提交幂等流水）
  final LogRepository _logRepo = LogRepository.instance;

  /// 课堂小测全局锁与收卷 ============
  /// 是否禁止进入课堂小测（全局锁）
  bool _examEntryDisabled = false;

  /// 收卷请求：studentId -> 下发时间（仅小测页学生处理，60 秒过期）
  final Map<String, DateTime> _collectRequests = {};
  static const Duration _collectRequestTtl = Duration(seconds: 60);

  /// 网页任务（学生端「任务测试」打开的页面）
  ///
  /// 全局只有一个任务，所有班级共用；不再按班级分别配置。
  /// 内存缓存，启动时由 [_loadWebTaskConfig] 从 config_kv 载入。
  Map<String, dynamic> _webTask = const {};

  // ============ 性能优化：内存缓存 ============
  /// 【P6修复】题库缓存（bankName -> data），避免重复读取磁盘，带 LRU 限制
  final Map<String, Map<String, dynamic>> _questionBankCache = {};

  /// 题库缓存最大条目数（防止内存无限增长）
  static const int _maxQuestionBankCacheSize = 50;

  /// 题库加载中的Future缓存（防止100个学生同时请求同一题库时重复读取磁盘）
  final Map<String, Future<Map<String, dynamic>?>> _questionBankLoading = {};

  /// 学生名单内存缓存（classId -> students list）
  ///
  /// 保留它是为了兼容页面里的同步调用 `loadClassStudents()`；
  /// 数据源已改为 SQLite，由 [preloadAllClassCaches] 一次查询填充。
  final Map<String, List<Map<String, dynamic>>> _studentCache = {};

  /// 班级清单缓存（由 SQLite 一次查询填充，写操作后增量维护）
  List<String> _classIdCache = const <String>[];

  /// 学生ID自增计数器（从1开始）
  int _nextStudentId = 1;

  /// 积分兑换配置（对外只读快照，真实数据在 SQLite）
  ///
  /// 兼容旧调用点（如学生管理页导出配置）：内容由数据库实时拼装，
  /// 修改请走 [replaceExchangeConfig]。
  Map<String, dynamic> pointsExchangeConfig = {
    'items': [],
    'exchange_records': [],
  };

  // ============ 在线升级配置 ============

  /// 在线升级配置（持久化到 information/manage/online_update_config.json）
  ///
  /// 字段：
  ///   enabled        —— 是否进行升级（总开关）
  ///   force_update   —— 是否强制升级
  ///   file_name      —— 升级整包文件名（自动扫描目录内 .zip，最后回填到这里）
  ///   target_version —— 教师端输入的目标学生端版本（与学生实际版本不一致即更新，含降级）
  ///   updated_at     —— 最近一次配置变更时间
  bool _onlineUpdateEnabled = false;

  bool get onlineUpdateEnabled => _onlineUpdateEnabled;

  /// 是否强制升级
  bool _onlineForceUpdate = false;

  bool get onlineForceUpdate => _onlineForceUpdate;

  /// 教师端输入的目标学生端版本号（为空时学生端不升级）
  String _onlineTargetVersion = '';

  /// 目标版本号：教师端输入值（与学生实际上报版本比对，不一致即更新）
  String get targetVersion => _onlineTargetVersion;

  /// 升级整包文件名（自动检测，可被缓存/配置回填）
  String _onlinePackageName = '';

  String get onlinePackageName => _onlinePackageName;

  /// 已安装升级包元数据缓存（文件名 -> 包信息），启动时刷新一次
  Map<String, UpdatePackageInfo> _onlinePackageCache = const {};

  /// 升级包内版本号：从选中压缩包文件名解析（如 student_1.1.0.zip -> 1.1.0）
  String get packageVersion =>
      _onlinePackageCache[_onlinePackageName]?.version ?? '';

  /// 加载在线升级配置并扫描升级包目录
  Future<void> _loadOnlineUpdateConfig() async {
    _onlinePackageCache = _scanUpdatePackages();

    try {
      final data = await _configRepo.read(DbSchema.configOnlineUpdate);
      if (data != null) {
        _onlineUpdateEnabled = data['enabled'] as bool? ?? false;
        _onlineForceUpdate = data['force_update'] as bool? ?? false;
        _onlineTargetVersion =
            (data['target_version'] ?? '').toString().trim();
        _onlinePackageName = (data['file_name'] ?? '').toString().trim();
      } else {
        await _saveOnlineUpdateConfig();
        AppLogger.log('在线升级配置不存在，已创建默认配置');
      }
    } catch (e) {
      AppLogger.log('加载在线升级配置失败: $e');
    }

    // 配置里的 file_name 已失效（包被删除/改名）→ 回落到目录最新包
    if (_onlinePackageName.isNotEmpty &&
        !_onlinePackageCache.containsKey(_onlinePackageName)) {
      AppLogger.log('配置的升级包不存在: $_onlinePackageName，自动切到目录最新包');
      _onlinePackageName = '';
    }
    _onlinePackageName = _resolvePackageName(preferred: _onlinePackageName);
    _saveOnlineUpdateConfigSafe();
  }

  /// 自动选择升级包：优先用配置指定（若存在），否则取目录内最新的 zip
  String _resolvePackageName({String preferred = ''}) {
    if (preferred.isNotEmpty && _onlinePackageCache.containsKey(preferred)) {
      return preferred;
    }
    UpdatePackageInfo? latest;
    for (final info in _onlinePackageCache.values) {
      if (latest == null || info.modified.isAfter(latest.modified)) {
        latest = info;
      }
    }
    return latest?.fileName ?? '';
  }

  /// 扫描升级包目录内所有可用 zip（upgrade 目录只允许放压缩包）
  Map<String, UpdatePackageInfo> _scanUpdatePackages() {
    try {
      final dir = Directory(AppPath.studentOnlineUpdateDir);
      if (!dir.existsSync()) return const {};
      final result = <String, UpdatePackageInfo>{};
      for (final entity in dir.listSync()) {
        if (entity is! File) continue;
        if (path.extension(entity.path).toLowerCase() != '.zip') continue;
        try {
          final stat = entity.statSync();
          result[path.basename(entity.path)] = UpdatePackageInfo(
            fileName: path.basename(entity.path),
            size: stat.size,
            modified: stat.modified,
          );
        } catch (_) {}
      }
      return result;
    } catch (e) {
      AppLogger.log('扫描升级包目录失败: $e');
      return const {};
    }
  }

  /// 当前选中升级包的信息（不存在返回 null）
  UpdatePackageInfo? get onlinePackageInfo =>
      _onlinePackageCache[_onlinePackageName];

  /// 设置总开关（持久化）
  Future<bool> setOnlineUpdateEnabled(bool enabled) async {
    _onlineUpdateEnabled = enabled;
    return _saveOnlineUpdateConfig();
  }

  /// 设置是否强制升级（持久化）
  Future<bool> setOnlineForceUpdate(bool force) async {
    _onlineForceUpdate = force;
    return _saveOnlineUpdateConfig();
  }

  /// 设置目标学生端版本（持久化）
  ///
  /// 升级前置条件校验（教师端「开始升级」时调用）：
  ///   1. version 非空；
  ///   2. 升级目录 student_online_update 内存在至少一个 .zip 升级包。
  /// 不做包版本号核对（目录内只要是 zip 即可用）。
  /// 校验失败返回 false 并保持原配置不变。
  Future<bool> setOnlineTargetVersion(String version) async {
    final v = version.trim();
    if (v.isEmpty) return false; // 版本号必填
    _onlinePackageCache = _scanUpdatePackages();
    if (_onlinePackageCache.isEmpty) return false; // 目录内没有升级包
    _onlineTargetVersion = v;
    // 顺手刷新包选择（保留"配置 file_name 优先、失效回落最新 zip"逻辑）
    if (_onlinePackageName.isNotEmpty &&
        !_onlinePackageCache.containsKey(_onlinePackageName)) {
      _onlinePackageName = '';
    }
    _onlinePackageName = _resolvePackageName(preferred: _onlinePackageName);
    return _saveOnlineUpdateConfig();
  }

  /// 重新扫描升级包目录并刷新选中包（教师端页面手动刷新时调用）
  Future<void> refreshOnlinePackages() async {
    _onlinePackageCache = _scanUpdatePackages();
    if (_onlinePackageName.isNotEmpty &&
        !_onlinePackageCache.containsKey(_onlinePackageName)) {
      _onlinePackageName = '';
    }
    _onlinePackageName = _resolvePackageName(preferred: _onlinePackageName);
    await _saveOnlineUpdateConfig();
  }

  /// 保存在线升级配置（开关 + 强制升级 + 包名）
  Future<bool> _saveOnlineUpdateConfig() async {
    try {
      return await _configRepo.write(DbSchema.configOnlineUpdate, {
        'enabled': _onlineUpdateEnabled,
        'force_update': _onlineForceUpdate,
        'file_name': _onlinePackageName,
        'target_version': _onlineTargetVersion,
        'updated_at': DateTime.now().toIso8601String(),
      });
    } catch (e) {
      AppLogger.log('保存在线升级配置失败: $e');
      return false;
    }
  }

  /// 尽力保存配置（失败不影响主流程）
  void _saveOnlineUpdateConfigSafe() {
    _saveOnlineUpdateConfig();
  }

  // ============ 学生端版本上报记录 ============

  /// 学生端当前版本（student_id -> version），由 /check 接口持续刷新
  ///
  /// 需求：版本上报不落库。学生端每次打开都会向教师端上报最新版本，
  /// 教师端只在内存里维护这份映射（重启后等学生再次上报即可恢复）。
  final Map<String, String> _studentVersions = {};

  Map<String, String> get studentVersions =>
      Map<String, String>.unmodifiable(_studentVersions);

  /// 版本分布（version -> 台数），教师端 UI 展示用
  Map<String, int> get studentVersionDistribution {
    final dist = <String, int>{};
    for (final v in _studentVersions.values) {
      final key = v.isEmpty ? '未上报' : v;
      dist[key] = (dist[key] ?? 0) + 1;
    }
    return dist;
  }

  /// 记录一个学生上报的当前版本（仅内存，不写数据库）
  Future<void> recordStudentVersion(String studentId, String version) async {
    final id = studentId.trim();
    if (id.isEmpty) return;
    _studentVersions[id] = version.trim();
  }


  /// 安装包 MD5 缓存（key = 路径|大小|修改时间），避免每次 /check 都重算大文件哈希
  String? _packageMd5CacheKey;
  String? _packageMd5CacheValue;

  /// 计算安装包 MD5（带缓存）；文件不存在或出错返回空字符串
  Future<String> _getPackageMd5(String filePath) async {
    try {
      final file = File(filePath);
      if (!await file.exists()) return '';
      final stat = await file.stat();
      final cacheKey =
          '$filePath|${stat.size}|${stat.modified.millisecondsSinceEpoch}';
      if (_packageMd5CacheKey == cacheKey && _packageMd5CacheValue != null) {
        return _packageMd5CacheValue!;
      }

      final output = _Md5Sink();
      final input = md5.startChunkedConversion(output);
      await for (final chunk in file.openRead()) {
        input.add(chunk);
      }
      input.close();

      final digest = output.value?.toString() ?? '';
      _packageMd5CacheKey = cacheKey;
      _packageMd5CacheValue = digest;
      return digest;
    } catch (e) {
      debugPrint('计算安装包MD5失败: $e');
      return '';
    }
  }

  /// 兼容旧调用点：SQLite 事务已保证并发安全，无需外层串行锁
  Future<T> _withPointsExchangeLock<T>(Future<T> Function() action) =>
      action();

  /// 加载积分兑换配置（商品 + 兑换记录）
  Future<void> _loadPointsExchangeConfig() async {
    try {
      final items = await _exchangeRepo.items();
      final records = await _exchangeRepo.records();
      pointsExchangeConfig = {
        'items': items,
        'exchange_records': records,
      };
      AppLogger.log(
          '已从数据库加载积分兑换配置: 商品 ${items.length} / 记录 ${records.length}');
    } catch (e) {
      AppLogger.log('加载积分兑换配置失败: $e');
    }
  }

  /// 用外部配置整体替换兑换商品（学生管理页保存配置时调用）
  Future<bool> replaceExchangeConfig(Map<String, dynamic> config) async {
    try {
      final items = (config['items'] as List<dynamic>?)
              ?.whereType<Map>()
              .map((e) => Map<String, dynamic>.from(e))
              .toList() ??
          <Map<String, dynamic>>[];
      await _exchangeRepo.replaceItems(items);
      await _loadPointsExchangeConfig();
      AppLogger.log('已保存积分兑换配置: 商品 ${items.length}');
      return true;
    } catch (e) {
      AppLogger.log('保存积分兑换配置失败: $e');
      return false;
    }
  }

  /// 兼容旧调用点：兑换数据已即时写入数据库
  Future<bool> _savePointsExchangeConfig() async {
    await _loadPointsExchangeConfig();
    return true;
  }

  /// 加载课堂小测全局锁
  ///
  /// 收卷请求（原 collect_requests 表）不再持久化：60 秒 TTL 的临时指令，
  /// 教师端重启后自然失效，只把下发/确认动作写入 logs 备查。
  Future<void> _loadExamControlState() async {
    try {
      final data = await _configRepo.read(DbSchema.configExamControl);
      if (data != null) {
        _examEntryDisabled = data['exam_entry_disabled'] == true;
      }
    } catch (e) {
      AppLogger.log('加载课堂小测全局锁失败: $e');
    }

    AppLogger.log('课堂小测控制状态: 全局锁=$_examEntryDisabled, 待收卷=${_collectRequests.length}');
  }

  Future<void> _saveExamControlState() async {
    try {
      await _configRepo.write(DbSchema.configExamControl, {
        'exam_entry_disabled': _examEntryDisabled,
        'updated_at': DateTime.now().toIso8601String(),
      });
    } catch (e) {
      AppLogger.log('保存课堂小测全局锁失败: $e');
    }
  }

  /// 加载网页任务配置（全局只有一个任务，所有班级共用）
  ///
  /// 早期版本按班级各存一份（config_kv 里是 `{'classes': {班级: 任务}}`），
  /// 这里兼容迁移：读到旧结构时取当前活跃班级那份，没有就用任意一份非空的。
  Future<void> _loadWebTaskConfig() async {
    try {
      final data = await _configRepo.read(DbSchema.configWebTask);
      _webTask = const {};
      if (data != null) {
        final raw = data['task'];
        if (raw is Map) {
          _webTask = Map<String, dynamic>.from(raw);
        } else {
          final legacy = _pickLegacyWebTask(data['classes']);
          if (legacy != null) {
            _webTask = legacy;
            AppLogger.log('网页任务: 已从按班级配置迁移为全局任务');
            await _saveWebTaskConfig();
          }
        }
      }
    } catch (e) {
      AppLogger.log('加载网页任务配置失败: $e');
    }

    final url = _webTask['url']?.toString() ?? '';
    AppLogger.log('网页任务配置: ${url.isEmpty ? '未配置' : url}');
  }

  /// 从旧版 `{'classes': {班级: 任务}}` 结构中挑一份非空任务
  Map<String, dynamic>? _pickLegacyWebTask(Object? classes) {
    if (classes is! Map) return null;
    final candidates = <Map<String, dynamic>>[];
    classes.forEach((key, value) {
      if (value is Map) {
        final task = Map<String, dynamic>.from(value);
        final url = task['url']?.toString() ?? '';
        if (url.isNotEmpty) candidates.add(task);
      }
    });
    if (candidates.isEmpty) return null;
    final active = classes[_activeClass];
    if (active is Map) {
      final task = Map<String, dynamic>.from(active);
      if ((task['url']?.toString() ?? '').isNotEmpty) return task;
    }
    return candidates.first;
  }

  Future<void> _saveWebTaskConfig() async {
    try {
      await _configRepo.write(DbSchema.configWebTask, {
        'task': _webTask,
        'updated_at': DateTime.now().toIso8601String(),
      });
    } catch (e) {
      AppLogger.log('保存网页任务配置失败: $e');
    }
  }

  /// 读取全局网页任务（未配置时返回空 Map）
  ///
  /// [classId] 参数仅为兼容旧调用方保留，已不再影响返回值。
  Map<String, dynamic> getWebTask([String? classId]) {
    if (_webTask.isEmpty) return const {};
    return {
      'title': _webTask['title']?.toString() ?? '',
      'url': _webTask['url']?.toString() ?? '',
      'enabled': _webTask['enabled'] == true,
    };
  }

  /// 规范化任务网址：只接受 http / https，缺协议时补 https。
  ///
  /// 返回 `null` 表示网址非法。教师端配置页直接调用 [setWebTask]（不经
  /// HTTP 路由），所以校验放在这里，两条路径共用同一套规则。
  static String? normalizeWebTaskUrl(String raw) {
    final url = raw.trim();
    if (url.isEmpty) return '';
    // 已带协议（含 file:// 这类）必须先校验，否则会被拼成
    // https://file:///... 这种能通过 Uri 校验的伪地址。
    final candidate =
        url.contains('://') ? url : 'https://$url';
    final uri = Uri.tryParse(candidate);
    if (uri == null || !uri.hasAuthority) return null;
    if (uri.scheme != 'http' && uri.scheme != 'https') return null;
    return uri.toString();
  }

  /// 写入全局网页任务；[url] 为空表示清除任务
  ///
  /// [url] 非法（非 http/https）时返回 false。
  /// [classId] 参数仅为兼容旧调用方保留，已不再影响行为。
  Future<bool> setWebTask({
    String? classId,
    required String title,
    required String url,
    required bool enabled,
  }) async {
    final normalized = normalizeWebTaskUrl(url);
    if (normalized == null) return false;
    if (normalized.isEmpty) {
      _webTask = const {};
    } else {
      _webTask = {
        'title': title,
        'url': normalized,
        'enabled': enabled,
      };
    }
    await _saveWebTaskConfig();
    return true;
  }

  /// 当前全局网页任务，供教师端配置页回显
  Map<String, dynamic> get webTask => Map.unmodifiable(_webTask);

  /// 记录收卷相关动作到 logs（原 collect_requests 表的持久化位置）
  Future<void> _logCollectRequests(
    List<String> studentIds, {
    required String classId,
    required String action,
    String message = '',
  }) async {
    try {
      await _logRepo.logCollectRequest(
        classId: classId,
        studentIds: studentIds,
        action: action,
        message: message,
      );
    } catch (e) {
      AppLogger.log('写入收卷日志失败: $e');
    }
  }

  void _pruneCollectRequests() {
    final now = DateTime.now();
    _collectRequests.removeWhere(
        (_, issuedAt) => now.difference(issuedAt) > _collectRequestTtl);
  }

  /// 打字配置（类成员变量，服务器重启前持久化）
  Map<String, dynamic> typingConfig = {
    'chinese': {
      'time_limit': 5,
      'target_chars': 100,
      'target_speed': 20,
      'points_per_error': 1.0,
      'random': true,
      'selected_article_index': null,
    },
    'english': {
      'time_limit': 5,
      'target_chars': 500,
      'target_speed': 100,
      'points_per_error': 0.2,
      'random': true,
      'selected_article_index': null,
    },
  };

  HttpServerService._();

  /// 防御路径遍历 + 非法字符净化
  /// 【修复】保留文件扩展名（.），避免图片文件名被破坏
  @visibleForTesting
  String sanitizeFileName(String input) {
    if (input.isEmpty) return 'unknown';
    var sanitized =
        input.replaceAll('..', '').replaceAll('/', '_').replaceAll('\\', '_');
    // 保留 . 字符以支持文件扩展名，但限制连续多个 . 的情况
    sanitized =
        sanitized.replaceAll(RegExp(r'[^\u4e00-\u9fa5a-zA-Z0-9\-_.]'), '_');
    // 合并连续的下划线和点
    sanitized = sanitized.replaceAll(RegExp(r'_+'), '_');
    sanitized = sanitized.replaceAll(RegExp(r'\.+'), '.');
    if (sanitized.length > 100) {
      sanitized = sanitized.substring(0, 100);
    }
    sanitized = sanitized.replaceAll(RegExp(r'^_+|_+$'), '');
    sanitized = sanitized.replaceAll(RegExp(r'^\.+|\.+$'), '');
    if (sanitized.isEmpty) sanitized = 'unknown';
    return sanitized;
  }

  Future<void> _loadTypingConfig() async {
    try {
      final data = await _configRepo.read(DbSchema.configTypingConfig);
      if (data != null) {
        if (data.containsKey('chinese') && data['chinese'] is Map) {
          typingConfig['chinese'] = data['chinese'];
        }
        if (data.containsKey('english') && data['english'] is Map) {
          typingConfig['english'] = data['english'];
        }
        AppLogger.log('已从数据库加载打字配置');
      } else {
        await _saveTypingConfig();
        AppLogger.log('打字配置不存在，已创建默认配置');
      }
    } catch (e) {
      AppLogger.log('加载打字配置失败: $e');
    }
  }

  Future<bool> _saveTypingConfig() async {
    try {
      final ok = await _configRepo.write(DbSchema.configTypingConfig, {
        'chinese': typingConfig['chinese'],
        'english': typingConfig['english'],
        'updated_at': DateTime.now().toIso8601String(),
      });
      if (ok) AppLogger.log('已保存打字配置到数据库');
      return ok;
    } catch (e) {
      AppLogger.log('保存打字配置失败: $e');
      return false;
    }
  }

  bool get isRunning => _server != null;
  bool get isTeacherActive => _isTeacherActive;
  String? get activeBank => _activeBank;
  String? get activeClass => _activeClass;

  String get _projectRoot => AppPath.projectRoot;

  String get questionBankDir => path.join(_projectRoot, '题库');
  String get _informationRoot => path.join(_projectRoot, 'information');

  /// 旧文件名 -> 表名（兼容旧调用点传入的文件名）
  String? _tableOfScoreFile(String fileName) =>
      ScoreRepository.legacyFileToTable[fileName];

  /// 宽松取数：任务网页多半用 JS 提交，数值可能是 int / double / 字符串
  static double _asDouble(Object? value, {double fallback = 0}) {
    if (value == null) return fallback;
    if (value is num) return value.toDouble();
    return double.tryParse(value.toString().trim()) ?? fallback;
  }

  /// 读取网页成绩回传的请求体
  ///
  /// 调用方是运行在 WebView 里的第三方任务网页，写法不可控：
  ///   - `fetch(url, {method:'POST', headers:{'Content-Type':'application/json'}})`
  ///   - `fetch(url, {method:'POST', body: new URLSearchParams({...})})`
  ///   - 传统 `XMLHttpRequest` + 表单编码
  ///   - `?student_id=xxx` 之类的查询串兜底
  /// 这里三种都接受，查询串优先级最低（只补缺失字段）。
  Future<Map<String, dynamic>> _readWebTaskScoreBody(Request request) async {
    final result = <String, dynamic>{};
    final body = await request.readAsString();
    final trimmed = body.trim();

    if (trimmed.isNotEmpty) {
      if (trimmed.startsWith('{')) {
        final decoded = json.decode(trimmed);
        if (decoded is Map) result.addAll(Map<String, dynamic>.from(decoded));
      } else {
        // 表单编码 / URLSearchParams
        final params = Uri.splitQueryString(trimmed);
        result.addAll(params);
      }
    }

    // 查询串兜底（不覆盖 body 里已有的值）
    for (final entry in request.url.queryParameters.entries) {
      result.putIfAbsent(entry.key, () => entry.value);
    }
    return result;
  }

  /// 在 SQLite 事务内对某班级某张成绩表做「读 → 改 → 写」
  ///
  /// 保留原有 `updater(Map data)` 的调用形态，让 20+ 处业务代码无需改动；
  /// 内部用事务替代原来的文件锁 + 原子 rename，天然避免并发丢数据。
  Future<bool> _withScoreFileLock(String classId, String fileName,
      void Function(Map<String, dynamic> data) updater) async {
    final table = _tableOfScoreFile(fileName);
    if (table == null) {
      AppLogger.log('未知的成绩文件名: $fileName');
      return false;
    }
    try {
      return await AppDatabase.instance.transaction<bool>((txn) async {
        final rows = await txn.query(
          table,
          where: 'class_id = ?',
          whereArgs: [classId],
          orderBy: 'id ASC',
        );
        final data = <String, dynamic>{
          'records': rows.map(ScoreRepository.rowToRecord).toList(),
        };
        updater(data);

        final records = (data['records'] as List<dynamic>? ?? const [])
            .whereType<Map>()
            .map((e) => Map<String, dynamic>.from(e))
            .toList();

        // 整体重写该班级的记录：事务内先删后插，保证与内存视图一致
        await txn.delete(
          table,
          where: 'class_id = ?',
          whereArgs: [classId],
        );
        if (records.isNotEmpty) {
          final batch = txn.batch();
          for (final record in records) {
            batch.insert(
              table,
              ScoreRepository.recordToRow(table, classId, record),
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
          }
          await batch.commit(noResult: true);
        }
        return true;
      });
    } catch (e) {
      AppLogger.log('成绩表操作失败($table): $e');
      return false;
    }
  }

  /// 读取某班级某张成绩表（旧 `{'records': [...]}` 结构）
  Future<Map<String, dynamic>> _readScoreFileAsync(
      String classId, String fileName) async {
    final table = _tableOfScoreFile(fileName);
    if (table == null) return {'records': <Map<String, dynamic>>[]};
    try {
      return await _scoreRepo.recordsDocument(classId, table);
    } catch (e) {
      return {'records': <Map<String, dynamic>>[]};
    }
  }

  /// 写入并核验：确认带 [submissionId] 的记录已真实落库。
  ///
  /// SQLite 下「已落库」= 事务提交成功且 logs 表已登记该 submission_id
  /// （成绩表本身不再保存 submission_id，幂等由 logs 流水承担）。
  // ignore: unused_element
  Future<bool> _writeAndVerifyRecord(
    String classId,
    String fileName,
    String submissionId,
    void Function(Map<String, dynamic> data) updater,
  ) async {
    final written = await _withScoreFileLock(classId, fileName, updater);
    if (!written) return false;
    if (submissionId.isEmpty) return true;
    return _logRepo.hasSubmission(classId, submissionId);
  }

  /// 学生积分缓存。键形如 `初一01班|1791900127840`。
  ///
  /// v050 之前键只有 studentId，同一学生换班后不同班级的读数会互相覆盖；
  /// 现在积分按班级隔离，缓存也必须带班级。
  final Map<String, int> _studentPointsCache = {};
  final Map<String, int> _todayPointsCache = {};

  static String _pointsKey(String classId, String studentId) =>
      '$classId|$studentId';

  int? _cachedPoints(String classId, String studentId) =>
      _studentPointsCache[_pointsKey(classId, studentId)];

  void _setCachedPoints(String classId, String studentId, int points) {
    _studentPointsCache[_pointsKey(classId, studentId)] = points;
  }

  bool _hasCachedPoints(String classId, String studentId) =>
      _studentPointsCache.containsKey(_pointsKey(classId, studentId));

  /// 同步单个学生的总积分。
  ///
  /// v050 起总积分只 SUM [DbSchema.pointsLedgerTable] 一张账本
  /// （小测/打字/网页任务按任务去重取最高分，手动调整与兑换逐条累加），
  /// 不再分别查 4 张成绩表。
  Future<void> _syncStudentTotalPoints(String classId, String studentId) async {
    try {
      final totalPoints =
          await _scoreRepo.studentTotalPoints(classId, studentId);
      _setCachedPoints(classId, studentId, totalPoints);

      final students = loadClassStudents(classId);
      final index =
          students.indexWhere((s) => s['id']?.toString() == studentId);
      if (index != -1) {
        students[index]['points'] = totalPoints;
        _studentCache[classId] = students;
        await _classRepo.updatePoints(classId, studentId, totalPoints);
        AppLogger.log('同步积分: $classId/$studentId 总积分=$totalPoints');
      }
    } catch (e) {
      AppLogger.log('同步积分失败: $e');
    }
  }

  /// 按账本整体刷新某个班级全部学生的积分（教师端切班时调用）。
  ///
  /// 一条窗口函数 SQL 取出全班总分后逐人回写 `students.points`，
  /// 保证教师端看到的积分就是「当前班级」的账本值，而不是历史快照。
  Future<void> resyncClassPoints(String classId) async {
    if (classId.isEmpty) return;
    try {
      final totals = await _scoreRepo.ledgerTotalsOfClass(classId);
      var students = loadClassStudents(classId);
      if (students.isEmpty) {
        students = await loadClassStudentsAsync(classId);
      }
      var changed = 0;
      for (final student in students) {
        final studentId = student['id']?.toString() ?? '';
        if (studentId.isEmpty) continue;
        final total = totals[studentId] ?? 0;
        _setCachedPoints(classId, studentId, total);
        if (_parsePointsValue(student['points']) == total) continue;
        student['points'] = total;
        await _classRepo.updatePoints(classId, studentId, total);
        changed++;
      }
      if (students.isNotEmpty) _studentCache[classId] = students;
      AppLogger.log('班级积分刷新: $classId 共 ${students.length} 人，修正 $changed 人');
    } catch (e) {
      AppLogger.log('班级积分刷新失败($classId): $e');
    }
  }

  /// 安全解析积分数值（兼容 int / double / 字符串）
  static int _parsePointsValue(dynamic value) {
    if (value is num) return value.toInt();
    return int.tryParse(value?.toString() ?? '') ?? 0;
  }

  /// 读取学生当前存储的积分（不做重算）
  int _storedStudentPoints(String classId, String studentId) {
    final cached = _cachedPoints(classId, studentId);
    if (cached != null) return cached;
    final students = loadClassStudents(classId);
    final index =
        students.indexWhere((s) => s['id']?.toString() == studentId);
    if (index == -1) return 0;
    return _parsePointsValue(students[index]['points']);
  }

  /// 获取学生当前权威积分（只读 points_ledger 一张账本）
  ///
  /// [classId] 非空时只按该班级计算（教师端按当前选择班级显示）；
  /// 为空时先查活跃班级，再遍历全部班级。找不到学生返回 null。
  Future<int?> getStudentAuthoritativePoints(String studentId,
      {String? classId}) async {
    final ordered = <String>[
      if (classId != null && classId.isNotEmpty) classId,
      if (_activeClass.isNotEmpty) _activeClass,
      ...getAllClassIds(),
    ];
    final seen = <String>{};
    for (final candidate in ordered) {
      if (!seen.add(candidate)) continue;
      final students = loadClassStudents(candidate);
      final index =
          students.indexWhere((s) => s['id']?.toString() == studentId);
      if (index == -1) continue;

      await _syncStudentTotalPoints(candidate, studentId);
      return _cachedPoints(candidate, studentId) ??
          _storedStudentPoints(candidate, studentId);
    }
    return null;
  }

  String? _findClassByStudentId(String studentId) {
    for (final classId in getAllClassIds()) {
      final students = loadClassStudents(classId);
      for (final s in students) {
        if (s['id']?.toString() == studentId) return classId;
      }
    }
    return null;
  }

  Middleware addCorsHeaders() {
    return createMiddleware(
      requestHandler: (Request request) {
        if (request.method == 'OPTIONS') {
          return Response.ok('', headers: _corsHeaders);
        }
        return null;
      },
      responseHandler: (Response response) =>
          response.change(headers: _corsHeaders),
    );
  }

  Map<String, String> get _corsHeaders => {
        'Access-Control-Allow-Origin': '*',
        'Access-Control-Allow-Methods': 'GET, POST, PUT, DELETE, OPTIONS',
        'Access-Control-Allow-Headers': 'Origin, Content-Type, Authorization',
      };

  static const int _maxBodySize = 10 * 1024 * 1024;

  /// 题库同步硬上限：防止一次响应把教师端和学生端内存同时撑爆。
  static const int _maxSyncBankContentBytes = 4 * 1024 * 1024;
  static const int _maxSyncOperationFileBytes = 4 * 1024 * 1024;
  static const int _maxSyncOperationTotalBytes = 7 * 1024 * 1024;
  static const int _maxSyncResponseBytes = 16 * 1024 * 1024;
  Middleware limitBodySize() {
    return createMiddleware(
      requestHandler: (Request request) {
        final contentLength = request.contentLength;
        if (contentLength != null && contentLength > _maxBodySize) {
          AppLogger.log('警告: 请求体过大 ($contentLength bytes)，已拒绝');
          return Response(413,
              body: json.encode({'error': '请求体过大，最大支持 10MB'}),
              headers: {'Content-Type': 'application/json; charset=utf-8'});
        }
        return null;
      },
    );
  }

  static const int _maxNameLength = 50;
  static const int _maxPasswordLength = 128;

  Response? _validateInputLength(
      String name, String password, String classId, String bankName) {
    if (name.length > _maxNameLength) {
      return jsonResponse(
          {'success': false, 'error': '姓名过长（最多 $_maxNameLength 字符）'},
          status: 400);
    }
    if (password.length > _maxPasswordLength) {
      return jsonResponse(
          {'success': false, 'error': '密码过长（最多 $_maxPasswordLength 字符）'},
          status: 400);
    }
    if (classId.length > _maxNameLength) {
      return jsonResponse(
          {'success': false, 'error': '班级名称过长（最多 $_maxNameLength 字符）'},
          status: 400);
    }
    if (bankName.length > _maxNameLength) {
      return jsonResponse(
          {'success': false, 'error': '题库名称过长（最多 $_maxNameLength 字符）'},
          status: 400);
    }
    return null;
  }

  Future<Map<String, dynamic>?> loadQuestionBank(String bankName) async {
    if (_questionBankCache.containsKey(bankName)) {
      return _questionBankCache[bankName];
    }
    if (_questionBankLoading.containsKey(bankName)) {
      return _questionBankLoading[bankName];
    }
    final future = _doLoadQuestionBank(bankName);
    _questionBankLoading[bankName] = future;
    try {
      return await future;
    } finally {
      _questionBankLoading.remove(bankName);
    }
  }

  Future<Map<String, dynamic>?> _doLoadQuestionBank(String bankName) async {
    final bankPath = path.join(questionBankDir, bankName, '题库.json');
    final file = File(bankPath);
    if (await file.exists()) {
      final content = await file.readAsString();
      // 【性能优化】大题库 JSON 解析放到独立 isolate，
      // 避免解析期间阻塞 UI 线程（学生端并发请求高峰时防止掉帧）。
      final data = await Isolate.run(
          () => jsonDecode(content) as Map<String, dynamic>);
      _questionBankCache[bankName] = data;
      return data;
    }
    return null;
  }

  void clearQuestionBankCache([String? bankName]) {
    if (bankName != null) {
      _questionBankCache.remove(bankName);
      _questionBankLoading.remove(bankName);
    } else {
      _questionBankCache.clear();
      _questionBankLoading.clear();
    }
    _enforceCacheLimit(_questionBankCache, _maxQuestionBankCacheSize);
  }

  void clearStudentCache([String? classId]) {
    if (classId != null) {
      _studentCache.remove(classId);
    } else {
      _studentCache.clear();
    }
  }

  /// 【热更新】强制从数据库重新读取班级学生数据并覆盖缓存。
  ///
  /// 旧实现需要防「脏数据被磁盘覆盖」，改 SQLite 后写入即落库，
  /// 缓存与库天然一致，这里只做纯粹的重新加载。
  Future<bool> refreshClassFromDisk(String classId) async {
    try {
      final students = await _classRepo.studentsOf(classId);
      _studentCache[classId] = students;
      return true;
    } catch (e) {
      AppLogger.log('重新加载班级 $classId 学生数据失败: $e');
      _studentCache.remove(classId);
      return false;
    }
  }

  /// 兼容旧调用点：SQLite 下写入已即时提交，无需再「落盘」
  Future<void> flushClassStudentsNow(String classId) async {
    // 空实现：所有写操作已即时提交到数据库。
  }

  void _enforceCacheLimit(Map cache, int maxSize) {
    while (cache.length > maxSize) {
      final firstKey = cache.keys.first;
      cache.remove(firstKey);
      AppLogger.log('缓存超过上限($maxSize)，移除: $firstKey');
    }
  }

  /// 全部班级 ID（来自 classes 表；查询失败时回退到缓存快照）
  Future<List<String>> getAllClassIdsAsync() async {
    try {
      final classes = await _classRepo.allClassIds();
      _classIdCache = classes;
      return classes;
    } catch (e) {
      AppLogger.log('读取班级列表失败: $e');
      return _classIdCache;
    }
  }

  /// 同步版本：返回最近一次查询缓存的班级列表
  List<String> getAllClassIds() => _classIdCache;

  /// 创建班级（v051）：班级名由调用方按「<年份>级<两位班号>班」拼好。
  ///
  /// 已存在同名班级时返回 false，不做任何修改。
  Future<bool> createClass(String classId) async {
    final name = classId.trim();
    if (name.isEmpty) return false;
    try {
      final existing = await _classRepo.allClassIds();
      if (existing.contains(name)) return false;
      await _classRepo.ensureClass(name);
      _studentCache[name] = <Map<String, dynamic>>[];
      await _refreshClassIdCache();
      AppLogger.log('创建班级: $name');
      return true;
    } catch (e) {
      AppLogger.log('创建班级失败($name): $e');
      return false;
    }
  }

  /// 重命名班级（v051）：把整班学生与历史成绩/错题/积分记录搬到新名字下。
  ///
  /// 用于「初一01班 → 2026级01班」这类命名统一。目标班级已有学生时拒绝执行，
  /// 整个过程在单个事务里完成，失败时旧班级保持原样。
  Future<bool> renameClass(String oldClassId, String newClassId) async {
    final from = oldClassId.trim();
    final to = newClassId.trim();
    if (from.isEmpty || to.isEmpty || from == to) return false;
    try {
      final moved = await AppDatabase.instance.transaction<bool>((txn) async {
        final occupied = await txn.query(
          DbSchema.studentsTable,
          columns: ['id'],
          where: 'class_id = ?',
          whereArgs: [to],
          limit: 1,
        );
        if (occupied.isNotEmpty) return false;
        await _classRepo.moveStudents(
          oldClassId: from,
          newClassId: to,
          deleteOldClass: false,
          executor: txn,
        );
        await _scoreRepo.moveClassRecords(
          oldClassId: from,
          newClassId: to,
          executor: txn,
        );
        await _classRepo.deleteClass(from, executor: txn);
        return true;
      });
      if (!moved) return false;
      _studentCache.remove(from);
      await preloadAllClassCaches();
      AppLogger.log('重命名班级: $from -> $to');
      return true;
    } catch (e) {
      AppLogger.log('重命名班级失败($from -> $to): $e');
      return false;
    }
  }

  /// 删除班级（v053）：先把该班数据打包备份，再整班清除。
  ///
  /// 备份落在 `class_backup/`，不在界面展示；备份失败时：
  /// [keepDataOnBackupFailure] 为 true（默认）则放弃删除并返回 null，
  /// 确保老师不会在「没有备份」的情况下丢掉班级数据。
  ///
  /// 返回备份 zip 路径；删除失败或主动放弃时返回 null。
  Future<String?> deleteClassWithBackup(
    String classId, {
    bool keepDataOnBackupFailure = true,
  }) async {
    final id = classId.trim();
    if (id.isEmpty) return null;
    try {
      final existing = await _classRepo.allClassIds();
      if (!existing.contains(id)) return null;

      final backupPath = await ClassBackup.exportClass(id);
      if (backupPath == null && keepDataOnBackupFailure) {
        AppLogger.log('班级备份失败，放弃删除: $id');
        return null;
      }

      // 待收卷队列以学生 id 为键，删除前先记录，稍后一并清掉
      final studentIds = _studentCache[id]
              ?.map((s) => s['id']?.toString() ?? '')
              .where((s) => s.isNotEmpty)
              .toList() ??
          const <String>[];

      await AppDatabase.instance.transaction<void>((txn) async {
        for (final table in ClassBackup.classScopedTables) {
          try {
            await txn.delete(
              table,
              where: 'class_id = ?',
              whereArgs: [id],
            );
          } catch (e) {
            // 单表失败不阻断其它表清理
            AppLogger.log('删除 $table 中 $id 的记录失败（跳过）: $e');
          }
        }
        // students 有 ON DELETE CASCADE，这里显式删一次更直观
        await txn.delete(
          DbSchema.studentsTable,
          where: 'class_id = ?',
          whereArgs: [id],
        );
        await _classRepo.deleteClass(id, executor: txn);
      });

      _studentCache.remove(id);
      for (final studentId in studentIds) {
        _collectRequests.remove(studentId);
      }
      await preloadAllClassCaches();

      // 被删的是当前活跃班级时，回退到剩余班级的第一个（与启动逻辑一致）
      if (_activeClass == id) {
        final remaining = await _classRepo.allClassIds();
        _activeClass = remaining.isEmpty ? '' : remaining.first;
        AppLogger.log('活跃班级已切换到: $_activeClass');
      }

      AppLogger.log('已删除班级: $id（备份: $backupPath）');
      return backupPath;
    } catch (e) {
      AppLogger.log('删除班级失败($id): $e');
      return null;
    }
  }

  /// 同步读取班级名单：只读内存缓存
  ///
  /// 数据源为 SQLite，缓存由 [preloadAllClassCaches] 或
  /// [refreshClassFromDisk] 填充；未命中时返回空列表，
  /// 需要数据请改用 [loadClassStudentsAsync]。
  List<Map<String, dynamic>> loadClassStudents(String classId) {
    return _studentCache[classId] ?? <Map<String, dynamic>>[];
  }

  Future<List<Map<String, dynamic>>> loadClassStudentsAsync(
      String classId) async {
    if (_studentCache.containsKey(classId)) return _studentCache[classId]!;
    try {
      final students = await _classRepo.studentsOf(classId);
      _studentCache[classId] = students;
      return students;
    } catch (e) {
      AppLogger.log('异步加载班级 $classId 学生数据失败: $e');
      return <Map<String, dynamic>>[];
    }
  }

  /// 【性能优化】预热所有班级的学生缓存。
  ///
  /// SQLite 下一次查询即可取回全部班级名单，不再逐目录读 JSON，
  /// 让 UI（如学生管理页 build 内）的同步 loadClassStudents 全部命中内存缓存。
  Future<void> preloadAllClassCaches() async {
    try {
      final byClass = await _classRepo.allStudentsByClass();
      _studentCache
        ..clear()
        ..addAll(byClass);
      _classIdCache = await _classRepo.allClassIds();
    } catch (e) {
      AppLogger.log('预热班级缓存失败: $e');
    }
  }

  Future<bool> replaceClassStudents(
      String classId, List<Map<String, dynamic>> students) async {
    try {
      await _classRepo.replaceStudents(classId, students);
      _studentCache[classId] =
          students.map((s) => Map<String, dynamic>.from(s)).toList();
      await _refreshClassIdCache();
      return true;
    } catch (e) {
      AppLogger.log('替换班级 $classId 学生数据失败: $e');
      return false;
    }
  }

  Future<bool> saveStudentToClass(
      String classId, Map<String, dynamic> student) async {
    try {
      await _classRepo.upsertStudent(classId, student);
      final students = loadClassStudents(classId);
      final index = students.indexWhere((s) => s['id'] == student['id']);
      if (index != -1) {
        students[index] = Map<String, dynamic>.from(student);
      } else {
        students.add(Map<String, dynamic>.from(student));
      }
      _studentCache[classId] = students;
      await _refreshClassIdCache();
      return true;
    } catch (e) {
      AppLogger.log('保存学生到班级 $classId 失败: $e');
      return false;
    }
  }

  /// 单学生在班级之间移动（单事务：旧班删除 + 新班写入）
  ///
  /// 旧实现是两次独立写：先从旧班名单删除，再写入新班；
  /// 第二步失败时学生会同时从两个班消失，且调用方无法感知。
  Future<bool> moveStudentToClass({
    required String oldClassId,
    required String newClassId,
    required Map<String, dynamic> student,
  }) async {
    final studentId = student['id']?.toString() ?? '';
    if (studentId.isEmpty) return false;
    try {
      await AppDatabase.instance.transaction((txn) async {
        await _classRepo.ensureClass(newClassId, executor: txn);
        if (oldClassId != newClassId) {
          await _classRepo.deleteStudent(oldClassId, studentId, executor: txn);
        }
        await _classRepo.upsertStudent(newClassId, student, executor: txn);
      });
      await refreshClassFromDisk(oldClassId);
      await refreshClassFromDisk(newClassId);
      await _refreshClassIdCache();
      return true;
    } catch (e) {
      AppLogger.log('学生跨班移动失败($oldClassId -> $newClassId): $e');
      return false;
    }
  }

  /// 删除某班级的单个学生
  Future<void> removeStudentFromClass(String classId, String studentId) async {
    try {
      await _classRepo.deleteStudent(classId, studentId);
      final students = loadClassStudents(classId)
        ..removeWhere((s) => s['id']?.toString() == studentId);
      _studentCache[classId] = students;
    } catch (e) {
      AppLogger.log('删除学生失败($classId/$studentId): $e');
    }
  }

  /// 刷新班级 ID 缓存（新增/删除班级后调用）
  Future<void> _refreshClassIdCache() async {
    try {
      _classIdCache = await _classRepo.allClassIds();
    } catch (e) {
      AppLogger.log('刷新班级列表缓存失败: $e');
    }
  }

  /// 兼容旧调用点：写入已即时落库，无需再刷新
  Future<void> _flushAllDirty() async {}

  List<Map<String, dynamic>> loadAllStudents() {
    final allStudents = <Map<String, dynamic>>[];
    for (final classId in getAllClassIds()) {
      allStudents.addAll(loadClassStudents(classId));
    }
    return allStudents;
  }

  Future<Map<String, dynamic>?> findStudentByDevice(
      String computerName, String ip,
      {String studentId = ''}) async {
    // 学生登录范围严格限定为教师最近一次同步的活跃班级，避免跨班自动登录。
    if (_activeClass.isEmpty) return null;
    // 【热更新】查找前强制重读磁盘最新名单，确保教师端保存/删除学生立即生效
    await refreshClassFromDisk(_activeClass);
    final students = await loadClassStudentsAsync(_activeClass);
    // 电脑名按忽略大小写比较（Windows 主机名可能存在大小写差异，之前精确匹配会导致设备匹配失败，学生端无法自动登录）
    String normName(String? v) => (v ?? '').trim().toLowerCase();
    final nComputerName = normName(computerName);

    // 1) 优先按学生端上次登录的学生 id 命中：
    //    同一台电脑可能被多名学生注册过（computer_name 相同），
    //    用 id 可以确保自动登录回本机上一次登录的那名学生。
    //    同时要求该学生的电脑名与本机一致，避免配置文件被拷到别的机器后串号。
    if (studentId.isNotEmpty && nComputerName.isNotEmpty) {
      for (final s in students) {
        if (s['id']?.toString() != studentId) continue;
        if (normName(s['computer_name'] ?? '') == nComputerName) return s;
      }
    }

    // 2) 电脑名 + IP 精确匹配（允许 DHCP 更换 IP，故后面还有电脑名兜底）
    if (nComputerName.isNotEmpty) {
      for (final s in students) {
        final sIp = (s['ip'] ?? '').toString().trim();
        if (normName(s['computer_name'] ?? '') == nComputerName &&
            sIp == ip.trim()) {
          return s;
        }
      }
    }

    // 3) 仅按电脑名兜底：命中多条时取最近登录/心跳的一条，
    //    不能直接返回列表第一条，否则会登成同机名的其他学生。
    if (nComputerName.isEmpty) return null;
    final matched = students
        .where((s) => normName(s['computer_name'] ?? '') == nComputerName)
        .toList();
    if (matched.isEmpty) return null;
    if (matched.length == 1) return matched.first;

    DateTime lastActiveAt(Map<String, dynamic> s) {
      var latest = DateTime.fromMillisecondsSinceEpoch(0);
      // last_login 已不再落库，按最后心跳与注册时间取较晚者
      for (final key in ['last_heartbeat', 'register_time']) {
        final parsed = DateTime.tryParse(s[key]?.toString() ?? '');
        if (parsed != null && parsed.isAfter(latest)) latest = parsed;
      }
      return latest;
    }

    matched.sort((a, b) => lastActiveAt(b).compareTo(lastActiveAt(a)));
    return matched.first;
  }

  /// 更新学生积分（统一账本方案）。
  ///
  /// v050 起积分只认 points_ledger 一张表：手动调整写一行 `source = 'adjust'`
  /// 的账本记录（`points` 即 delta，可正可负），然后重算 `students.points` 缓存。
  /// 不再走「整班重写积分调整表.json」那条路径——那条路径会把整张账本表
  /// 按内存快照重插一遍，容易和并发写入互相覆盖。
  ///
  /// [classId] 非空时只在该班级内查找（教师端按当前选择班级操作）。
  Future<Map<String, dynamic>?> updateStudentPoints(String studentId, int delta,
      {String? classId}) async {
    final candidates = <String>[
      if (classId != null && classId.isNotEmpty) classId,
      if (_activeClass.isNotEmpty) _activeClass,
      ...getAllClassIds(),
    ];
    final seen = <String>{};
    for (final candidate in candidates) {
      if (!seen.add(candidate)) continue;
      final students = loadClassStudents(candidate);
      final student = students
          .where((s) => s['id']?.toString() == studentId)
          .cast<Map<String, dynamic>?>()
          .firstOrNull;
      if (student == null) continue;

      final saved = await _scoreRepo.insertLedgerRow(
        candidate,
        studentId: studentId,
        studentName: student['name']?.toString() ?? '',
        points: delta,
        source: 'adjust',
        date: DateTime.now(),
      );
      if (saved <= 0) {
        AppLogger.log('积分账本写入失败，delta 未生效: $studentId $delta');
        return null;
      }

      await _syncStudentTotalPoints(candidate, studentId);

      final updatedPoints =
          _cachedPoints(candidate, studentId) ?? _parsePointsValue(student['points']);
      AppLogger.log(
          '学生 $classId/$studentId 积分调整 $delta，重算后总积分=$updatedPoints');
      return {'points': updatedPoints};
    }
    return null;
  }

  Response jsonResponse(Map<String, dynamic> data, {int status = 200}) {
    return Response(status, body: json.encode(data), headers: {
      'Content-Type': 'application/json; charset=utf-8',
      ..._corsHeaders
    });
  }

  Future<void> startServer(int port) async {
    if (_server != null) return;

    final dir = Directory(_informationRoot);
    if (!await dir.exists()) await dir.create(recursive: true);

    await _loadTypingConfig();
    await _loadPointsExchangeConfig();
    await _loadExamControlState();
    // 【网页任务】加载按班级配置的任务网址
    await _loadWebTaskConfig();
    // 【在线升级】加载全局开关配置
    await _loadOnlineUpdateConfig();
    // 【AI 助手】加载配置 + 初始化历史文件
    await AiAssistantService.instance.init();

    // 【修复】启动时预填充 _studentCache，避免登录时找不到已有学生
    await _preloadStudentCache();

    // 【v051】活跃班级不再写死「初一01班」：默认取数据库里第一个真实班级
    if (_activeClass.isEmpty || !getAllClassIds().contains(_activeClass)) {
      final classIds = List<String>.from(getAllClassIds())..sort();
      _activeClass = classIds.isEmpty ? '' : classIds.first;
      AppLogger.log('活跃班级默认值: ${_activeClass.isEmpty ? "(还没有班级)" : _activeClass}');
    }

    // 【v050】积分只认 points_ledger：启动时按新口径重建一次账本
    await _rebuildPointsLedgerOnce();

    AppLogger.log('启动 HTTP API 服务器...');
    AppLogger.log('题库目录: $questionBankDir');
    AppLogger.log('学生数据目录: $_informationRoot');

    final router = Router();

    // 健康检查
    router.get(
        '/api/health',
        (Request request) => jsonResponse(
            {'status': 'ok', 'timestamp': DateTime.now().toIso8601String()}));

    // 教师状态检查
    router.get('/api/teacher/status',
        (Request request) => jsonResponse({'active': _isTeacherActive}));

    // ============ 认证 API ============

    router.post('/api/auth/login', (Request request) async {
      try {
        final body = await request.readAsString();
        final data = json.decode(body) as Map<String, dynamic>;
        final name = data['name'] as String? ?? '';
        final password = data['password'] as String? ?? '';
        final computerName = data['computer_name'] as String? ?? '';
        final ip = data['ip'] as String? ?? '';

        if (name.isEmpty || password.isEmpty) {
          return jsonResponse({'success': false, 'message': '姓名和密码不能为空'},
              status: 400);
        }

        final loginError = _validateInputLength(name, password, '', '');
        if (loginError != null) return loginError;

        if (_activeClass.isNotEmpty) {
          // 【热更新】登录前强制重读磁盘最新名单，教师端刚删掉/改掉的学生立即失效
          await refreshClassFromDisk(_activeClass);
          final students = loadClassStudents(_activeClass);
          for (final s in students) {
            if (s['name'] == name && s['password'] == password) {
              // 保留学生原始班级，不受 _activeClass 影响
              final originalClassId = s['class_id'] as String? ?? _activeClass;
              s['computer_name'] = computerName;
              s['ip'] = ip;
              // 保存到学生原始班级，而不是 _activeClass
              final saved = await saveStudentToClass(originalClassId, s);
              if (!saved) {
                return jsonResponse(
                    {'success': false, 'message': '保存学生信息失败，请稍后重试'},
                    status: 503);
              }
              return jsonResponse({
                'success': true,
                'data': {
                  'user': {
                    'id': s['id'],
                    'name': s['name'],
                    'role': 'student',
                    'class_id': s['class_id'],
                    'computer_name': computerName,
                    'ip': ip,
                    'points': s['points'] ?? 0,
                  },
                  'token':
                      'student_${s['id']}_${DateTime.now().millisecondsSinceEpoch}',
                }
              });
            }
          }
        }

        // 未在当前活跃班级命中：检查该学生是否在其他班级，
        // 给出明确提示，避免学生把「不在上课班级」误认为「教师端没开 / 密码错误」。
        try {
          final allClassIds = await getAllClassIdsAsync();
          for (final classId in allClassIds) {
            if (classId == _activeClass) continue;
            await refreshClassFromDisk(classId);
            final students = await loadClassStudentsAsync(classId);
            for (final s in students) {
              if (s['name'] == name && s['password'] == password) {
                return jsonResponse({
                  'success': false,
                  'error_code': 'not_in_active_class',
                  'message':
                      '你不在当前上课班级（$_activeClass），请等待老师切换班级后再登录',
                }, status: 403);
              }
            }
          }
        } catch (e) {
          AppLogger.log('跨班查找学生失败: $e');
        }

        return jsonResponse(
            {'success': false, 'message': '姓名或密码错误，请确认已在当前班级注册'},
            status: 401);
      } catch (e) {
        return jsonResponse({'success': false, 'message': '登录失败: $e'},
            status: 500);
      }
    });

    router.post('/api/auth/register', (Request request) async {
      try {
        final body = await request.readAsString();
        final data = json.decode(body) as Map<String, dynamic>;
        final name = data['name'] as String? ?? '';
        final password = data['password'] as String? ?? '';
        final classId = data['class_id'] as String? ?? '';
        final computerName = data['computer_name'] as String? ?? '';
        final ip = data['ip'] as String? ?? '';

        if (name.isEmpty || password.isEmpty || classId.isEmpty) {
          return jsonResponse({'success': false, 'message': '姓名、密码和班级不能为空'},
              status: 400);
        }

        final registerError = _validateInputLength(name, password, classId, '');
        if (registerError != null) return registerError;

        final existingStudents = loadClassStudents(classId);
        final existingIndex =
            existingStudents.indexWhere((s) => s['name'] == name);
        if (existingIndex != -1) {
          final existing = existingStudents[existingIndex];
          // 【CR4-01 修复】同名注册必须能证明"是本人"：
          //   ① 密码一致；或 ② 同一台电脑（computer_name 一致，忽略大小写）。
          // 二者都不满足时拒绝，避免知道姓名即可改密码接管账号。
          final existingPassword = existing['password']?.toString() ?? '';
          final samePassword = existingPassword == password;
          final existingComputer =
              (existing['computer_name']?.toString() ?? '').trim();
          final sameDevice = computerName.trim().isNotEmpty &&
              existingComputer.toLowerCase() ==
                  computerName.trim().toLowerCase();
          if (!samePassword && !sameDevice) {
            AppLogger.log('拒绝同名注册(疑似冒名): $name 班级=$classId');
            return jsonResponse({
              'success': false,
              'error_code': 'name_taken',
              'message': '该姓名已在班级注册，请直接登录；忘记密码请联系教师重置',
            }, status: 409);
          }
          existing['password'] = password;
          existing['computer_name'] = computerName;
          existing['ip'] = ip;
          final saved = await saveStudentToClass(classId, existing);
          if (!saved) {
            return jsonResponse(
                {'success': false, 'message': '保存学生信息失败，请稍后重试'},
                status: 503);
          }
          return jsonResponse({
            'success': true,
            'data': {
              'user': {
                'id': existing['id'],
                'name': existing['name'],
                'role': 'student',
                'class_id': classId,
                'computer_name': computerName,
                'ip': ip,
                'points': existing['points'] ?? 0,
              },
              'token':
                  'student_${existing['id']}_${DateTime.now().millisecondsSinceEpoch}',
            }
          });
        }

        final studentId = (_nextStudentId++).toString();
        final student = {
          'id': studentId,
          'name': name,
          'password': password,
          'class_id': classId,
          'computer_name': computerName,
          'ip': ip,
          'points': 0,
          'register_time': DateTime.now().toIso8601String(),
        };
        final saved = await saveStudentToClass(classId, student);
        if (!saved) {
          return jsonResponse(
              {'success': false, 'message': '保存学生信息失败，请稍后重试'},
              status: 503);
        }
        AppLogger.log('学生注册成功: $name (班级: $classId)');
        return jsonResponse({
          'success': true,
          'data': {
            'user': {
              'id': studentId,
              'name': name,
              'role': 'student',
              'class_id': classId,
              'computer_name': computerName,
              'ip': ip,
              'points': 0,
            },
            'token':
                'student_${studentId}_${DateTime.now().millisecondsSinceEpoch}',
          }
        });
      } catch (e) {
        return jsonResponse({'success': false, 'message': '注册失败: $e'},
            status: 500);
      }
    });

    // ============ 打字配置 API ============

    router.get(
        '/api/typing-config',
        (Request request) =>
            jsonResponse({'success': true, 'data': typingConfig}));

    router.get('/api/typing-config/<type>', (Request request, String type) {
      if (type != 'chinese' && type != 'english') {
        return jsonResponse({'success': false, 'error': '类型无效'}, status: 400);
      }
      return jsonResponse({'success': true, 'data': typingConfig[type]});
    });

    router.post('/api/typing-config', (Request request) async {
      try {
        final body = await request.readAsString();
        final data = json.decode(body) as Map<String, dynamic>;
        if (data.containsKey('chinese')) {
          final chinese = data['chinese'] as Map<String, dynamic>;
          typingConfig['chinese'] = {
            'time_limit':
                chinese['time_limit'] ?? typingConfig['chinese']['time_limit'],
            'target_chars': chinese['target_chars'] ??
                typingConfig['chinese']['target_chars'],
            'target_speed': chinese['target_speed'] ??
                typingConfig['chinese']['target_speed'],
            'points_per_error': chinese['points_per_error'] ??
                typingConfig['chinese']['points_per_error'],
            'random': chinese['random'] ?? typingConfig['chinese']['random'],
            'selected_article_index': chinese['selected_article_index'],
          };
        }
        if (data.containsKey('english')) {
          final english = data['english'] as Map<String, dynamic>;
          typingConfig['english'] = {
            'time_limit':
                english['time_limit'] ?? typingConfig['english']['time_limit'],
            'target_chars': english['target_chars'] ??
                typingConfig['english']['target_chars'],
            'target_speed': english['target_speed'] ??
                typingConfig['english']['target_speed'],
            'points_per_error': english['points_per_error'] ??
                typingConfig['english']['points_per_error'],
            'random': english['random'] ?? typingConfig['english']['random'],
            'selected_article_index': english['selected_article_index'],
          };
        }
        // 保存到本地文件
        final configSaved = await _saveTypingConfig();
        if (!configSaved) {
          return jsonResponse(
            {
              'success': false,
              'error': '配置保存失败，请稍后重试',
            },
            status: 503,
          );
        }
        AppLogger.log('打字配置已更新: $typingConfig');
        return jsonResponse({'success': true, 'data': typingConfig});
      } catch (e) {
        return jsonResponse({'success': false, 'error': '更新配置失败: $e'},
            status: 500);
      }
    });

    // 教师激活/停用控制
    router.post('/api/teacher/activate', (Request request) {
      _isTeacherActive = true;
      AppLogger.log('教师端已激活（通过 API）');
      return jsonResponse({'success': true, 'active': true});
    });

    router.post('/api/teacher/deactivate', (Request request) {
      _isTeacherActive = false;
      AppLogger.log('教师端已停用（通过 API）');
      return jsonResponse({'success': true, 'active': false});
    });

    // 获取当前活跃班级
    router.get(
        '/api/active-class',
        (Request request) =>
            jsonResponse({'success': true, 'class_id': _activeClass}));

    // 设置当前活跃班级
    router.post('/api/active-class', (Request request) async {
      try {
        final body = await request.readAsString();
        final data = json.decode(body) as Map<String, dynamic>;
        final requested = data['class_id'] as String? ?? '';
        final existing = getAllClassIds();
        String resolved = requested;
        if (resolved.isEmpty || !existing.contains(resolved)) {
          // 【v051】班级改成年份命名后，学生端可能还记着旧名字（如「初一01班」），
          // 不要硬塞一个不存在的班级，回退到第一个真实班级。
          resolved = existing.isEmpty ? '' : (List<String>.from(existing)..sort()).first;
        }
        if (resolved.isEmpty) {
          return jsonResponse({'success': false, 'error': '还没有班级，请先在教师端创建班级'},
              status: 200);
        }
        _activeClass = resolved;
        // 【热更新】设置活跃班级的同时立即从磁盘载入最新名单，后续登录直接命中新数据
        await refreshClassFromDisk(_activeClass);
        AppLogger.log('设置活跃班级: $_activeClass');
        return jsonResponse({'success': true, 'class_id': _activeClass});
      } catch (e) {
        return jsonResponse({'success': false, 'error': '设置失败: $e'},
            status: 500);
      }
    });

    // 获取已有班级列表
    router.get(
        '/api/student/classes',
        (Request request) =>
            jsonResponse({'success': true, 'classes': getAllClassIds()}));

    // ============ 网页任务（学生端「任务测试」） ============

    // 查询全局网页任务（所有班级共用一份）
    router.get('/api/web-task', (Request request) {
      return jsonResponse({
        'success': true,
        'data': getWebTask(),
      });
    });

    // 保存全局网页任务（url 为空表示清除）
    router.post('/api/web-task', (Request request) async {
      try {
        final body = await request.readAsString();
        final data = json.decode(body) as Map<String, dynamic>;

        final url = (data['url'] as String? ?? '').trim();
        final title = (data['title'] as String? ?? '').trim();
        final enabled = data['enabled'] != false;

        if (url.isNotEmpty && HttpServerService.normalizeWebTaskUrl(url) == null) {
          return jsonResponse(
              {'success': false, 'error': '只支持 http / https 网址'},
              status: 400);
        }

        final ok = await setWebTask(
          title: title,
          url: url,
          enabled: enabled,
        );
        if (!ok) {
          return jsonResponse(
              {'success': false, 'error': '网址格式不正确，只支持 http / https'},
              status: 400);
        }
        AppLogger.log('网页任务已保存: 网址=${getWebTask()['url']}, 启用=$enabled');
        return jsonResponse({
          'success': true,
          'data': getWebTask(),
        });
      } catch (e) {
        AppLogger.log('保存网页任务失败: $e');
        return jsonResponse({'success': false, 'error': '保存失败: $e'},
            status: 500);
      }
    });

    // 获取题库列表
    router.get('/api/question-banks', (Request request) async {
      final dir = Directory(questionBankDir);
      if (!await dir.exists()) {
        return jsonResponse({'success': true, 'data': []});
      }
      final banks = <Map<String, dynamic>>[];
      await for (final entity in dir.list()) {
        if (entity is Directory) {
          banks.add({'name': path.basename(entity.path), 'path': entity.path});
        }
      }
      return jsonResponse({'success': true, 'data': banks});
    });

    // 获取当前激活的题库
    router.get(
        '/api/active-bank',
        (Request request) =>
            jsonResponse({'success': true, 'bank': _activeBank ?? ''}));

    // 设置激活的题库
    router.post('/api/active-bank', (Request request) async {
      try {
        final body = await request.readAsString();
        final data = json.decode(body) as Map<String, dynamic>;
        final bank = data['bank'] as String?;
        if (bank == '__NO_EXAM__') {
          return jsonResponse({'success': false, 'error': '无效题库'},
              status: 400);
        }
        _activeBank = bank;

        // 从题库文件读取考试时间限制和提前交卷时间
        if (_activeBank != null) {
          _examTimeLimit = await _loadExamTimeLimitFromBank(_activeBank!);
          _earlySubmitMinutes =
              await _loadEarlySubmitMinutesFromBank(_activeBank!);
        }

        clearQuestionBankCache();
        AppLogger.log(
            '激活题库: $_activeBank, 考试时间: $_examTimeLimit 分钟, 提前交卷: $_earlySubmitMinutes 分钟');
        return jsonResponse({
          'success': true,
          'bank': _activeBank ?? '',
          'exam_time_limit': _examTimeLimit,
          'early_submit_minutes': _earlySubmitMinutes,
        });
      } catch (e) {
        return jsonResponse({'success': false, 'error': '设置失败: $e'},
            status: 500);
      }
    });

    // 获取课堂小测全局锁状态
    router.get('/api/exam-control', (Request request) => jsonResponse({
          'success': true,
          'exam_entry_disabled': _examEntryDisabled,
        }));

    // 设置/解除课堂小测全局锁（「此时无法进入课堂小测」）
    router.post('/api/exam-control', (Request request) async {
      try {
        final body = await request.readAsString();
        final data = json.decode(body);
        if (data is! Map) {
          return jsonResponse({'success': false, 'error': '参数错误'},
              status: 400);
        }
        final disabled = data['disabled'] == true;
        if (disabled && !_examEntryDisabled) {
          // 锁定时清空待收卷请求，避免解锁后立即误收卷（记录日志备查）
          final cleared = _collectRequests.keys.toList();
          _collectRequests.clear();
          await _logCollectRequests(
            cleared,
            classId: _activeClass,
            action: 'cleared_by_lock',
            message: '锁定课堂小测，清空待收卷请求',
          );
        }
        _examEntryDisabled = disabled;
        await _saveExamControlState();
        AppLogger.log('课堂小测全局锁: $_examEntryDisabled');
        return jsonResponse({
          'success': true,
          'exam_entry_disabled': _examEntryDisabled,
        });
      } catch (e) {
        return jsonResponse(
            {'success': false, 'error': '设置课堂小测状态失败: $e'},
            status: 500);
      }
    });

    // 下发收卷指令（仅对正在小测页面的学生生效，60 秒内有效）
    router.post('/api/exam-collect', (Request request) async {
      try {
        if (_examEntryDisabled) {
          return jsonResponse(
              {'success': false, 'error': '当前已锁定课堂小测，无法收卷'},
              status: 403);
        }
        final body = await request.readAsString();
        final data = json.decode(body);
        if (data is! Map) {
          return jsonResponse({'success': false, 'error': '参数错误'},
              status: 400);
        }
        final classId = data['class_id']?.toString() ?? '';
        final requestedIds = (data['student_ids'] as List<dynamic>? ?? [])
            .map((e) => e.toString())
            .toSet();
        if (classId.isEmpty || requestedIds.isEmpty) {
          return jsonResponse({'success': false, 'error': '缺少班级或学生列表'},
              status: 400);
        }
        final classStudentIds = loadClassStudents(classId)
            .map((s) => s['id']?.toString() ?? '')
            .toSet();
        final targets = requestedIds.where(classStudentIds.contains).toList();
        if (targets.isEmpty) {
          return jsonResponse({'success': false, 'error': '所选学生不在该班级'},
              status: 400);
        }

        final now = DateTime.now();
        for (final id in targets) {
          _collectRequests[id] = now;
        }
        _pruneCollectRequests();
        await _logCollectRequests(
          targets,
          classId: classId,
          action: 'issued',
          message: '下发收卷指令',
        );
        AppLogger.log('下发收卷: $classId ${targets.length} 人');
        return jsonResponse({'success': true, 'count': targets.length});
      } catch (e) {
        return jsonResponse({'success': false, 'error': '收卷失败: $e'},
            status: 500);
      }
    });

    // 学生端轮询：全局锁状态 + 本人收卷请求
    router.get('/api/student-control', (Request request) {
      _pruneCollectRequests();
      final studentId = request.url.queryParameters['student_id'] ?? '';
      final issuedAt = _collectRequests[studentId];
      final collectRequested = issuedAt != null &&
          DateTime.now().difference(issuedAt) <= _collectRequestTtl;
      return jsonResponse({
        'success': true,
        'exam_entry_disabled': _examEntryDisabled,
        'collect_requested': collectRequested,
      });
    });

    // 学生交卷后确认收卷，避免重复触发
    router.post('/api/exam-collect/ack', (Request request) async {
      try {
        final body = await request.readAsString();
        final data = json.decode(body);
        final studentId =
            data is Map ? (data['student_id']?.toString() ?? '') : '';
        if (studentId.isNotEmpty &&
            _collectRequests.remove(studentId) != null) {
          await _logCollectRequests(
            [studentId],
            classId: data is Map
                ? (data['class_id']?.toString() ?? _activeClass)
                : _activeClass,
            action: 'acked',
            message: '学生确认收卷',
          );
        }
        return jsonResponse({'success': true});
      } catch (e) {
        return jsonResponse({'success': false, 'error': '确认收卷失败: $e'},
            status: 500);
      }
    });

    // 原子更新后续登录使用的班级和题库。已有学生会话不在此处重新认证或改写。
    router.post('/api/sync-config', (Request request) async {
      try {
        final body = await request.readAsString();
        final data = json.decode(body) as Map<String, dynamic>;
        final classId = data['class_id'] as String?;
        final bank = data['bank'] as String?;
        if (bank == '__NO_EXAM__') {
          return jsonResponse({'success': false, 'error': '无效题库'},
              status: 400);
        }
        if (classId == null ||
            classId.isEmpty ||
            bank == null ||
            bank.isEmpty) {
          return jsonResponse({'success': false, 'error': '班级和题库不能为空'},
              status: 400);
        }

        final examTimeLimit = await _loadExamTimeLimitFromBank(bank);
        final earlySubmitMinutes = await _loadEarlySubmitMinutesFromBank(bank);
        _activeClass = classId;
        _activeBank = bank;
        _examTimeLimit = examTimeLimit;
        _earlySubmitMinutes = earlySubmitMinutes;
        clearQuestionBankCache();
        // 【热更新】同步班级时立即从磁盘载入最新名单，后续登录/自动登录直接使用
        await refreshClassFromDisk(classId);
        AppLogger.log('同步配置: 班级=$_activeClass, 题库=$_activeBank');
        return jsonResponse({
          'success': true,
          'class_id': _activeClass,
          'bank': _activeBank,
          'exam_time_limit': _examTimeLimit,
          'early_submit_minutes': _earlySubmitMinutes,
        });
      } catch (e) {
        return jsonResponse({'success': false, 'error': '同步配置失败: $e'},
            status: 500);
      }
    });

    // 同步题库文件到学生端（题库JSON + 操作题文件夹）
    router.post('/api/sync-bank-files', (Request request) async {
      try {
        final body = await request.readAsString();
        final data = json.decode(body) as Map<String, dynamic>;
        final bankName = data['bank'] as String?;

        AppLogger.log('收到同步请求: bankName=$bankName');

        if (bankName == null || bankName.isEmpty) {
          AppLogger.log('同步失败: 缺少题库名称');
          return jsonResponse({'success': false, 'error': '缺少题库名称'},
              status: 400);
        }
        // 只检查危险路径穿越字符，不限制中文括号等合法字符
        if (bankName.contains('..') ||
            bankName.contains('/') ||
            bankName.contains('\\')) {
          AppLogger.log('同步失败: 题库名称包含非法路径字符, bankName=$bankName');
          return jsonResponse({
            'success': false,
            'error_code': 'invalid_bank_name',
            'error': '题库名称不合法'
          }, status: 400);
        }

        // 使用原始名称读取文件（目录名可能是中文括号等合法字符）
        final bankPath = path.join(questionBankDir, bankName, '题库.json');
        final bankFile = File(bankPath);
        if (!await bankFile.exists()) {
          AppLogger.log('同步失败: 题库不存在, path=$bankPath');
          return jsonResponse({'success': false, 'error': '题库不存在'},
              status: 404);
        }
        if (await bankFile.length() > _maxSyncBankContentBytes) {
          return jsonResponse({
            'success': false,
            'error_code': 'sync_payload_too_large',
            'error': '题库内容过大，暂不支持同步'
          }, status: 413);
        }

        final bankContent = await bankFile.readAsString();
        var totalOperationBytes = 0;
        var estimatedResponseBytes = utf8.encode(bankContent).length + 256;

        // 收集操作题文件列表
        final operationPath = path.join(questionBankDir, bankName, '操作题');
        final operationDir = Directory(operationPath);
        final operationFiles = <Map<String, dynamic>>[];

        if (await operationDir.exists()) {
          final normalizedOperationPath = path.normalize(operationDir.path);
          await for (final entity in operationDir.list(recursive: true)) {
            if (entity is! File) continue;
            final normalizedEntityPath = path.normalize(entity.path);
            if (!path.isWithin(normalizedOperationPath, normalizedEntityPath)) {
              return jsonResponse({
                'success': false,
                'error_code': 'invalid_operation_path',
                'error': '操作题文件路径不合法'
              }, status: 400);
            }
            final relativePath = path
                .relative(normalizedEntityPath, from: normalizedOperationPath)
                .replaceAll('\\', '/');
            if (relativePath.isEmpty ||
                relativePath
                    .split('/')
                    .any((part) => part.isEmpty || part == '..')) {
              return jsonResponse({
                'success': false,
                'error_code': 'invalid_operation_path',
                'error': '操作题文件路径不合法'
              }, status: 400);
            }

            final fileSize = await entity.length();
            if (fileSize > _maxSyncOperationFileBytes ||
                totalOperationBytes + fileSize > _maxSyncOperationTotalBytes) {
              return jsonResponse({
                'success': false,
                'error_code': 'sync_payload_too_large',
                'error': '操作题文件总大小超过同步上限'
              }, status: 413);
            }
            final fileContent = await entity.readAsBytes();
            final base64Content = base64Encode(fileContent);
            totalOperationBytes += fileSize;
            estimatedResponseBytes += utf8.encode(relativePath).length +
                utf8.encode(base64Content).length +
                100;
            if (estimatedResponseBytes > _maxSyncResponseBytes) {
              return jsonResponse({
                'success': false,
                'error_code': 'sync_payload_too_large',
                'error': '题库同步响应过大，请拆分操作题文件后重试'
              }, status: 413);
            }
            operationFiles.add({
              'path': relativePath,
              'content': base64Content,
            });
          }
        }

        AppLogger.log('同步题库文件: $bankName, 操作题文件数: ${operationFiles.length}');

        return jsonResponse({
          'success': true,
          'bank_name': bankName,
          'bank_content': bankContent, // 题库JSON原始内容
          'operation_files': operationFiles,
        });
      } catch (e) {
        AppLogger.log('同步题库文件失败: $e');
        return jsonResponse({'success': false, 'error': '同步失败: $e'},
            status: 500);
      }
    });

    // 获取考试时间限制
    router.get(
        '/api/exam-time-limit',
        (Request request) => jsonResponse({
              'success': true,
              'exam_time_limit': _examTimeLimit,
            }));

    // 获取提前交卷时间（考试开始多少分钟后可交卷）
    router.get(
        '/api/early-submit-minutes',
        (Request request) => jsonResponse({
              'success': true,
              'early_submit_minutes': _earlySubmitMinutes,
            }));

    // 获取指定题库内容
    router.get('/api/question-banks/<bank_name>',
        (Request request, String bankName) async {
      // 【修复】对 bankName 进行 URL 解码，确保中文字符和特殊字符正确处理
      final decodedBankName = Uri.decodeComponent(bankName);
      AppLogger.log('获取题库内容: $bankName -> 解码后: $decodedBankName');
      final data = await loadQuestionBank(decodedBankName);
      if (data == null) {
        AppLogger.log(
            '题库文件不存在: ${path.join(questionBankDir, decodedBankName, '题库.json')}');
        return jsonResponse({'success': false, 'error': '题库不存在'}, status: 404);
      }
      return jsonResponse({'success': true, 'data': data});
    });

    // 获取学生详细数据
    router.get('/api/student-detail/<student_id>',
        (Request request, String studentId) async {
      try {
        Map<String, dynamic>? studentInfo;
        for (final classId in getAllClassIds()) {
          final students = loadClassStudents(classId);
          for (final s in students) {
            if (s['id'] == studentId) {
              studentInfo = Map<String, dynamic>.from(s);
              studentInfo['class_id'] = classId;
              break;
            }
          }
          if (studentInfo != null) break;
        }

        final examResults = <Map<String, dynamic>>[];
        final resolvedClassId = studentInfo?['class_id'] as String? ??
            _findClassByStudentId(studentId);
        if (resolvedClassId != null) {
          final examData =
              await _readScoreFileAsync(resolvedClassId, '小测成绩表.json');
          for (final r in (examData['records'] as List<dynamic>? ?? [])) {
            final record = r as Map<String, dynamic>;
            if (record['student_id'] == studentId) examResults.add(record);
          }

          final typingData =
              await _readScoreFileAsync(resolvedClassId, '中英文打字成绩表.json');
          final typingResults = <Map<String, dynamic>>[];
          for (final r in (typingData['records'] as List<dynamic>? ?? [])) {
            final record = r as Map<String, dynamic>;
            if (record['student_id'] == studentId) typingResults.add(record);
          }

          final wrongData =
              await _readScoreFileAsync(resolvedClassId, '错题记录.json');
          final wrongQuestions = <Map<String, dynamic>>[];
          for (final r in (wrongData['records'] as List<dynamic>? ?? [])) {
            final record = r as Map<String, dynamic>;
            if (record['student_id'] == studentId) wrongQuestions.add(record);
          }

          final pointsData =
              await _readScoreFileAsync(resolvedClassId, '积分增加详细表.json');
          final pointsRecords = <Map<String, dynamic>>[];
          for (final r in (pointsData['records'] as List<dynamic>? ?? [])) {
            final record = r as Map<String, dynamic>;
            if (record['student_id'] == studentId) pointsRecords.add(record);
          }

          return jsonResponse({
            'success': true,
            'student': studentInfo,
            'exam_results': examResults,
            'typing_results': typingResults,
            'wrong_questions': wrongQuestions,
            'points_records': pointsRecords,
          });
        }

        return jsonResponse({
          'success': true,
          'student': studentInfo,
          'exam_results': [],
          'typing_results': [],
          'wrong_questions': [],
          'points_records': []
        });
      } catch (e) {
        return jsonResponse({'success': false, 'error': '获取学生详情失败: $e'},
            status: 500);
      }
    });

    // 学生端通过IP和电脑名称查找学生信息
    router.post('/api/student/find', (Request request) async {
      try {
        final body = await request.readAsString();
        final data = json.decode(body) as Map<String, dynamic>;
        final computerName = data['computer_name'] ?? '';
        final ip = data['ip'] ?? '';
        final studentId = data['student_id']?.toString() ?? '';
        final foundStudent = await findStudentByDevice(computerName, ip,
            studentId: studentId);
        if (foundStudent != null) {
          // 【CR4-04 修复】自动登录只需要身份与班级，绝不能把密码回传给客户端。
          final safeStudent = Map<String, dynamic>.from(foundStudent)
            ..remove('password');
          // v050：积分只认 points_ledger，登录时按当前班级账本重算一次，
          // 避免把 students.points 里的历史快照当成本次登录的积分。
          final studentId = safeStudent['id']?.toString() ?? '';
          final classId = safeStudent['class_id']?.toString() ?? _activeClass;
          if (studentId.isNotEmpty && classId.isNotEmpty) {
            await _syncStudentTotalPoints(classId, studentId);
            safeStudent['points'] = _storedStudentPoints(classId, studentId);
          }
          return jsonResponse({'student': safeStudent});
        } else {
          return jsonResponse({'student': null});
        }
      } catch (e) {
        return jsonResponse({'success': false, 'error': '查找失败: $e'},
            status: 500);
      }
    });

    // 学生注册接口
    // 【CR4-02 修复】不再信任客户端传入的 id：
    //   - 优先按 name 定位同班已有学生，仅更新设备信息，绝不覆盖密码/积分；
    //   - 找不到才新建，id 由服务端生成。
    // 这样即使伪造请求传别人的 id，也无法覆盖他人档案。
    router.post('/api/student/register', (Request request) async {
      try {
        final body = await request.readAsString();
        final data = json.decode(body) as Map<String, dynamic>;
        final classId = data['class_id'] as String? ?? '';
        final name = data['name']?.toString().trim() ?? '';
        if (classId.isEmpty) {
          return jsonResponse({'success': false, 'error': '缺少class_id'},
              status: 400);
        }
        if (name.isEmpty) {
          return jsonResponse({'success': false, 'error': '缺少name'},
              status: 400);
        }

        final students = loadClassStudents(classId);
        final existingIndex =
            students.indexWhere((s) => s['name']?.toString() == name);

        if (existingIndex != -1) {
          final existing = students[existingIndex];
          existing['computer_name'] =
              data['computer_name'] ?? existing['computer_name'] ?? '';
          existing['ip'] = data['ip'] ?? existing['ip'] ?? '';
          existing['class_id'] = classId;
          final saved = await saveStudentToClass(classId, existing);
          if (!saved) {
            return jsonResponse(
                {'success': false, 'error': '保存学生信息失败，请稍后重试'},
                status: 503);
          }
          final safeExisting = Map<String, dynamic>.from(existing)
            ..remove('password');
          AppLogger.log('学生设备信息已更新: $name (班级: $classId)');
          return jsonResponse(
              {'success': true, 'message': '已更新', 'student': safeExisting});
        }

        final student = {
          'id': (_nextStudentId++).toString(),
          'name': name,
          'password': data['password'] ?? '',
          'class_id': classId,
          'computer_name': data['computer_name'] ?? '',
          'ip': data['ip'] ?? '',
          'points': 0,
          'register_time': DateTime.now().toIso8601String(),
        };
        final savedNew = await saveStudentToClass(classId, student);
        if (!savedNew) {
          return jsonResponse(
              {'success': false, 'error': '保存学生信息失败，请稍后重试'},
              status: 503);
        }
        final safeStudent = Map<String, dynamic>.from(student)
          ..remove('password');
        AppLogger.log('学生已注册到班级 $classId: $name');
        return jsonResponse(
            {'success': true, 'message': '注册成功', 'student': safeStudent});
      } catch (e) {
        return jsonResponse({'success': false, 'error': '注册失败: $e'},
            status: 500);
      }
    });

    // 更新学生积分
    router.post('/api/student/update-points', (Request request) async {
      try {
        final body = await request.readAsString();
        final data = json.decode(body) as Map<String, dynamic>;
        final studentId = data['student_id'] as String? ?? '';
        final delta = data['delta'] as int? ?? 0;
        final classId = data['class_id']?.toString() ?? '';
        if (studentId.isEmpty) {
          return jsonResponse({'success': false, 'error': '缺少student_id'},
              status: 400);
        }

        final result = await updateStudentPoints(studentId, delta,
            classId: classId.isEmpty ? null : classId);
        if (result != null) {
          return jsonResponse({'success': true, 'points': result['points']});
        } else {
          return jsonResponse({'success': false, 'error': '学生不存在'},
              status: 404);
        }
      } catch (e) {
        return jsonResponse({'success': false, 'error': '更新积分失败: $e'},
            status: 500);
      }
    });

    // 获取打字文章列表
    //
    // 注意：TypingArticleService 已改为 SQLite 异步查询，必须 await 后再编码；
    // 否则 json.encode(Future) 会抛异常，学生端打字页直接拿到 500。
    router.get('/api/typing-articles/<type>',
        (Request request, String type) async {
      if (type != 'chinese' && type != 'english') {
        return jsonResponse(
            {'success': false, 'error': '类型无效，支持 chinese 和 english'},
            status: 400);
      }
      try {
        final articles = await TypingArticleService.getAllArticles(type);
        return jsonResponse({'success': true, 'data': articles});
      } catch (e) {
        AppLogger.log('获取打字文章失败($type): $e');
        return jsonResponse({'success': false, 'error': '获取文章失败: $e'},
            status: 500);
      }
    });

    // 获取随机打字文章
    router.get('/api/typing-articles/<type>/random',
        (Request request, String type) async {
      if (type != 'chinese' && type != 'english') {
        return jsonResponse(
            {'success': false, 'error': '类型无效，支持 chinese 和 english'},
            status: 400);
      }
      final article = await TypingArticleService.getRandomArticle(type);
      if (article == null) {
        return jsonResponse({'success': false, 'error': '暂无文章'}, status: 404);
      }
      return jsonResponse({'success': true, 'content': article});
    });

    // ============ 成绩数据 API ============

    /// 学生端提交答题数据
    router.post('/api/exam/submit', (Request request) async {
      try {
        final body = await request.readAsString();
        final data = json.decode(body) as Map<String, dynamic>;
        final studentId = data['student_id'] as String? ?? '';
        final studentName = data['student_name'] as String? ?? '';
        final bankName = data['bank_name'] as String? ?? '';
        final score = data['score'] as int? ?? 0;
        final classId = data['class_id'] as String? ?? '';
        final questionsDetail =
            data['questions_detail'] as List<dynamic>? ?? [];
        final rawSubmissionId = data['submission_id']?.toString().trim() ?? '';

        if (studentId.isEmpty) {
          return jsonResponse({'success': false, 'error': '缺少student_id'},
              status: 400);
        }

        if (_examEntryDisabled) {
          return jsonResponse({
            'success': false,
            'error': '教师已设置此时无法进入课堂小测，暂不能交卷'
          }, status: 403);
        }

        final resolvedClassId =
            classId.isNotEmpty ? classId : _findClassByStudentId(studentId);
        if (resolvedClassId == null) {
          return jsonResponse({'success': false, 'error': '找不到学生班级'},
              status: 404);
        }

        // 计算积分
        final points = (score * 0.1).round();

        // 幂等键：旧版客户端未携带时按学生+时间生成，保证记录可被核验
        final submissionId = rawSubmissionId.isNotEmpty
            ? rawSubmissionId
            : '${studentId}_exam_${DateTime.now().millisecondsSinceEpoch}';
        final persistedAt = DateTime.now().toIso8601String();

        final wrongQuestions =
            questionsDetail.where((q) => q['is_correct'] == false).toList();
        final wrongCount = wrongQuestions.length;
        final totalCount = questionsDetail.length;

        // 单事务落盘：logs 幂等流水 + 成绩 + 错题 + 积分明细。
        //
        // 旧实现先写 logs、再分三次事务写业务表；第二步失败后学生端
        // /submission/verify 只查 logs 会误判“已落盘”，导致成绩永久丢失。
        bool duplicateExam = false;
        try {
          final inserted = await AppDatabase.instance.transaction<bool>((txn) async {
            final logId = await _logRepo.append(
              category: DbSchema.logCategorySubmission,
              message: '小测答卷提交',
              studentId: studentId,
              classId: resolvedClassId,
              submissionId: submissionId,
              detail: {
                'kind': 'exam',
                'exam_name': bankName,
                'score': score,
                'points': points,
                'submit_time': persistedAt,
              },
              executor: txn,
            );
            // 唯一索引冲突时 INSERT OR IGNORE 返回 0，说明是重复提交
            if (logId == 0) return false;

            await txn.insert(
              DbSchema.examRecordsTable,
              ScoreRepository.recordToRow(
                DbSchema.examRecordsTable,
                resolvedClassId,
                {
                  'student_id': studentId,
                  'student_name': studentName,
                  'exam_name': bankName,
                  'score': score,
                  'points': points,
                  'submit_time': persistedAt,
                },
              ),
            );

            await txn.insert(
              DbSchema.wrongQuestionsTable,
              ScoreRepository.recordToRow(
                DbSchema.wrongQuestionsTable,
                resolvedClassId,
                {
                  'student_id': studentId,
                  'student_name': studentName,
                  'exam_name': bankName,
                  'submit_time': persistedAt,
                  'wrong_questions': wrongQuestions,
                  'wrong_count': wrongCount,
                  'total_count': totalCount,
                },
              ),
            );

            if (points > 0) {
              await txn.insert(
                DbSchema.pointsLedgerTable,
                ScoreRepository.recordToRow(
                  DbSchema.pointsLedgerTable,
                  resolvedClassId,
                  {
                    'student_id': studentId,
                    'student_name': studentName,
                    'points': points,
                    'score': score,
                    'date': persistedAt,
                    'source': 'exam',
                    'exam_name': bankName,
                  },
                ),
              );
            }
            return true;
          });
          duplicateExam = !inserted;
        } catch (e) {
          AppLogger.log('答卷事务写入失败: $e');
          return jsonResponse({
            'success': false,
            'saved': false,
            'verified': false,
            'submission_id': submissionId,
            'error': '成绩写入失败，请稍后重试'
          }, status: 503);
        }

        if (duplicateExam) {
          AppLogger.log('答卷重复提交，已幂等忽略: $studentId - $bankName');
          final totalPoints = _storedStudentPoints(resolvedClassId, studentId);
          return jsonResponse({
            'success': true,
            'message': '重复提交，已忽略',
            'saved': true,
            'verified': true,
            'duplicate': true,
            'submission_id': submissionId,
            'record_id': submissionId,
            'persisted_at': persistedAt,
            'data': {
              'score': score,
              'points': points,
              'total_points': totalPoints,
            },
            'total_points': totalPoints,
          });
        }

        const examSaved = true;
        const wrongSaved = true;
        const pointsSaved = true;

        // 即使本次 0 分，也要保证总积分缓存已初始化，避免返回 0 覆盖学生端积分
        if (points > 0 || !_hasCachedPoints(resolvedClassId, studentId)) {
          await _syncStudentTotalPoints(resolvedClassId, studentId);
        }

        // 返回教师端权威积分值，供学生端同步
        final totalPoints = _storedStudentPoints(resolvedClassId, studentId);

        AppLogger.log('答卷已保存: $studentName - $bankName - 得分$score');
        return jsonResponse({
          'success': true,
          'message': '提交成功',
          'saved': true,
          'verified': true,
          'duplicate': false,
          'submission_id': submissionId,
          'record_id': submissionId,
          'persisted_at': persistedAt,
          'files': {
            '成绩': examSaved,
            '错题': wrongSaved,
            '积分': pointsSaved,
          },
          'data': {
            'score': score,
            'points': points,
            'total_points': totalPoints,
          },
          'total_points': totalPoints,
        });
      } catch (e) {
        return jsonResponse({'success': false, 'error': '提交答卷失败: $e'},
            status: 500);
      }
    });

    router.post('/api/score/exam', (Request request) async {
      try {
        final body = await request.readAsString();
        final data = json.decode(body) as Map<String, dynamic>;
        final studentId = data['student_id'] as String? ?? '';
        final studentName = data['student_name'] as String? ?? '';
        final examName = data['exam_name'] as String? ?? '';
        final score = data['score'] as int? ?? 0;
        final points = data['points'] as int? ?? 0;
        final classId = data['class_id'] as String? ?? '';

        if (studentId.isEmpty) {
          return jsonResponse({'success': false, 'error': '缺少student_id'},
              status: 400);
        }

        if (_examEntryDisabled) {
          return jsonResponse({
            'success': false,
            'error': '教师已设置此时无法进入课堂小测，暂不能交卷'
          }, status: 403);
        }

        final resolvedClassId =
            classId.isNotEmpty ? classId : _findClassByStudentId(studentId);
        if (resolvedClassId == null) {
          return jsonResponse({'success': false, 'error': '找不到学生班级'},
              status: 404);
        }

        final examSaved =
            await _withScoreFileLock(resolvedClassId, '小测成绩表.json', (examData) {
          final records = (examData['records'] as List<dynamic>?) ?? [];
          records.add({
            'student_id': studentId,
            'student_name': studentName,
            'exam_name': examName,
            'score': score,
            'points': points,
            'submit_time': DateTime.now().toIso8601String(),
          });
        });

        if (!examSaved) {
          return jsonResponse({'success': false, 'error': '成绩写入失败，请稍后重试'},
              status: 503);
        }

        if (points > 0) {
          // 记录积分变动明细（v050：直接追加账本一行，不再整班重写旧 JSON）
          await _scoreRepo.insertLedgerRow(
            resolvedClassId,
            studentId: studentId,
            studentName: studentName,
            points: points,
            source: 'exam',
            score: score.toDouble(),
            examName: examName,
            date: DateTime.now(),
          );
          await _syncStudentTotalPoints(resolvedClassId, studentId);
        }

        AppLogger.log('小测成绩已保存: $studentName - $examName - 得分$score');
        return jsonResponse({'success': true});
      } catch (e) {
        return jsonResponse({'success': false, 'error': '保存小测成绩失败: $e'},
            status: 500);
      }
    });

    router.post('/api/score/typing', (Request request) async {
      try {
        final body = await request.readAsString();
        final data = json.decode(body) as Map<String, dynamic>;
        final rawSubmissionId = data['submission_id']?.toString().trim() ?? '';
        final studentId = data['student_id'] as String? ?? '';
        final studentName = data['student_name'] as String? ?? '';
        final type = data['type'] as String? ?? '';
        final score = data['score'] as int? ?? 0;
        final points = data['points'] as int? ?? 0;
        final classId = data['class_id'] as String? ?? '';
        final speed = data['speed'] as int? ?? 0;
        final accuracy = data['accuracy'] as int? ?? 0;
        final elapsedSeconds = data['elapsed_seconds'] as int? ?? 0;
        final correctChars = data['correct_chars'] as int? ?? 0;
        final totalChars = data['total_chars'] as int? ?? 0;
        final errorCount = data['error_count'] as int? ?? 0;

        if (studentId.isEmpty) {
          return jsonResponse({'success': false, 'error': '缺少student_id'},
              status: 400);
        }

        final resolvedClassId =
            classId.isNotEmpty ? classId : _findClassByStudentId(studentId);
        if (resolvedClassId == null) {
          return jsonResponse({'success': false, 'error': '找不到学生班级'},
              status: 404);
        }

        // 幂等键：旧版客户端未携带时按学生+时间生成，保证记录可被核验
        final submissionId = rawSubmissionId.isNotEmpty
            ? rawSubmissionId
            : '${studentId}_typing_${DateTime.now().millisecondsSinceEpoch}';
        final persistedAt = DateTime.now().toIso8601String();

        // 单事务落盘：logs 幂等流水 + 打字成绩 + 积分明细（要么全成功，要么全回滚）
        bool isDuplicate = false;
        try {
          final inserted = await AppDatabase.instance.transaction<bool>((txn) async {
            final logId = await _logRepo.append(
              category: DbSchema.logCategorySubmission,
              message: '打字成绩提交',
              studentId: studentId,
              classId: resolvedClassId,
              submissionId: submissionId,
              detail: {
                'kind': 'typing',
                'type': type,
                'score': score,
                'points': points,
                'submit_time': persistedAt,
              },
              executor: txn,
            );
            if (logId == 0) return false;

            await txn.insert(
              DbSchema.typingRecordsTable,
              ScoreRepository.recordToRow(
                DbSchema.typingRecordsTable,
                resolvedClassId,
                {
                  'student_id': studentId,
                  'student_name': studentName,
                  'type': type,
                  'score': score,
                  'points': points,
                  'speed': speed,
                  'accuracy': accuracy,
                  'elapsed_seconds': elapsedSeconds,
                  'correct_chars': correctChars,
                  'total_chars': totalChars,
                  'error_count': errorCount,
                  'submit_time': persistedAt,
                },
              ),
            );

            if (points > 0) {
              await txn.insert(
                DbSchema.pointsLedgerTable,
                ScoreRepository.recordToRow(
                  DbSchema.pointsLedgerTable,
                  resolvedClassId,
                  {
                    'student_id': studentId,
                    'student_name': studentName,
                    'points': points,
                    'score': score,
                    'date': persistedAt,
                    'source': 'typing',
                    'type': type,
                  },
                ),
              );
            }
            return true;
          });
          isDuplicate = !inserted;
        } catch (e) {
          AppLogger.log('打字成绩事务写入失败: $e');
          return jsonResponse({
            'success': false,
            'saved': false,
            'verified': false,
            'submission_id': submissionId,
            'error': '打字成绩写入失败，请稍后重试'
          }, status: 503);
        }

        if (isDuplicate) {
          final totalPoints = _storedStudentPoints(resolvedClassId, studentId);
          AppLogger.log('打字成绩重复提交，已幂等忽略: $studentId');
          return jsonResponse({
            'success': true,
            'saved': true,
            'verified': true,
            'duplicate': true,
            'submission_id': submissionId,
            'record_id': submissionId,
            'persisted_at': persistedAt,
            'files': {'成绩': true, '积分': true},
            'total_points': totalPoints,
          });
        }

        // 0 分时同样要保证缓存已初始化，否则会返回 0 把学生端积分清空
        if (points > 0 || !_hasCachedPoints(resolvedClassId, studentId)) {
          await _syncStudentTotalPoints(resolvedClassId, studentId);
        }

        // 返回教师端权威积分值，供学生端同步
        final totalPoints = _storedStudentPoints(resolvedClassId, studentId);

        final typeName = type == 'chinese' ? '中文打字' : '英文打字';
        AppLogger.log('打字成绩已保存: $studentName - $typeName - 得分$score');
        return jsonResponse({
          'success': true,
          'saved': true,
          'verified': true,
          'duplicate': false,
          'submission_id': submissionId,
          'record_id': submissionId,
          'persisted_at': persistedAt,
          'files': {'成绩': true, '积分': true},
          'total_points': totalPoints,
        });
      } catch (e) {
        return jsonResponse({'success': false, 'error': '保存打字成绩失败: $e'},
            status: 500);
      }
    });

    // 网页任务成绩回传：任务网页用 fetch/XHR 把成绩 POST 回来。
    // 与打字成绩不同，这里的调用方是浏览器里的网页脚本（跨域），
    // 所以除 JSON 外同时支持表单编码，并统一走 _corsHeaders 放行预检。
    router.post('/api/score/web', (Request request) async {
      try {
        final data = await _readWebTaskScoreBody(request);
        final rawSubmissionId = data['submission_id']?.toString().trim() ?? '';
        final studentId = data['student_id']?.toString().trim() ?? '';
        final studentName = data['student_name']?.toString() ?? '';
        final classId = data['class_id']?.toString() ?? '';
        final taskName = data['task_name']?.toString().trim() ?? '';
        final score = _asDouble(data['score']);
        final maxScore = _asDouble(data['max_score']);
        final points = _asDouble(data['points']).toInt();
        final durationSeconds = _asDouble(data['duration_seconds']).toInt();

        if (studentId.isEmpty) {
          return jsonResponse({'success': false, 'error': '缺少student_id'},
              status: 400);
        }

        final resolvedClassId =
            classId.isNotEmpty ? classId : _findClassByStudentId(studentId);
        if (resolvedClassId == null) {
          return jsonResponse({'success': false, 'error': '找不到学生班级'},
              status: 404);
        }

        final submissionId = rawSubmissionId.isNotEmpty
            ? rawSubmissionId
            : '${studentId}_web_${DateTime.now().millisecondsSinceEpoch}';
        final persistedAt = DateTime.now().toIso8601String();

        bool isDuplicate = false;
        try {
          final inserted =
              await AppDatabase.instance.transaction<bool>((txn) async {
            final logId = await _logRepo.append(
              category: DbSchema.logCategorySubmission,
              message: '网页任务成绩提交',
              studentId: studentId,
              classId: resolvedClassId,
              submissionId: submissionId,
              detail: {
                'kind': 'web',
                'task_name': taskName,
                'score': score,
                'max_score': maxScore,
                'points': points,
                'submit_time': persistedAt,
              },
              executor: txn,
            );
            if (logId == 0) return false;

            await txn.insert(
              DbSchema.webTaskRecordsTable,
              ScoreRepository.recordToRow(
                DbSchema.webTaskRecordsTable,
                resolvedClassId,
                {
                  'student_id': studentId,
                  'student_name': studentName,
                  'task_name': taskName,
                  'score': score,
                  'max_score': maxScore,
                  'points': points,
                  'duration_seconds': durationSeconds,
                  'submit_time': persistedAt,
                },
              ),
            );

            if (points > 0) {
              await txn.insert(
                DbSchema.pointsLedgerTable,
                ScoreRepository.recordToRow(
                  DbSchema.pointsLedgerTable,
                  resolvedClassId,
                  {
                    'student_id': studentId,
                    'student_name': studentName,
                    'points': points,
                    'score': score,
                    'date': persistedAt,
                    'source': 'web_task',
                    'type': 'web',
                    'exam_name': taskName,
                  },
                ),
              );
            }
            return true;
          });
          isDuplicate = !inserted;
        } catch (e) {
          AppLogger.log('网页任务成绩事务写入失败: $e');
          return jsonResponse({
            'success': false,
            'saved': false,
            'verified': false,
            'submission_id': submissionId,
            'error': '网页成绩写入失败，请稍后重试'
          }, status: 503);
        }

        if (isDuplicate) {
          final totalPoints = _storedStudentPoints(resolvedClassId, studentId);
          AppLogger.log('网页任务成绩重复提交，已幂等忽略: $studentId');
          return jsonResponse({
            'success': true,
            'saved': true,
            'verified': true,
            'duplicate': true,
            'submission_id': submissionId,
            'record_id': submissionId,
            'persisted_at': persistedAt,
            'total_points': totalPoints,
          });
        }

        if (points > 0 || !_hasCachedPoints(resolvedClassId, studentId)) {
          await _syncStudentTotalPoints(resolvedClassId, studentId);
        }

        final totalPoints = _storedStudentPoints(resolvedClassId, studentId);

        AppLogger.log(
            '网页任务成绩已保存: $studentName - $taskName - 得分$score/$maxScore');
        return jsonResponse({
          'success': true,
          'saved': true,
          'verified': true,
          'duplicate': false,
          'submission_id': submissionId,
          'record_id': submissionId,
          'persisted_at': persistedAt,
          'total_points': totalPoints,
        });
      } catch (e) {
        return jsonResponse({'success': false, 'error': '保存网页成绩失败: $e'},
            status: 500);
      }
    });

    // 提交状态核验：客户端超时/断网后查询记录是否已落盘，
    // 命中即视为提交成功，避免"已落盘却重放"造成重复计分。
    router.post('/api/submission/verify', (Request request) async {
      try {
        final body = await request.readAsString();
        final data = json.decode(body) as Map<String, dynamic>;
        final submissionId = data['submission_id']?.toString().trim() ?? '';
        final studentId = data['student_id']?.toString() ?? '';
        final classId = data['class_id']?.toString() ?? '';

        if (submissionId.isEmpty) {
          return jsonResponse({'success': false, 'error': '缺少submission_id'},
              status: 400);
        }

        final resolvedClassId =
            classId.isNotEmpty ? classId : _findClassByStudentId(studentId);
        if (resolvedClassId == null) {
          return jsonResponse({
            'success': true,
            'found': false,
            'submission_id': submissionId,
          });
        }

        // 提交幂等键统一登记在 logs 表（成绩表已不保存 submission_id）
        final entry = await _logRepo.findSubmission(resolvedClassId, submissionId);
        if (entry == null) {
          return jsonResponse({
            'success': true,
            'found': false,
            'submission_id': submissionId,
          });
        }

        final detail = entry['detail'];
        int asInt(Object? value) {
          if (value is num) return value.toInt();
          return int.tryParse(value?.toString() ?? '') ?? 0;
        }

        return jsonResponse({
          'success': true,
          'found': true,
          'submission_id': submissionId,
          'record_id': submissionId,
          'persisted_at': entry['created_at']?.toString() ?? '',
          'score': detail is Map ? asInt(detail['score']) : 0,
          'points': detail is Map ? asInt(detail['points']) : 0,
          'total_points': studentId.isEmpty
              ? 0
              : _storedStudentPoints(resolvedClassId, studentId),
        });
      } catch (e) {
        return jsonResponse({'success': false, 'error': '核验提交状态失败: $e'},
            status: 500);
      }
    });

    router.post('/api/score/points', (Request request) async {
      try {
        final body = await request.readAsString();
        final data = json.decode(body) as Map<String, dynamic>;
        final studentId = data['student_id'] as String? ?? '';
        final studentName = data['student_name'] as String? ?? '';
        final points = data['points'] as int? ?? 0;
        final classId = data['class_id'] as String? ?? '';

        if (studentId.isEmpty) {
          return jsonResponse({'success': false, 'error': '缺少student_id'},
              status: 400);
        }

        final resolvedClassId =
            classId.isNotEmpty ? classId : _findClassByStudentId(studentId);
        if (resolvedClassId == null) {
          return jsonResponse({'success': false, 'error': '找不到学生班级'},
              status: 404);
        }

        // v050：直接追加账本一行（source='legacy'，每行独立累加），
        // 不再整班重写「积分增加详细表」——那条路径会按内存快照重插整张表。
        final pointsSaved = await _scoreRepo.insertLedgerRow(
              resolvedClassId,
              studentId: studentId,
              studentName: studentName,
              points: points,
              source: 'legacy',
              date: DateTime.now(),
            ) >
            0;

        if (!pointsSaved) {
          return jsonResponse({'success': false, 'error': '积分记录写入失败，请稍后重试'},
              status: 503);
        }

        await _syncStudentTotalPoints(resolvedClassId, studentId);
        AppLogger.log('积分变动已保存: $studentName +$points');
        return jsonResponse({'success': true});
      } catch (e) {
        return jsonResponse({'success': false, 'error': '保存积分变动失败: $e'},
            status: 500);
      }
    });

    // 获取班级成绩汇总
    router.get('/api/score/summary/<class_id>',
        (Request request, String classId) async {
      try {
        final decodedClassId = Uri.decodeComponent(classId);
        AppLogger.log('获取成绩汇总: $classId -> $decodedClassId');
        final examData =
            await _readScoreFileAsync(decodedClassId, '小测成绩表.json');
        final typingData =
            await _readScoreFileAsync(decodedClassId, '中英文打字成绩表.json');
        final pointsData =
            await _readScoreFileAsync(decodedClassId, '积分增加详细表.json');
        final detailData =
            await _readScoreFileAsync(decodedClassId, '学生成绩详细情况表.json');
        final wrongData =
            await _readScoreFileAsync(decodedClassId, '错题记录.json');
        final adjustData =
            await _readScoreFileAsync(decodedClassId, '积分调整表.json');
        // 网页任务成绩（v3 新增表，没有对应的旧 JSON 文件，直接查表）
        final webTaskRecords =
            await _scoreRepo.recordsOf(decodedClassId, DbSchema.webTaskRecordsTable);

        // 仅返回本班学生的兑换记录，供学生端积分图表扣除消耗
        final classStudentIds = loadClassStudents(decodedClassId)
            .map((s) => s['id']?.toString() ?? '')
            .where((id) => id.isNotEmpty)
            .toSet();
        final exchangeRecords =
            (pointsExchangeConfig['exchange_records'] as List<dynamic>? ?? [])
                .whereType<Map>()
                .where((r) =>
                    classStudentIds.contains(r['student_id']?.toString() ?? ''))
                .map((r) => Map<String, dynamic>.from(r))
                .toList();

        return jsonResponse({
          'success': true,
          'exam_records': examData['records'] ?? [],
          'typing_records': typingData['records'] ?? [],
          'points_records': pointsData['records'] ?? [],
          'points_adjust_records': adjustData['records'] ?? [],
          'exchange_records': exchangeRecords,
          'detail_records': detailData['records'] ?? [],
          'wrong_questions': wrongData['records'] ?? [],
          'web_task_records': webTaskRecords,
        });
      } catch (e) {
        return jsonResponse({'success': false, 'error': '获取成绩汇总失败: $e'},
            status: 500);
      }
    });

    // 获取班级学生名单（仅返回 id 和姓名，供统计页在成绩表格中补全未参加的学生）
    router.get('/api/class-students/<class_id>',
        (Request request, String classId) async {
      try {
        final decodedClassId = Uri.decodeComponent(classId);
        // 先尝试从磁盘刷新名单；存在待落盘的脏数据时会自动跳过，不会丢新学生
        await refreshClassFromDisk(decodedClassId);
        final students = loadClassStudents(decodedClassId);
        return jsonResponse({
          'success': true,
          'students': students
              .map((s) => {
                    'id': s['id']?.toString() ?? '',
                    'name': s['name']?.toString() ?? '',
                  })
              .where((s) => s['id']!.isNotEmpty)
              .toList(),
        });
      } catch (e) {
        return jsonResponse({'success': false, 'error': '获取学生名单失败: $e'},
            status: 500);
      }
    });

    // 获取课表（SQLite config_kv）
    router.get('/api/schedule', (Request request) async {
      try {
        final content = await _configRepo.read(DbSchema.configSchedule);
        return jsonResponse({'success': true, 'data': content});
      } catch (e) {
        return jsonResponse({'success': false, 'error': '获取课表失败: $e'},
            status: 500);
      }
    });

    // 保存课表
    router.post('/api/schedule', (Request request) async {
      try {
        final body = await request.readAsString();
        final data = json.decode(body) as Map<String, dynamic>;
        final ok = await _configRepo.write(DbSchema.configSchedule, data);
        if (ok) return jsonResponse({'success': true});
        return jsonResponse({'success': false, 'error': '保存课表失败'},
            status: 503);
      } catch (e) {
        return jsonResponse({'success': false, 'error': '保存课表失败: $e'},
            status: 500);
      }
    });

    // ============ 积分兑换 API ============

    // 获取积分兑换商品列表
    router.get('/api/points-exchange', (Request request) {
      return jsonResponse({
        'success': true,
        'data': pointsExchangeConfig,
      });
    });

    // 更新积分兑换商品配置（教师端）
    router.post('/api/points-exchange', (Request request) async {
      return _withPointsExchangeLock(() async {
        try {
          final body = await request.readAsString();
          final data = json.decode(body) as Map<String, dynamic>;
          final previousConfig = pointsExchangeConfig;
          pointsExchangeConfig = data;
          if (!await _savePointsExchangeConfig()) {
            pointsExchangeConfig = previousConfig;
            return jsonResponse({'success': false, 'error': '保存积分兑换配置失败'},
                status: 500);
          }
          AppLogger.log('积分兑换配置已更新');
          return jsonResponse({'success': true, 'data': pointsExchangeConfig});
        } catch (e) {
          return jsonResponse({'success': false, 'error': '更新积分兑换配置失败: $e'},
              status: 500);
        }
      });
    });

    // 学生兑换商品
    router.post('/api/points-exchange/redeem', (Request request) async {
      try {
        final body = await request.readAsString();
        final data = json.decode(body) as Map<String, dynamic>;
        final studentId = data['student_id']?.toString() ?? '';
        final studentName = data['student_name']?.toString() ?? '';
        final rawItemId = data['item_id'];
        final itemId = rawItemId is num
            ? rawItemId.toInt()
            : int.tryParse(rawItemId?.toString() ?? '') ?? 0;

        if (studentId.isEmpty) {
          return jsonResponse({'success': false, 'error': '缺少student_id'},
              status: 400);
        }
        if (itemId == 0) {
          return jsonResponse({'success': false, 'error': '缺少item_id'},
              status: 400);
        }

        // 商品信息（用于日志与响应）
        final items = await _exchangeRepo.items();
        Map<String, dynamic>? item;
        for (final i in items) {
          if (i['id'] == itemId) {
            item = i;
            break;
          }
        }
        if (item == null) {
          return jsonResponse({'success': false, 'error': '商品不存在'},
              status: 404);
        }

        // 查找学生所在班级
        String? studentClassId;
        Map<String, dynamic>? studentData;
        for (final classId in getAllClassIds()) {
          final students = await loadClassStudentsAsync(classId);
          for (final s in students) {
            if (s['id']?.toString() == studentId) {
              studentClassId = classId;
              studentData = s;
              break;
            }
          }
          if (studentData != null) break;
        }
        if (studentData == null || studentClassId == null) {
          return jsonResponse({'success': false, 'error': '学生不存在'},
              status: 404);
        }

        // 权威积分：只读 points_ledger 一张账本（兑换消耗本身也是账本里的负数行，
        // 所以不能再额外减一次 exchangeCost）。
        final currentPoints =
            await _scoreRepo.studentTotalPoints(studentClassId, studentId);
        final pointsCost = (item['points_cost'] as num?)?.toInt() ?? 0;
        if (currentPoints < pointsCost) {
          return jsonResponse({
            'success': false,
            'error': '积分不足，需要 $pointsCost 积分，当前 $currentPoints 积分'
          });
        }

        // 单事务兑换：校验 → 扣库存 → 写记录 → 回写学生积分
        final error = await _exchangeRepo.redeem(
          classId: studentClassId,
          studentId: studentId,
          studentName: studentName.isNotEmpty
              ? studentName
              : (studentData['name']?.toString() ?? ''),
          itemId: itemId,
          remainingPoints: currentPoints,
          exchangeTime: DateTime.now(),
        );
        if (error != null) {
          return jsonResponse({'success': false, 'error': error});
        }

        // 同步内存缓存与兑换配置快照
        final newPoints = currentPoints - pointsCost;
        _setCachedPoints(studentClassId, studentId, newPoints);
        studentData['points'] = newPoints;
        _studentCache[studentClassId] = await loadClassStudentsAsync(studentClassId);
        await _loadPointsExchangeConfig();

        AppLogger.log(
            '学生 $studentName 兑换商品 ${item['name']}，消耗 $pointsCost 积分');
        return jsonResponse({
          'success': true,
          'message': '兑换成功',
          'points': newPoints,
          'item_name': item['name'] ?? '',
          'points_cost': pointsCost,
        });
      } catch (e) {
        return jsonResponse({'success': false, 'error': '兑换失败: $e'},
            status: 500);
      }
    });

    // 获取兑换记录
    router.get('/api/points-exchange/records', (Request request) {
      final records = pointsExchangeConfig['exchange_records'] ?? [];
      return jsonResponse({
        'success': true,
        'records': records,
      });
    });

    // ============ AI 助手 API ============

    /// 学生端读取 AI 助手配置（**不返回 API Key**）
    router.get('/api/ai/config', (Request request) {
      final ai = AiAssistantService.instance;
      return jsonResponse({
        'success': true,
        ...ai.publicConfig,
      });
    });

    /// 学生端提问：教师端代理调用上游大模型，Key 只留在教师端
    router.post('/api/ai/chat', (Request request) async {
      try {
        final body = await request.readAsString();
        final data = json.decode(body) as Map<String, dynamic>;
        final studentId = data['student_id']?.toString() ?? '';
        final studentName = data['student_name']?.toString() ?? '';
        final classId = data['class_id']?.toString() ?? '';
        final message = data['message']?.toString() ?? '';
        final sessionId = data['session_id']?.toString() ?? '';

        final result = await AiAssistantService.instance.chat(
          studentId: studentId,
          studentName: studentName,
          classId: classId,
          message: message,
          sessionId: sessionId,
        );

        if (!result.success) {
          return jsonResponse({
            'success': false,
            'error': result.error,
          }, status: result.statusCode);
        }

        return jsonResponse({
          'success': true,
          'reply': result.reply,
          'model': result.model,
          'created_at': result.createdAt,
          'session_id': result.sessionId,
          'remaining_quota': result.remainingQuota,
        });
      } catch (e) {
        AppLogger.log('AI 提问接口异常: $e');
        return jsonResponse({'success': false, 'error': 'AI 提问失败: $e'},
            status: 500);
      }
    });

    /// 学生端流式提问：教师端透传上游 SSE
    ///
    /// 前置校验失败（未开启/无 Key/配额用尽/超长）直接返回 JSON + 状态码；
    /// 校验通过则返回 `text/event-stream`，事件格式见 [AiStreamChunk.toJson]。
    router.post('/api/ai/chat/stream', (Request request) async {
      Map<String, dynamic> data;
      try {
        final body = await request.readAsString();
        data = json.decode(body) as Map<String, dynamic>;
      } catch (e) {
        return jsonResponse({'success': false, 'error': '请求体解析失败'},
            status: 400);
      }

      final studentId = data['student_id']?.toString() ?? '';
      final studentName = data['student_name']?.toString() ?? '';
      final classId = data['class_id']?.toString() ?? '';
      final message = data['message']?.toString() ?? '';
      final sessionId = data['session_id']?.toString() ?? '';

      final ai = AiAssistantService.instance;

      // 前置校验：失败时不走 SSE，直接返回 JSON（学生端按状态码处理）
      final trimmed = message.trim();
      if (trimmed.isEmpty) {
        return jsonResponse({'success': false, 'error': '提问内容不能为空'},
            status: 400);
      }
      if (trimmed.length > AiAssistantService.maxMessageLength) {
        return jsonResponse({
          'success': false,
          'error': '提问内容过长（最多 ${AiAssistantService.maxMessageLength} 字）'
        }, status: 400);
      }
      if (!ai.enabled) {
        return jsonResponse({'success': false, 'error': '教师尚未开启 AI 助手'},
            status: 403);
      }
      if (!ai.hasApiKey) {
        return jsonResponse(
            {'success': false, 'error': '教师尚未配置 AI 的 API Key'},
            status: 503);
      }
      if (studentId.trim().isEmpty) {
        return jsonResponse({'success': false, 'error': '缺少学生身份信息'},
            status: 400);
      }
      if (ai.todayRemainingCount(studentId) <= 0) {
        final used = ai.todayUsedCount(studentId);
        return jsonResponse({
          'success': false,
          'error': '今日 AI 提问次数已用完（$used/${ai.maxRequestsPerDay}），明天再来吧'
        }, status: 429);
      }

      // 转换为 SSE 字节流
      Stream<List<int>> sseBody() async* {
        await for (final chunk in ai.chatStream(
          studentId: studentId,
          studentName: studentName,
          classId: classId,
          message: message,
          sessionId: sessionId,
        )) {
          yield utf8.encode('data: ${json.encode(chunk.toJson())}\n\n');
        }
        yield utf8.encode('data: [DONE]\n\n');
      }

      return Response.ok(sseBody(), headers: {
        'Content-Type': 'text/event-stream; charset=utf-8',
        'Cache-Control': 'no-cache',
        'Connection': 'keep-alive',
        // 防止反向代理缓冲，保证逐块下发
        'X-Accel-Buffering': 'no',
      });
    });

    /// 教师端 AI 使用统计（「统计 → AI 助手」Tab）
    ///
    /// 参数：`class_id`（可选，空表示全部班级）、`days`（7 / 30 / 90，0 表示全部）
    router.get('/api/ai/stats', (Request request) async {
      try {
        final classId = request.url.queryParameters['class_id'] ?? '';
        final daysStr = request.url.queryParameters['days'] ?? '7';
        final parsedDays = int.tryParse(daysStr) ?? 7;
        final days = parsedDays < 0 ? 0 : parsedDays;
        final start = request.url.queryParameters['start'] ?? '';
        final end = request.url.queryParameters['end'] ?? '';

        final stats = await AiAssistantService.instance.loadStatistics(
          classId: classId,
          days: days,
          start: start,
          end: end,
        );
        return jsonResponse({
          'success': true,
          ...stats,
        });
      } catch (e) {
        AppLogger.log('AI 统计接口异常: $e');
        return jsonResponse({'success': false, 'error': '读取 AI 统计失败: $e'},
            status: 500);
      }
    });

    /// 学生端读取自己的历史对话（可按 session_id 过滤）
    router.get('/api/ai/history', (Request request) async {
      try {
        final studentId = request.url.queryParameters['student_id'] ?? '';
        final sessionId = request.url.queryParameters['session_id'] ?? '';
        final limitStr = request.url.queryParameters['limit'] ?? '';
        final limit = int.tryParse(limitStr) ?? 200;
        final records = await AiAssistantService.instance.loadHistory(
          studentId: studentId.isEmpty ? null : studentId,
          sessionId: sessionId.isEmpty ? null : sessionId,
          limit: limit.clamp(1, 500),
        );
        return jsonResponse({
          'success': true,
          'records': records,
        });
      } catch (e) {
        AppLogger.log('读取 AI 历史接口异常: $e');
        return jsonResponse({'success': false, 'error': '读取历史失败: $e'},
            status: 500);
      }
    });

    /// 学生端读取自己的会话列表（右侧历史栏）
    router.get('/api/ai/sessions', (Request request) async {
      try {
        final studentId = request.url.queryParameters['student_id'] ?? '';
        if (studentId.isEmpty) {
          return jsonResponse({'success': false, 'error': '缺少student_id'},
              status: 400);
        }
        final sessions =
            await AiAssistantService.instance.loadSessions(studentId);
        return jsonResponse({
          'success': true,
          'sessions': sessions,
        });
      } catch (e) {
        AppLogger.log('读取 AI 会话列表接口异常: $e');
        return jsonResponse({'success': false, 'error': '读取会话列表失败: $e'},
            status: 500);
      }
    });

    /// 学生端查询自己今日剩余提问次数
    router.get('/api/ai/quota', (Request request) {
      final studentId = request.url.queryParameters['student_id'] ?? '';
      if (studentId.isEmpty) {
        return jsonResponse({'success': false, 'error': '缺少student_id'},
            status: 400);
      }
      final ai = AiAssistantService.instance;
      return jsonResponse({
        'success': true,
        'limit': ai.maxRequestsPerDay,
        'used': ai.todayUsedCount(studentId),
        'remaining': ai.todayRemainingCount(studentId),
      });
    });

    /// 学生端清空自己的历史对话
    router.delete('/api/ai/history', (Request request) async {
      try {
        final studentId = request.url.queryParameters['student_id'] ?? '';
        if (studentId.isEmpty) {
          return jsonResponse({'success': false, 'error': '缺少student_id'},
              status: 400);
        }
        final cleared = await AiAssistantService.instance
            .clearHistory(studentId: studentId);
        if (!cleared) {
          return jsonResponse({'success': false, 'error': '清空历史失败'},
              status: 500);
        }
        return jsonResponse({'success': true});
      } catch (e) {
        AppLogger.log('清空 AI 历史接口异常: $e');
        return jsonResponse({'success': false, 'error': '清空历史失败: $e'},
            status: 500);
      }
    });

    // ============ 在线升级 API ============

    /// 检查学生端是否有更新可用
    /// 参数: student_id, current_version
    ///
    /// 所有信息来自 information/manage/online_update_config.json + 升级目录扫描：
    ///   enabled        —— 是否进行升级（总开关）
    ///   force_update   —— 是否强制升级
    ///   target_version —— 教师端输入的目标版本（与学生实际上报版本比对，不一致即更新，含降级）
    ///   file_name      —— 升级整包（目录扫描自动选择，不核对包版本号）
    router.get('/api/student-update/check', (Request request) async {
      final studentId = request.url.queryParameters['student_id'] ?? '';
      final currentVersion =
          request.url.queryParameters['current_version'] ?? '';

      if (currentVersion.isEmpty) {
        return jsonResponse({'success': false, 'error': '缺少current_version'},
            status: 400);
      }

      // 1. 记录学生端当前版本（教师端"学生端当前版本信息"数据源）
      await recordStudentVersion(studentId, currentVersion);

      // 2. 总开关关闭 → 不升级
      if (!_onlineUpdateEnabled) {
        return jsonResponse({
          'success': true,
          'update_available': false,
          'online_update_enabled': false,
          'target_version': targetVersion,
          'version': null,
        });
      }

      // 3. 目标版本未配置（教师端未下发）→ 学生端不升级
      final targetVersionStr = targetVersion;
      if (targetVersionStr.isEmpty) {
        return jsonResponse({
          'success': true,
          'update_available': false,
          'online_update_enabled': true,
          'target_version': '',
          'version': null,
        });
      }

      // 4. 选中升级包（目录扫描自动选择，目录只允许 zip）
      final packageInfo = onlinePackageInfo;
      final fileNameTrimmed = packageInfo?.fileName ?? '';

      // 5. 包信息（学生端用于下载完整性校验）
      var fileSize = packageInfo?.size ?? 0;
      var md5Hex = '';
      if (fileNameTrimmed.isNotEmpty) {
        final pkgPath =
            path.join(AppPath.studentOnlineUpdateDir, fileNameTrimmed);
        if (fileSize <= 0) {
          try {
            final pkgFile = File(pkgPath);
            if (await pkgFile.exists()) fileSize = await pkgFile.length();
          } catch (_) {}
        }
        md5Hex = await _getPackageMd5(pkgPath);
      }

      // 6. 比较版本：目标版本与学生实际版本不一致即更新（含降级）；完全一致才跳过
      final forceUpdate = _onlineForceUpdate;
      final updateAvailable = fileNameTrimmed.isNotEmpty &&
          targetVersionStr != currentVersion;

      return jsonResponse({
        'success': true,
        'update_available': updateAvailable,
        'online_update_enabled': _onlineUpdateEnabled,
        'force_update': forceUpdate,
        'target_version': targetVersionStr,
        'version': {
          'version': targetVersionStr,
          'file_name': fileNameTrimmed,
          'file_size': fileSize,
          'md5': md5Hex,
          'force_update': forceUpdate,
        },
      });
    });

    /// 下载更新文件（支持断点续传，只允许压缩包）
    router.get('/api/student-update/download/<filename>',
        (Request request, String filename) async {
      final decodedFilename = Uri.decodeComponent(filename);
      // 路径穿越保护
      if (decodedFilename.contains('..')) {
        return Response.forbidden('访问被拒绝');
      }
      // 目录内只允许升级压缩包
      if (path.extension(decodedFilename).toLowerCase() != '.zip') {
        return Response.forbidden('访问被拒绝');
      }
      final baseDir = path.normalize(AppPath.studentOnlineUpdateDir);
      final absolutePath = path.normalize(path.join(baseDir, decodedFilename));
      if (!absolutePath.startsWith(baseDir)) {
        return Response.forbidden('访问被拒绝');
      }
      final file = File(absolutePath);
      if (!await file.exists()) {
        return jsonResponse({'success': false, 'error': '文件不存在'}, status: 404);
      }

      final fileLength = await file.length();
      String contentType = 'application/octet-stream';

      // 处理 Range 请求（断点续传）
      final rangeHeader = request.headers['range'];
      if (rangeHeader != null && rangeHeader.startsWith('bytes=')) {
        final range = rangeHeader.substring(6).trim();
        final rangeParts = range.split('-');
        if (rangeParts.length == 2) {
          final start = int.tryParse(rangeParts[0]) ?? 0;
          final end = rangeParts[1].isNotEmpty
              ? (int.tryParse(rangeParts[1]) ?? fileLength - 1)
              : fileLength - 1;

          if (start >= 0 &&
              start < fileLength &&
              end >= start &&
              end < fileLength) {
            final chunkLength = end - start + 1;
            final randomAccessFile = await file.open(mode: FileMode.read);
            try {
              await randomAccessFile.setPosition(start);
              final chunk = await randomAccessFile.read(chunkLength);
              return Response(206, body: chunk, headers: {
                'Content-Type': contentType,
                'Content-Length': chunkLength.toString(),
                'Content-Range': 'bytes $start-$end/$fileLength',
                'Accept-Ranges': 'bytes',
                'Content-Disposition':
                    'attachment; filename="$decodedFilename"',
                ..._corsHeaders,
              });
            } finally {
              await randomAccessFile.close();
            }
          }
        }
      }

      // 完整文件下载
      final bytes = await file.readAsBytes();
      return Response.ok(bytes, headers: {
        'Content-Type': contentType,
        'Content-Length': fileLength.toString(),
        'Accept-Ranges': 'bytes',
        'Content-Disposition': 'attachment; filename="$decodedFilename"',
        ..._corsHeaders,
      });
    });

    // 静态文件服务
    final filesMiddleware = createMiddleware(
      requestHandler: (Request request) async {
        final reqPath = request.url.path;
        if (reqPath.startsWith('files/')) {
          String relativePath = reqPath.substring(6);
          final decodedPath = Uri.decodeComponent(relativePath);
          // 安全检查：拒绝包含路径遍历的请求
          // 不能仅用 replaceAll('..', '')，因为 "....//" 替换后变成 "../"
          if (decodedPath.contains('..')) {
            AppLogger.log('警告: 静态文件路径包含遍历字符，已拒绝: $decodedPath');
            return Response.forbidden('访问被拒绝');
          }
          final absolutePath =
              path.normalize(path.join(questionBankDir, decodedPath));
          if (!absolutePath.startsWith(path.normalize(questionBankDir))) {
            AppLogger.log('警告: 静态文件路径越界，已拒绝: $decodedPath');
            return Response.forbidden('访问被拒绝');
          }
          final file = File(absolutePath);
          AppLogger.log(
              '静态文件请求: $decodedPath -> $absolutePath, 存在: ${file.existsSync()}');
          if (file.existsSync()) {
            final contentType = _getContentType(decodedPath);
            final bytes = await file.readAsBytes();
            return Response.ok(bytes, headers: {'Content-Type': contentType});
          }
          return Response.notFound('文件不存在: $absolutePath');
        }
        return null;
      },
    );

    final handler = const Pipeline()
        .addMiddleware(addCorsHeaders())
        .addMiddleware(limitBodySize())
        .addMiddleware(logRequests())
        .addMiddleware(filesMiddleware)
        .addHandler(router.call);

    _server = await shelf_io.serve(handler, '0.0.0.0', port);
    AppLogger.log('HTTP API 服务器已启动: http://localhost:${_server!.port}');
    AppLogger.log('静态文件: http://localhost:${_server!.port}/files/');
  }

  String _getContentType(String filePath) {
    final ext = path.extension(filePath).toLowerCase();
    switch (ext) {
      case '.jpg':
      case '.jpeg':
        return 'image/jpeg';
      case '.png':
        return 'image/png';
      case '.gif':
        return 'image/gif';
      case '.webp':
        return 'image/webp';
      case '.pdf':
        return 'application/pdf';
      case '.json':
        return 'application/json';
      default:
        return 'application/octet-stream';
    }
  }

  Future<void> stopServer() async {
    if (_server != null) {
      await _flushAllDirty();
      await _server!.close(force: true);
      _server = null;
      AppLogger.log('HTTP API 服务器已停止');
    }
  }

  Future<void> dispose() async {
    if (_server != null) {
      try {
        await _server!.close(force: true);
        _server = null;
        AppLogger.log('HttpServerService: HTTP 服务器已关闭');
      } catch (e) {
        AppLogger.log('HttpServerService: 关闭 HTTP 服务器失败: $e');
      }
    }
    await _flushAllDirty();
    _questionBankCache.clear();
    _questionBankLoading.clear();
    _studentCache.clear();
    _studentPointsCache.clear();
    _todayPointsCache.clear();
    AppLogger.log('HttpServerService 已释放');
  }

  /// 设置教师激活状态
  void setTeacherActive(bool active) {
    _isTeacherActive = active;
    AppLogger.log(active ? '教师端已激活' : '教师端已停用');
  }

  /// 设置活跃班级（内部方法，供 main.dart 直接调用，避免 HTTP 回环）
  void setActiveClass(String className) {
    _activeClass = className;
    AppLogger.log('活跃班级已设置: $className');
    // 【热更新】切换/同步活跃班级时，立即从磁盘载入最新名单（异步，不阻塞调用方）；
    // 随后按该班账本整体刷新一次积分，保证教师端显示的就是「当前班级」的积分。
    unawaited(refreshClassFromDisk(className)
        .then((_) => resyncClassPoints(className)));
  }

  /// 从题库文件读取考试时间限制
  Future<int> _loadExamTimeLimitFromBank(String bankName) async {
    try {
      final bankPath = path.join(questionBankDir, bankName, '题库.json');
      final file = File(bankPath);
      if (!await file.exists()) {
        return 30; // 默认30分钟
      }
      final content = await file.readAsString();
      final data = json.decode(content) as Map<String, dynamic>;
      return data['examTimeLimit'] as int? ?? 30;
    } catch (e) {
      AppLogger.log('读取题库考试时间限制失败: $e');
      return 30; // 默认30分钟
    }
  }

  /// 从题库文件读取提前交卷时间（考试开始多少分钟后可交卷）
  Future<int> _loadEarlySubmitMinutesFromBank(String bankName) async {
    try {
      final bankPath = path.join(questionBankDir, bankName, '题库.json');
      final file = File(bankPath);
      if (!await file.exists()) {
        return 25; // 默认25分钟
      }
      final content = await file.readAsString();
      final data = json.decode(content) as Map<String, dynamic>;
      return data['earlySubmitMinutes'] as int? ?? 25;
    } catch (e) {
      AppLogger.log('读取题库提前交卷时间失败: $e');
      return 25; // 默认25分钟
    }
  }

  /// 一次性重建积分账本（v050）。
  ///
  /// 背景：v050 之前「积分」有 4 份互不一致的实现（exam_records 按考试去重、
  /// typing_records 全累加、web_task_records 按任务去重、points_adjustments 累加、
  /// points_exchange_records 由调用方另外扣减），再加上学生端自己又算一遍，
  /// 同一名学生会出现多个不同数字。
  ///
  /// v050 起只认 points_ledger 一张账本，所以这里把历史成绩按新口径回填一次：
  ///   - 小测：每个 (班级, 学生, 考试) 只留最高分那一行；
  ///   - 打字：每个 (班级, 学生, type) 只留最高分那一行；
  ///   - 网页任务：每个 (班级, 学生, 任务名) 只留最高分那一行；
  ///   - 手动调整：逐行回填 `points = delta`；
  ///   - 兑换：逐行回填 `points = -points_cost`（兑换从此进账本，不再单独扣减）。
  ///
  /// 幂等：成功后写 [DbSchema.metaPointsLedgerRebuiltAt]，之后启动直接跳过。
  Future<void> _rebuildPointsLedgerOnce() async {
    try {
      final done = await AppDatabase.instance
          .readMeta(DbSchema.metaPointsLedgerRebuiltAt);
      if (done != null && done.isNotEmpty) return;

      final db = AppDatabase.instance.db;

      await db.transaction((txn) async {
        // 只清掉由成绩表派生出的来源；未知来源（旧 /api/score/points 写进来的
        // source='' 行）原样保留，避免抹掉无法复现的历史。
        await txn.delete(
          DbSchema.pointsLedgerTable,
          where: "source IN ('exam', 'typing', 'web_task', 'adjust', 'exchange')",
        );

        await txn.rawInsert('''
INSERT INTO ${DbSchema.pointsLedgerTable}
  (class_id, student_id, student_name, points, score, source, type, exam_name, date)
SELECT class_id, student_id, student_name, points, score, 'exam', NULL, exam_name, submit_time
FROM (
  SELECT *, ROW_NUMBER() OVER (
    PARTITION BY class_id, student_id, exam_name ORDER BY score DESC, id ASC
  ) AS rn
  FROM ${DbSchema.examRecordsTable}
  WHERE points > 0
) WHERE rn = 1
''');

        await txn.rawInsert('''
INSERT INTO ${DbSchema.pointsLedgerTable}
  (class_id, student_id, student_name, points, score, source, type, exam_name, date)
SELECT class_id, student_id, student_name, points, score, 'typing', type, NULL, submit_time
FROM (
  SELECT *, ROW_NUMBER() OVER (
    PARTITION BY class_id, student_id, type ORDER BY score DESC, id ASC
  ) AS rn
  FROM ${DbSchema.typingRecordsTable}
  WHERE points > 0
) WHERE rn = 1
''');

        await txn.rawInsert('''
INSERT INTO ${DbSchema.pointsLedgerTable}
  (class_id, student_id, student_name, points, score, source, type, exam_name, date)
SELECT class_id, student_id, student_name, points, score, 'web_task', 'web', task_name, submit_time
FROM (
  SELECT *, ROW_NUMBER() OVER (
    PARTITION BY class_id, student_id,
      CASE WHEN task_name IS NULL OR task_name = '' THEN '#row-' || id ELSE task_name END
    ORDER BY score DESC, id ASC
  ) AS rn
  FROM ${DbSchema.webTaskRecordsTable}
  WHERE points > 0
) WHERE rn = 1
''');

        await txn.rawInsert('''
INSERT INTO ${DbSchema.pointsLedgerTable}
  (class_id, student_id, student_name, points, score, source, type, exam_name, date)
SELECT class_id, student_id, student_name, delta, 0, 'adjust', 'adjust', NULL, date
FROM ${DbSchema.pointsAdjustmentsTable}
WHERE class_id <> ''
''');

        // 兑换记录历史上没有 class_id，先按学生回填，再据此记账本。
        await txn.rawInsert('''
UPDATE ${DbSchema.exchangeRecordsTable}
SET class_id = COALESCE((
  SELECT class_id FROM ${DbSchema.studentsTable}
  WHERE ${DbSchema.studentsTable}.id = ${DbSchema.exchangeRecordsTable}.student_id
  LIMIT 1
), '')
WHERE class_id = ''
''');

        await txn.rawInsert('''
INSERT INTO ${DbSchema.pointsLedgerTable}
  (class_id, student_id, student_name, points, score, source, type, exam_name, date)
SELECT class_id, student_id, student_name, -points_cost, 0, 'exchange', 'exchange',
       item_name, exchange_time
FROM ${DbSchema.exchangeRecordsTable}
WHERE class_id <> ''
''');
      });

      // 账本重建后 students.points 里的旧值全部作废，按班级整体重算一遍。
      final classIds = await _classRepo.allClassIds();
      for (final classId in classIds) {
        await resyncClassPoints(classId);
      }

      await AppDatabase.instance.writeMeta(DbSchema.metaPointsLedgerRebuiltAt,
          DateTime.now().toIso8601String());
      AppLogger.log('积分账本重建完成，共处理 ${classIds.length} 个班级');
    } catch (e) {
      AppLogger.log('积分账本重建失败（下次启动重试）: $e');
    }
  }

  /// 【性能优化】启动时预加载班级与学生缓存。
  ///
  /// SQLite 下一次查询即可取回全部班级名单，不再逐目录读 JSON；
  /// 学生 ID 自增计数器也由一条聚合查询得出。
  Future<void> _preloadStudentCache() async {
    try {
      await preloadAllClassCaches();
      if (_activeClass.isNotEmpty) {
        final students = await loadClassStudentsAsync(_activeClass);
        AppLogger.log('已预加载活跃班级 $_activeClass：${students.length} 名学生');
      }

      final maxId = await _classRepo.maxStudentId();
      _nextStudentId = maxId + 1;
      AppLogger.log('学生ID自增计数器已初始化: 起始值=$_nextStudentId (最大现有ID=$maxId)');
    } catch (e) {
      AppLogger.log('预加载学生缓存失败: $e');
    }
  }
}

/// 收集 MD5 分块计算结果（配合 md5.startChunkedConversion，避免整包读进内存）
class _Md5Sink implements Sink<Digest> {
  Digest? value;

  @override
  void add(Digest data) {
    value = data;
  }

  @override
  void close() {}
}

/// 学生端升级压缩包信息（来自升级目录扫描）
class UpdatePackageInfo {
  final String fileName;
  final int size;
  final DateTime modified;

  const UpdatePackageInfo({
    required this.fileName,
    required this.size,
    required this.modified,
  });

  /// 从文件名解析版本号：student_1.1.0.zip -> 1.1.0；解析不到返回空
  static String parseVersionFromFileName(String fileName) {
    final baseName = path.basenameWithoutExtension(fileName);
    final match = RegExp(r'\d+(?:\.\d+)+').firstMatch(baseName);
    return match?.group(0) ?? '';
  }

  String get version => parseVersionFromFileName(fileName);
}

