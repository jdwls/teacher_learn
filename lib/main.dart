import 'dart:async';import 'utils/app_logger.dart';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:window_manager/window_manager.dart';
import 'pages/dashboard_page.dart';
import 'pages/questions_page.dart';
import 'pages/statistics_page.dart';
import 'pages/tools_page.dart';
import 'pages/typing_control_page.dart';
import 'pages/student_management_page.dart';
import 'providers/auth_provider.dart';
import 'providers/user_provider.dart';
import 'providers/exam_provider.dart';
import 'providers/question_provider.dart';
import 'providers/statistics_provider.dart';
import 'providers/student_status_provider.dart';
import 'services/server_service.dart';
import 'services/http_server_service.dart';
import 'services/database/app_database.dart';
import 'services/database/information_backup.dart';
import 'services/database/schema.dart';
import 'services/database/schema_repair.dart';
import 'services/repositories/config_repository.dart';
import 'services/repositories/log_repository.dart';
import 'services/repositories/class_repository.dart';
import 'utils/class_naming.dart';
import 'services/database/legacy_json_importer.dart';
import 'theme/app_theme.dart';

void main() async {
  debugPaintSizeEnabled = false; // 禁用布局边界调试
  WidgetsFlutterBinding.ensureInitialized();

  // 初始化本地数据库（SQLite）并导入旧 JSON 数据
  // 必须在服务器启动前完成：HttpServerService / ServerService 都依赖数据库
  // 数据库不可用时仍要走完窗口初始化，否则 window_manager 下窗口不会显示。
  final databaseReady = await _initDatabase();
  if (!databaseReady) {
    AppLogger.log('数据库不可用，跳过服务器启动，进入错误提示页');
  }

  // 【性能优化】两个服务器并行启动（原来串行各等 10 秒，最坏白屏 20 秒）
  Future<bool> startHttp() async {
    try {
      await HttpServerService.instance
          .startServer(20020)
          .timeout(const Duration(seconds: 10));
      return true;
    } on TimeoutException {
      // 超时后服务器可能仍在后台完成绑定，使用实际运行状态确认。
      final ok = HttpServerService.instance.isRunning;
      AppLogger.log('警告: HTTP API 服务器启动超时（10秒）${ok ? '，但服务已绑定' : '，跳过'}');
      return ok;
    } catch (e) {
      AppLogger.log('HTTP API 服务器启动失败: $e');
      return false;
    }
  }

  Future<bool> startSocket() async {
    try {
      await ServerService.instance
          .startServer()
          .timeout(const Duration(seconds: 10));
      return true;
    } on TimeoutException {
      AppLogger.log('警告: Socket 服务器启动超时（10秒），跳过');
      return false;
    } catch (e) {
      AppLogger.log('Socket 服务器启动失败: $e');
      return false;
    }
  }

  if (databaseReady) {
    final started = await Future.wait<bool>([startHttp(), startSocket()]);
    final httpServerStarted = started[0];
    final socketServerStarted = started[1];

    // 如果服务器启动失败，显示警告（但不阻止应用运行）
    if (!httpServerStarted || !socketServerStarted) {
      AppLogger.log('警告: 部分服务器启动失败，部分功能可能不可用');
    }

    // 设置教师端激活标志
    try {
      HttpServerService.instance.setTeacherActive(true);
      ServerService.instance.setTeacherActive();
    } catch (e) {
      AppLogger.log('设置教师激活状态失败: $e');
    }
  }

  // 初始化窗口管理器
  try {
    await windowManager.ensureInitialized();

    const windowOptions = WindowOptions(
      size: Size(1280, 720),
      center: true,
      backgroundColor: Colors.transparent,
      skipTaskbar: false,
      titleBarStyle: TitleBarStyle.normal,
      minimumSize: Size(1024, 600),
      title: '教师端',
    );

    await windowManager.waitUntilReadyToShow(windowOptions, () async {
      await windowManager.show();
      await windowManager.focus();
    });
  } catch (e) {
    AppLogger.log('窗口管理器初始化失败: $e');
  }

  runApp(databaseReady ? const TeacherApp() : const DatabaseErrorApp());
}

