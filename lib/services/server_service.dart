import 'dart:async';import '../utils/app_logger.dart';
import 'dart:convert';
import 'dart:io';
import '../config/app_config.dart';
import 'repositories/class_repository.dart';

class ServerService {
  static ServerService? _instance;
  static ServerService get instance => _instance ??= ServerService._();

  /// 使用 Map 存储学生连接（key=studentId），O(1) 查找，避免 List.indexWhere 的 O(n) 开销
  final Map<String, StudentConnection> _connectedStudentsMap = {};
  final _studentController =
      StreamController<List<StudentConnection>>.broadcast();

  /// 当前活跃的 Socket 连接（用于服务器关闭时清理）
  final List<Socket> _activeSockets = [];

  /// ServerSocket 实例（用于服务器关闭时释放端口）
  ServerSocket? _serverSocket;

  // 端口号 - Socket 服务器端口
  static const int _socketPort = 20021;

  /// 防抖写入定时器（避免每次心跳都写文件）
  Timer? _saveDebounceTimer;
  bool _needsSave = false;

  /// 批量通知定时器（合并多次心跳为一次UI刷新，降低Flutter重建频率）
  Timer? _notifyDebounceTimer;
  bool _needsNotify = false;

  /// 心跳超时检测定时器（独立检测断开连接）
  Timer? _heartbeatTimeoutTimer;

  /// 心跳超时时间（秒）- 使用配置常量
  static const _heartbeatTimeoutSeconds = AppConfig.heartbeatTimeoutSeconds;

  ServerService._();

  Stream<List<StudentConnection>> get studentStream =>
      _studentController.stream;

  /// 获取连接学生列表的不可变视图（基于Map）
  List<StudentConnection> get connectedStudents =>
      List.unmodifiable(_connectedStudentsMap.values);

  /// 班级与学生数据统一由 SQLite（ClassRepository）提供
  final ClassRepository _classRepo = ClassRepository.instance;

  /// 保存在线状态到数据库（只更新 presence 列，不触碰资料列）
  ///
  /// `is_online` 不再落库（需求：在线状态只在教师端内存维护），
  /// 这里只持久化最后心跳时间与设备信息。
  Future<void> _savePresence() async {
    try {
      if (_connectedStudentsMap.isEmpty) return;
      for (final conn in _connectedStudentsMap.values) {
        await _classRepo.updatePresence(
          conn.student.classId,
          conn.student.id,
          lastHeartbeat: conn.lastHeartbeat,
          computerName: conn.student.computerName,
          ip: conn.student.ip,
        );
      }
      AppLogger.log(
          '已保存 ${_connectedStudentsMap.length} 条学生在线状态到数据库');
    } catch (e) {
      AppLogger.log('保存学生在线状态失败: $e');
    }
  }
  Future<void> startServer() async {
    try {
      // 加载已有的学生记录
      await _loadStudentsFromFile();

      // 启动Socket服务器用于学生状态同步
      await _startSocketServer();

      // 启动心跳超时检测（每5秒检测一次）
      _startHeartbeatTimeoutCheck();
    } catch (e) {
      AppLogger.log('服务器启动失败: $e');
    }
  }

  /// 启动心跳超时检测定时器
  void _startHeartbeatTimeoutCheck() {
    _heartbeatTimeoutTimer?.cancel();
    _heartbeatTimeoutTimer = Timer.periodic(
      const Duration(seconds: 5),
      (_) => _checkHeartbeatTimeout(),
    );
  }

  /// 立即检查心跳超时（公开方法，供刷新按钮调用）
  void forceCheckHeartbeatTimeout() {
    _checkHeartbeatTimeout();
  }

  /// 检查心跳超时（超过15秒未收到心跳视为断开）
  void _checkHeartbeatTimeout() {
    final now = DateTime.now();
    final timeout = Duration(seconds: _heartbeatTimeoutSeconds);
    bool needsNotify = false;

    for (final entry in _connectedStudentsMap.entries) {
      final conn = entry.value;
      if (conn.isOnline && now.difference(conn.lastHeartbeat) > timeout) {
        conn.isOnline = false;
        needsNotify = true;
        AppLogger.log('学生 ${conn.student.name} 心跳超时，已设为离线');
      }
    }

    if (needsNotify) {
      _debouncedSave();
      _debouncedNotify();
    }
  }