/// 初始化本地 SQLite 数据库
///
/// 返回 false 表示数据库不可用，调用方必须停止后续启动流程
/// （否则 Repository 全部抛 StateError，表现为数据全空且无提示）。
Future<bool> _initDatabase() async {
  try {
    await AppDatabase.instance.open();
  } catch (e) {
    AppLogger.log('数据库初始化失败: $e');
    return false;
  }

  // 结构自检：需求「information 初始化时比对数据是否完全一致，不一致就重新初始化」
  try {
    final diff = await SchemaRepair.verify(AppDatabase.instance.db);
    if (diff.needsRepair) {
      AppLogger.log('数据库结构与定义不一致，开始重建: ${diff.describe()}');
      final rebuilt = await SchemaRepair.rebuild(AppDatabase.instance.db, diff);
      AppLogger.log('数据库结构已重建: ${rebuilt.join(', ')}');
      await LogRepository.instance.append(
        category: DbSchema.logCategorySchema,
        message: '启动自检发现结构不一致，已重建',
        level: 'warn',
        detail: {'problems': diff.problems, 'rebuilt': rebuilt},
      );
    } else {
      AppLogger.log('数据库结构自检通过（与定义完全一致）');
    }
  } catch (e) {
    AppLogger.log('数据库结构自检失败（继续运行）: $e');
  }

  try {
    final imported = await LegacyJsonImporter.runIfNeeded();
    if (!imported) {
      AppLogger.log('警告: 旧 JSON 数据导入未完成，部分历史数据可能暂不可见');
    }
  } catch (e) {
    AppLogger.log('旧 JSON 导入失败: $e');
  }

  // 结构一致后做一次 information 压缩备份（保留最近 3 份）
  try {
    await InformationBackup.run();
  } catch (e) {
    AppLogger.log('information 备份失败: $e');
  }

  return true;
}

class TeacherApp extends StatelessWidget {
  const TeacherApp({super.key});

  @override
  Widget build(BuildContext context) {
    // 基于窗口尺寸计算字体缩放比例
    // 基准尺寸: 1280x7 20，缩放基准: 1.0
    final screenSize = MediaQuery.of(context).size;
    const baseWidth = 1280.0;
    const baseHeight = 720.0;

    // 取宽高缩放比例的平均值，确保字体缩放与窗口变化一致
    final scaleX = screenSize.width / baseWidth;
    final scaleY = screenSize.height / baseHeight;
    final scaleFactor = (scaleX + scaleY) / 2;

    // 限制缩放范围在 0.8 ~ 1.5 之间，避免字体过小或过大
    final clampedScale = scaleFactor.clamp(0.8, 1.5);

    return MultiProvider(
      providers: [
        ChangeNotifierProvider(create: (_) => AuthProvider()),
        ChangeNotifierProvider(create: (_) => UserProvider()),
        ChangeNotifierProvider(create: (_) => ExamProvider()),
        ChangeNotifierProvider(create: (_) => QuestionProvider()),
        ChangeNotifierProvider(create: (_) => StatisticsProvider()),
        ChangeNotifierProvider(
          create: (_) {
            final provider = StudentStatusProvider();
            provider.startRefresh();
            return provider;
          },
        ),
      ],
      child: MediaQuery(
        data: MediaQuery.of(context).copyWith(
          textScaler: TextScaler.linear(clampedScale),
        ),
        child: MaterialApp(
          title: '教师端',
          debugShowCheckedModeBanner: false,
          theme: AppTheme.lightTheme,
          localizationsDelegates: const [
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          supportedLocales: const [
            Locale('zh', 'CN'),
            Locale('en', 'US'),
          ],
          locale: const Locale('zh', 'CN'),
          home: const MainNavigationPage(),
        ),
      ),
    );
  }
}

class MainNavigationPage extends StatefulWidget {
  const MainNavigationPage({super.key});