  bool _isTeacherActive = false;

  void setTeacherActive() {
    _isTeacherActive = true;
    AppLogger.log('教师端已激活');
  }

  // 重新加载学生数据
  void reloadStudents() {
    _loadStudentsFromFile();
  }

  void setTeacherInactive() {
    _isTeacherActive = false;
    AppLogger.log('教师端已停用');
  }

  bool get isTeacherActive => _isTeacherActive;
  /// 从数据库加载学生记录到内存
  Future<void> _loadStudentsFromFile() async {
    try {
      final byClass = await _classRepo.allStudentsByClass();
      // 查询成功后再替换内存表，避免数据库临时异常把在线列表清空
      _connectedStudentsMap.clear();
      for (final entry in byClass.entries) {
        for (final studentData in entry.value) {
          final studentId = studentData['id']?.toString() ?? '';
          if (studentId.isEmpty) continue;

          final student = StudentInfo(
            id: studentId,
            name: studentData['name']?.toString() ?? '',
            password: studentData['password']?.toString() ?? '',
            classId: studentData['class_id']?.toString() ?? entry.key,
            computerName: studentData['computer_name']?.toString() ?? '',
            ip: studentData['ip']?.toString() ?? '',
            registerTime: DateTime.tryParse(
                    studentData['register_time']?.toString() ?? '') ??
                DateTime.now(),
          );

          // 在线状态不落库：重启后统一从离线开始，等 Socket 心跳重新置为在线
          _connectedStudentsMap[studentId] = StudentConnection(
            student: student,
            socket: null,
            lastHeartbeat: DateTime.tryParse(
                    studentData['last_heartbeat']?.toString() ?? '') ??
                DateTime.now(),
            isOnline: false,
            studentStatus: 'offline',
            points: (studentData['points'] is num)
                ? (studentData['points'] as num).toInt()
                : 0,
          );
        }
      }

      AppLogger.log('已加载 ${_connectedStudentsMap.length} 条学生记录');
    } catch (e) {
      AppLogger.log('加载学生记录失败: $e');
    }
  }

  // 启动Socket服务器
  Future<void> _startSocketServer() async {
    try {
      _serverSocket = await ServerSocket.bind('0.0.0.0', _socketPort);
      AppLogger.log('Socket服务器启动在端口 $_socketPort');

      _serverSocket!.listen((socket) {
        _activeSockets.add(socket);
        _handleSocketConnection(socket);
      });
    } catch (e) {
      AppLogger.log('Socket服务器启动失败: $e');
    }
  }

  // 处理Socket连接（带TCP分包缓冲）
  void _handleSocketConnection(Socket socket) {
    String? studentId;
    String messageBuffer = ''; // TCP消息缓冲区

    socket.listen(
      (data) {
        messageBuffer += utf8.decode(data);
        // 按换行符分割消息（协议：每条JSON消息以\n结尾）
        while (messageBuffer.contains('\n')) {
          final splitIndex = messageBuffer.indexOf('\n');
          final message = messageBuffer.substring(0, splitIndex);
          messageBuffer = messageBuffer.substring(splitIndex + 1);
          if (message.isEmpty) continue;
          try {
            final jsonData = json.decode(message);
            studentId = jsonData['student_id'];
            final type = jsonData['type'];

            if (type == 'heartbeat') {
              // O(1) 查找，同时处理学生不在列表中的情况
              final conn = _getOrAddStudent(studentId);
              if (conn != null) {
                conn.lastHeartbeat = DateTime.now();
                conn.isOnline = true;
                conn.socket = socket;
                // 支持心跳消息中携带状态信息（如 typing、exam、online）
                if (jsonData['status'] != null) {
                  conn.studentStatus = jsonData['status'];
                }
                socket.write('${json.encode({'type': 'ack'})}\n');
                _debouncedSave(); // 防抖保存，避免频繁写磁盘
                _debouncedNotify(); // 批量通知UI刷新
              }
            } else if (type == 'status_update') {
              final conn = _getOrAddStudent(studentId);
              if (conn != null) {
                conn.studentStatus = jsonData['status'] ?? 'online';
                conn.lastHeartbeat = DateTime.now();
                socket.write('${json.encode({'type': 'status_ack'})}\n');
                _debouncedSave(); // 防抖保存
                _debouncedNotify(); // 批量通知UI刷新
              }
            }
          } catch (e) {
            // 忽略解析错误，记录日志（脱敏：仅显示消息长度，不打印原始内容）
            final msgLen = message.length;
            AppLogger.log('JSON解析错误: $e, 消息长度: $msgLen 字符');
          }
        }
      },
      onError: (error) {
        // 安全处理：确保studentId不为null
        if (studentId != null) {
          final conn = _connectedStudentsMap[studentId];
          if (conn != null) {
            conn.isOnline = false;
            _debouncedSave();
            _debouncedNotify();
          }
        }
        _activeSockets.remove(socket);
        socket.close();
      },
      onDone: () {
        // 安全处理：确保studentId不为null
        if (studentId != null) {
          final conn = _connectedStudentsMap[studentId];
          if (conn != null) {
            conn.isOnline = false;
            _debouncedSave();
            _debouncedNotify();
          }
        }
        _activeSockets.remove(socket);
      },
    );
  }

  /// O(1) 获取或添加学生连接（替代原来的 List.indexWhere + _tryAddStudentFromFiles）
  StudentConnection? _getOrAddStudent(String? studentId) {
    if (studentId == null) return null;

    // 先从内存Map中查找
    if (_connectedStudentsMap.containsKey(studentId)) {
      return _connectedStudentsMap[studentId];
    }

    // 内存中不存在，从文件异步加载（不阻塞事件循环）
    _tryAddStudentFromFilesAsync(studentId);
    return null;
  }
  /// 从数据库按 ID 查找学生并加入在线列表
  Future<void> _tryAddStudentFromFilesAsync(String studentId) async {
    try {
      final studentData = await _classRepo.findStudent(studentId);
      if (studentData == null) return;

      final student = StudentInfo(
        id: studentId,
        name: studentData['name']?.toString() ?? '',
        password: studentData['password']?.toString() ?? '',
        classId: studentData['class_id']?.toString() ?? '',
        computerName: studentData['computer_name']?.toString() ?? '',
        ip: studentData['ip']?.toString() ?? '',
        registerTime: DateTime.tryParse(
                studentData['register_time']?.toString() ?? '') ??
            DateTime.now(),
      );

      _connectedStudentsMap[studentId] = StudentConnection(
        student: student,
        socket: null,
        lastHeartbeat: DateTime.now(),
        isOnline: true,
        studentStatus: 'online',
        points: (studentData['points'] is num)
            ? (studentData['points'] as num).toInt()
            : 0,
      );
      AppLogger.log('自动添加学生到在线列表: ${student.name} (ID: $studentId)');
      _debouncedNotify();
    } catch (e) {
      AppLogger.log('查找学生失败: $e');
    }
  }

  /// 防抖保存（合并多次心跳为一次写入，避免100个学生每3秒心跳=33次/秒文件写入）
  void _debouncedSave() {
    _needsSave = true;
    _saveDebounceTimer?.cancel();
    _saveDebounceTimer = Timer(const Duration(seconds: 2), () {
      if (_needsSave) {
        _needsSave = false;
        _savePresence();
      }
    });
  }

  /// 批量通知UI刷新（合并多次心跳为一次Stream通知，降低Flutter重建频率）
  void _debouncedNotify() {
    _needsNotify = true;
    _notifyDebounceTimer?.cancel();
    _notifyDebounceTimer = Timer(const Duration(milliseconds: 500), () {
      if (_needsNotify) {
        _needsNotify = false;
        _studentController.add(List.unmodifiable(_connectedStudentsMap.values));
      }
    });
  }