  @override
  State<MainNavigationPage> createState() => _MainNavigationPageState();
}

class _MainNavigationPageState extends State<MainNavigationPage>
    with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // 设置教师端激活标志
    _setTeacherActive();
    // 根据课表自动选择班级
    _autoSelectClassFromSchedule();
  }

  /// 根据课表自动选择班级
  Future<void> _autoSelectClassFromSchedule() async {
    // 优先恢复老师上次明确选择的班级：避免教师端重启后活跃班级被课表/默认值覆盖，
    // 导致其他班学生无法登录/自动登录。
    try {
      final prefs = await SharedPreferences.getInstance();
      final savedClass = prefs.getString('selected_class_label') ?? '';
      if (savedClass.isNotEmpty) {
        // 迁移到 SQLite 后班级信息在 classes 表，不能再检查 information/<班级> 目录
        final classIds = await ClassRepository.instance.allClassIds();
        if (classIds.contains(savedClass)) {
          AppLogger.log('启动恢复上次选择的班级: $savedClass');
          await _applyClass(savedClass);
          return;
        }
        AppLogger.log('上次选择的班级已不存在，忽略: $savedClass');
      }
    } catch (e) {
      AppLogger.log('恢复上次选择的班级失败: $e');
    }
    try {
      // 读取课表配置（SQLite config_kv）
      final data =
          await ConfigRepository.instance.read(DbSchema.configSchedule);
      if (data == null) {
        _setDefaultClass();
        return;
      }
      final periods = data['periods'] as List<dynamic>?;
      final days = data['days'] as Map<String, dynamic>?;

      if (periods == null || days == null) {
        _setDefaultClass();
        return;
      }

      // 获取当前星期几
      final now = DateTime.now();
      final weekdayMap = {1: '周一', 2: '周二', 3: '周三', 4: '周四', 5: '周五'};
      final todayLabel = weekdayMap[now.weekday];

      if (todayLabel == null) {
        // 周末，使用默认班级
        _setDefaultClass();
        return;
      }

      // 获取今天的课表
      final todaySchedule = days[todayLabel] as List<dynamic>?;
      if (todaySchedule == null || todaySchedule.isEmpty) {
        _setDefaultClass();
        return;
      }

      // 根据当前时间匹配节课
      final currentTime =
          '${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}';
      for (int i = 0; i < periods.length && i < todaySchedule.length; i++) {
        final timeStr = periods[i]['time'] as String? ?? '';
        if (timeStr.isEmpty) continue;
        final parts = timeStr.split('-');
        if (parts.length != 2) continue;
        final startTime = parts[0].trim();
        final endTime = parts[1].trim();

        if (currentTime.compareTo(startTime) >= 0 &&
            currentTime.compareTo(endTime) < 0) {
          final className = todaySchedule[i]?.toString() ?? '';
          if (className.isNotEmpty) {
            AppLogger.log('课表自动选择班级: $className ($todayLabel $timeStr)');
            await _applyClass(className);
            return;
          }
        }
      }

      // 当前时间不在任何节课内，使用默认班级
      _setDefaultClass();
    } catch (e) {
      AppLogger.log('课表自动选择班级失败: $e');
      _setDefaultClass();
    }
  }

  /// 设置默认班级
  ///
  /// 【v051】不再写死「初一01班」：班级改为年份命名后，旧名字可能已不存在，
  /// 取数据库里第一个真实班级（按年级/班号排序），一个班级都没有时留空，
  /// 由首页提示老师先去「学生管理 → 创建班级」。
  Future<void> _setDefaultClass() async {
    String fallback = '';
    try {
      final classIds = await ClassRepository.instance.allClassIds();
      if (classIds.isNotEmpty) {
        classIds.sort(ClassNaming.compareClassIds);
        fallback = classIds.first;
      }
    } catch (e) {
      AppLogger.log('读取班级列表失败，无法设置默认班级: $e');
    }
    if (fallback.isEmpty) {
      AppLogger.log('数据库里还没有班级，等待老师创建');
      return;
    }
    await _applyClass(fallback);
  }

  /// 应用班级选择
  Future<void> _applyClass(String classLabel) async {
    final authProvider = context.read<AuthProvider>();
    await authProvider.setSelectedClass(classLabel);

    try {
      // 直接调用 HttpServerService 内部方法，避免 HTTP 回环
      HttpServerService.instance.setActiveClass(classLabel);
      AppLogger.log('已设置活跃班级: $classLabel');
    } catch (e) {
      AppLogger.log('设置活跃班级失败: $e');
    }
  }

  Future<void> _setTeacherActive() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('teacher_active', true);

    // 直接调用 HttpServerService 内部方法，避免 HTTP 回环
    try {
      HttpServerService.instance.setTeacherActive(true);
      AppLogger.log('已通知后端：教师端已激活');
    } catch (e) {
      AppLogger.log('通知后端失败: $e');
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.detached) {
      _clearTeacherActiveSync();
    }
  }

  /// 同步版本的清除（使用 then 链式调用，确保在进程退出前尽可能完成）
  void _clearTeacherActiveSync() {
    try {
      SharedPreferences.getInstance().then((prefs) {
        prefs.setBool('teacher_active', false);
      });
    } catch (e) {
      AppLogger.log('清除教师激活状态失败: $e');
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _clearTeacherActive();
    super.dispose();
  }

  Future<void> _clearTeacherActive() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('teacher_active', false);
  }

  int _selectedIndex = 0;

  final List<NavigationItem> _navigationItems = [
    NavigationItem('首页', Icons.dashboard_outlined),
    NavigationItem('出题', Icons.edit_note_outlined),
    NavigationItem('统计', Icons.analytics_outlined),
    NavigationItem('学生端控制', Icons.keyboard_outlined),
    NavigationItem('学生管理', Icons.people_outline),
    NavigationItem('关于', Icons.info_outline),
  ];

  final List<Widget> _pages = [
    const DashboardPage(),
    const QuestionsPage(),
    const StatisticsPage(),
    const TypingControlPage(),
    const StudentManagementPage(),
    const ToolsPage(),
  ];

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Row(
        children: [
          // 侧边导航
          _buildSidebar(),
          // 主内容区
          Expanded(child: _pages[_selectedIndex]),
        ],
      ),
    );
  }

  Widget _buildSidebar() {
    return Container(
      width: 200,
      decoration: BoxDecoration(
        color: Colors.white.withAlpha(245),
        border: Border.all(color: const Color(0xFFE5EEFB)),
      ),
      child: Column(
        children: [
          // 标题
          Container(
            padding: const EdgeInsets.all(20),
            child: const Text(
              '教师端',
              style: TextStyle(
                fontSize: 18,
                fontWeight: FontWeight.w800,
                color: AppTheme.textPrimary,
              ),
            ),
          ),
          const Divider(height: 1),
          // 导航项
          Expanded(
            child: ListView.builder(
              padding: const EdgeInsets.symmetric(vertical: 8),
              itemCount: _navigationItems.length,
              itemBuilder: (context, index) {
                final item = _navigationItems[index];
                final isSelected = _selectedIndex == index;
                return _buildNavItem(item, index, isSelected);
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildNavItem(NavigationItem item, int index, bool isSelected) {
    return GestureDetector(
      onTap: () => setState(() => _selectedIndex = index),
      child: Container(
        margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: isSelected ? AppTheme.primaryColor : const Color(0xFFF8FBFF),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(
          children: [
            Icon(
              item.icon,
              size: 20,
              color: isSelected ? Colors.white : const Color(0xFF1E3A8A),
            ),
            const SizedBox(width: 10),
            Text(
              item.label,
              style: TextStyle(
                fontWeight: FontWeight.w700,
                fontSize: 13,
                color: isSelected ? Colors.white : const Color(0xFF1E3A8A),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class NavigationItem {
  final String label;
  final IconData icon;

  NavigationItem(this.label, this.icon);
}

/// 数据库不可用时的错误页
///
/// 典型原因：打包产物缺少 sqlite3.dll、teacher.db 被占用/损坏、无写权限。
/// 此时不能继续进入主界面，否则会表现为“学生和成绩全部为空”，难以排查。
class DatabaseErrorApp extends StatelessWidget {
  const DatabaseErrorApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      home: Scaffold(
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(32),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                const Icon(Icons.storage_outlined, size: 64, color: Colors.red),
                const SizedBox(height: 16),
                const Text(
                  '本地数据库初始化失败',
                  style: TextStyle(
                    fontSize: 24,
                    fontWeight: FontWeight.bold,
                    color: Colors.black87,
                  ),
                ),
                const SizedBox(height: 12),
                const Text(
                  '请确认程序目录下存在 sqlite3.dll，且 information 目录可读写。\n'
                  '排查详情请查看控制台日志（数据库初始化失败）。',
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 15, color: Colors.black54),
                ),
                const SizedBox(height: 24),
                ElevatedButton(
                  onPressed: () => exit(0),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: AppTheme.primaryColor,
                    foregroundColor: Colors.white,
                  ),
                  child: const Text('退出'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