  /// 强制保存（服务器关闭前调用）
  Future<void> _forceSave() async {
    _saveDebounceTimer?.cancel();
    _needsSave = false;
    // 【P15修复】无条件保存，确保 stopServer 时数据一定落盘
    await _savePresence();
  }

  /// 更新学生状态（从 StudentStatusProvider 调用）
  void updateStudentStatus(String studentId, String status) {
    if (_connectedStudentsMap.containsKey(studentId)) {
      final conn = _connectedStudentsMap[studentId]!;
      conn.studentStatus = status;
      conn.lastHeartbeat = DateTime.now();
      conn.isOnline = true;
      _debouncedSave();
      _debouncedNotify();
      AppLogger.log('ServerService: 学生 $studentId 状态更新为 $status');
    }
  }

  // 停止服务器（异步，确保数据写入完成，关闭所有Socket连接）
  Future<void> stopServer() async {
    _saveDebounceTimer?.cancel();
    _notifyDebounceTimer?.cancel();

    // 【P3修复】取消心跳超时检测定时器
    _heartbeatTimeoutTimer?.cancel();
    _heartbeatTimeoutTimer = null;

    // 【P11修复】先复制列表再遍历，避免并发修改问题
    final socketsToClose = List<Socket>.from(_activeSockets);
    final closedCount = socketsToClose.length;

    // 关闭所有活跃的Socket连接
    for (final socket in socketsToClose) {
      try {
        await socket.close();
      } catch (e) {
        // 忽略Socket关闭错误（可能是已经断开的连接）
      }
    }
    _activeSockets.clear();

    // 关闭ServerSocket，释放端口
    if (_serverSocket != null) {
      try {
        await _serverSocket!.close();
        _serverSocket = null;
        AppLogger.log('ServerSocket 已关闭，端口 $_socketPort 已释放');
      } catch (e) {
        AppLogger.log('ServerSocket 关闭失败: $e');
      }
    }

    // 强制保存所有未写入的数据
    await _forceSave();
    AppLogger.log('服务器已停止，已关闭 $closedCount 个Socket连接');
  }

  void dispose() {
    _saveDebounceTimer?.cancel();
    _saveDebounceTimer = null;
    _notifyDebounceTimer?.cancel();
    _notifyDebounceTimer = null;
    _heartbeatTimeoutTimer?.cancel();
    _heartbeatTimeoutTimer = null;

    // 【P2修复】关闭所有活跃的Socket连接
    for (final socket in _activeSockets) {
      try {
        socket.close();
      } catch (e) {
        // 忽略错误
      }
    }
    _activeSockets.clear();

    // 【P2修复】关闭ServerSocket释放端口
    _serverSocket?.close();
    _serverSocket = null;

    _studentController.close();
  }
}

// 学生连接信息
class StudentConnection {
  StudentInfo student;
  Socket? socket;
  DateTime lastHeartbeat;
  bool isOnline;
  String studentStatus; // 在线、离线、打字中、小测中
  int points; // 积分

  StudentConnection({
    required this.student,
    this.socket,
    required this.lastHeartbeat,
    this.isOnline = true,
    this.studentStatus = 'online',
    this.points = 0,
  });
}

// 学生信息
class StudentInfo {
  final String id;
  final String name;
  final String password;
  final String classId;
  final String computerName;
  final String ip;
  final DateTime registerTime;

  StudentInfo({
    required this.id,
    required this.name,
    required this.password,
    required this.classId,
    required this.computerName,
    required this.ip,
    required this.registerTime,
  });

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'password': password,
        'class_id': classId,
        'computer_name': computerName,
        'ip': ip,
        'register_time': registerTime.toIso8601String(),
      };

  factory StudentInfo.fromJson(Map<String, dynamic> json) {
    return StudentInfo(
      id: json['id'] ?? '',
      name: json['name'] ?? '',
      password: json['password'] ?? '',
      classId: json['class_id'] ?? '',
      computerName: json['computer_name'] ?? '',
      ip: json['ip'] ?? '',
      registerTime: json['register_time'] != null
          ? DateTime.parse(json['register_time'])
          : DateTime.now(),
    );
  }
}
