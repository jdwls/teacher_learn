import 'dart:convert';import '../utils/app_logger.dart';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;

/// 学生成绩汇总（用于排名）
class StudentSummary {
  final String studentId;
  final String studentName;
  int totalScore;
  int totalCount;
  int totalPoints;
  int maxScore;

  StudentSummary({
    required this.studentId,
    required this.studentName,
    this.totalScore = 0,
    this.totalCount = 0,
    this.totalPoints = 0,
    this.maxScore = 0,
  });

  double get avgScore => maxScore > 0 ? maxScore.toDouble() : 0;
}

/// 分数段统计
class ScoreSegment {
  final String label;
  final int count;
  final double percentage;

  ScoreSegment({
    required this.label,
    required this.count,
    required this.percentage,
  });
}

/// 统计概览数据
class StatsOverview {
  final int participantCount;
  final double averageScore;
  final int highestScore;
  final int lowestScore;
  final int totalSubmissions;
  final List<ScoreSegment> distribution;

  StatsOverview({
    required this.participantCount,
    required this.averageScore,
    required this.highestScore,
    required this.lowestScore,
    required this.totalSubmissions,
    required this.distribution,
  });

  static StatsOverview empty() => StatsOverview(
        participantCount: 0,
        averageScore: 0,
        highestScore: 0,
        lowestScore: 0,
        totalSubmissions: 0,
        distribution: [],
      );
}

/// 网页任务成绩按「学生 + 任务名」去重，同一学生同一份任务只保留得分最高的
/// 那一次提交。
///
/// 学生重做同一份任务会产生多条 `web_task_records`，统计与积分都只应计入
/// 其中分数最高的一次（与课堂小测按 `exam_name` 取最高分一致）。
/// 注意必须带上 `student_id`：同一份任务会布置给全班，任务名在班里是重复的，
/// 只按任务名去重会把不同学生的成绩错误地合并成一条。
/// 任务名为空的历史记录无法判定是否同一份任务，按记录 id 视为独立任务。
///
/// 同分时保留先提交的那条（对应 SQL 的 `ORDER BY score DESC, id ASC`）。
List<Map<String, dynamic>> dedupeWebTaskRecordsByTask(
    List<Map<String, dynamic>> records) {
  final best = <String, Map<String, dynamic>>{};
  for (final record in records) {
    final taskName = record['task_name']?.toString().trim() ?? '';
    final studentId = record['student_id']?.toString() ?? '';
    final key = taskName.isEmpty
        ? '#row-$studentId-${record['id'] ?? best.length}'
        : '$studentId\u0000$taskName';
    final score = (record['score'] as num?)?.toDouble() ?? 0;
    final existing = best[key];
    if (existing == null) {
      best[key] = record;
      continue;
    }
    final existingScore = (existing['score'] as num?)?.toDouble() ?? 0;
    if (score > existingScore) best[key] = record;
  }
  return best.values.toList();
}

/// 统计数据 Provider
/// 对接真实 API：/api/score/summary/<class_id>
class StatisticsProvider extends ChangeNotifier {
  // 原始数据
  List<Map<String, dynamic>> _examRecords = [];
  List<Map<String, dynamic>> _typingRecords = [];
  List<Map<String, dynamic>> _webTaskRecords = [];
  List<Map<String, dynamic>> _wrongQuestions = [];

  /// 当前班级学生名单（仅 id/name），用于在成绩表格中补全未参加的学生
  List<Map<String, dynamic>> _classStudents = [];

  // 班级列表
  List<String> _classList = [];
  String? _selectedClass;
  String? _selectedExamName; // 选中的题库名称（null 表示全部）
  DateTimeRange? _selectedDateRange; // 选中的日期范围（null 表示全部）

  bool _isLoading = false;
  String? _error;

  // Getters
  List<String> get classList => _classList;
  List<Map<String, dynamic>> get classStudents => _classStudents;
  String? get selectedClass => _selectedClass;
  String? get selectedExamName => _selectedExamName;
  DateTimeRange? get selectedDateRange => _selectedDateRange;
  bool get isLoading => _isLoading;
  String? get error => _error;

  /// 加载班级列表
  Future<void> loadClassList() async {
    try {
      final response = await http
          .get(
            Uri.parse('http://localhost:20020/api/student/classes'),
          )
          .timeout(const Duration(seconds: 5));

      if (response.statusCode == 200) {
        final data = json.decode(response.body);
        if (data['success'] == true) {
          _classList = List<String>.from(data['classes'] ?? []);
          notifyListeners();
        }
      }
    } catch (e) {
      AppLogger.log('加载班级列表失败: $e');
    }
  }

  /// 设置当前班级并加载数据
  Future<void> selectClass(String classId) async {
    _selectedClass = classId;
    notifyListeners();
    await loadStatistics(classId);
  }

  /// 加载指定班级的统计数据
  Future<void> loadStatistics(String classId) async {
    _isLoading = true;
    _error = null;
    _classStudents = [];
    notifyListeners();

    try {
      final encodedClassId = Uri.encodeComponent(classId);
      // 成绩汇总与班级名单并行请求，名单加载失败不影响成绩统计
      final results = await Future.wait<dynamic>([
        http
            .get(
              Uri.parse(
                  'http://localhost:20020/api/score/summary/$encodedClassId'),
            )
            .timeout(const Duration(seconds: 10)),
        _fetchClassStudents(encodedClassId),
      ]);

      final response = results[0] as http.Response;
      _classStudents = results[1] as List<Map<String, dynamic>>;

      if (response.statusCode == 200) {
        final data = json.decode(response.body);
        if (data['success'] == true) {
          _examRecords = List<Map<String, dynamic>>.from(
              (data['exam_records'] ?? []).cast<Map<String, dynamic>>());
          _typingRecords = List<Map<String, dynamic>>.from(
              (data['typing_records'] ?? []).cast<Map<String, dynamic>>());
          _webTaskRecords = List<Map<String, dynamic>>.from(
              (data['web_task_records'] ?? []).cast<Map<String, dynamic>>());
          _wrongQuestions = List<Map<String, dynamic>>.from(
              (data['wrong_questions'] ?? []).cast<Map<String, dynamic>>());
        } else {
          _error = data['error'] ?? '加载失败';
        }
      } else {
        _error = '服务器返回错误: ${response.statusCode}';
      }
    } catch (e) {
      _error = '连接服务器失败: $e';
      AppLogger.log('加载统计数据失败: $e');
    }

    _isLoading = false;
    notifyListeners();
  }

  /// 获取班级学生名单（接口只返回 id/name），失败时返回空列表
  Future<List<Map<String, dynamic>>> _fetchClassStudents(
      String encodedClassId) async {
    try {
      final response = await http
          .get(
            Uri.parse(
                'http://localhost:20020/api/class-students/$encodedClassId'),
          )
          .timeout(const Duration(seconds: 10));
      if (response.statusCode == 200) {
        final data = json.decode(response.body);
        if (data['success'] == true) {
          return (data['students'] as List<dynamic>? ?? [])
              .cast<Map<String, dynamic>>();
        }
      }
    } catch (e) {
      AppLogger.log('加载班级学生名单失败: $e');
    }
    return [];
  }

  // ============ 日期筛选辅助方法 ============

  /// 判断记录的提交时间是否在选中日期范围内
  bool _isInDateRange(Map<String, dynamic> record) {
    if (_selectedDateRange == null) return true;
    final timeStr = record['submit_time']?.toString() ?? '';
    if (timeStr.isEmpty) return true;
    final submitTime = DateTime.tryParse(timeStr);
    if (submitTime == null) return true;
    final start = DateTime(_selectedDateRange!.start.year,
        _selectedDateRange!.start.month, _selectedDateRange!.start.day);
    final end = DateTime(_selectedDateRange!.end.year,
        _selectedDateRange!.end.month, _selectedDateRange!.end.day, 23, 59, 59);
    return !submitTime.isBefore(start) && !submitTime.isAfter(end);
  }

  /// 获取日期筛选后的打字记录
  List<Map<String, dynamic>> get _dateFilteredTypingRecords {
    if (_selectedDateRange == null) return _typingRecords;
    return _typingRecords.where(_isInDateRange).toList();
  }

  // ============ 中英文打字（合并 Tab） ============

  /// 中英文打字概览（中文 + 英文合并统计）
  StatsOverview get typingOverview {
    return _calculateOverview(_dateFilteredTypingRecords, 'score');
  }

  /// 中英文打字排名（中文 + 英文合并统计）
  List<StudentSummary> get typingRankings {
    return _calculateRankings(_dateFilteredTypingRecords, 'score');
  }

  /// 打字分数列表（用于分数段柱状图）
  List<int> get typingScores {
    return _dateFilteredTypingRecords
        .map((r) => (r['score'] as num?)?.toInt() ?? 0)
        .where((s) => s > 0)
        .toList();
  }

  /// 选择日期范围
  void selectDateRange(DateTimeRange? dateRange) {
    _selectedDateRange = dateRange;
    notifyListeners();
  }

  // ============ 课堂小测统计 ============

  /// 获取过滤后的小测记录（按题库和日期筛选）
  List<Map<String, dynamic>> get _filteredExamRecords {
    var records = _examRecords;
    if (_selectedExamName != null) {
      records =
          records.where((r) => r['exam_name'] == _selectedExamName).toList();
    }
    if (_selectedDateRange != null) {
      records = records.where(_isInDateRange).toList();
    }
    return records;
  }

  /// 获取课堂小测概览
  StatsOverview get examOverview {
    return _calculateOverview(_filteredExamRecords, 'score');
  }

  /// 获取当前筛选后的小测分数列表（用于10分段柱状图）
  List<int> get examScores {
    return _filteredExamRecords
        .map((r) => (r['score'] as num?)?.toInt() ?? 0)
        .where((s) => s > 0)
        .toList();
  }

  /// 获取课堂小测学生排名（同一学生多次小测取平均分）
  List<StudentSummary> get examRankings {
    return _calculateRankings(_filteredExamRecords, 'score');
  }

  /// 获取课堂小测的考试名称列表（用于筛选）
  List<String> get examNames {
    final names = <String>{};
    for (final record in _examRecords) {
      final name = record['exam_name']?.toString() ?? '';
      if (name.isNotEmpty) names.add(name);
    }
    return names.toList();
  }

  /// 获取过滤后的错题记录（按题库和日期筛选）
  List<Map<String, dynamic>> get filteredWrongQuestions {
    var records = _wrongQuestions;
    if (_selectedExamName != null) {
      records =
          records.where((r) => r['exam_name'] == _selectedExamName).toList();
    }
    if (_selectedDateRange != null) {
      records = records.where(_isInDateRange).toList();
    }
    return records;
  }

  /// 选择题库筛选
  void selectExamName(String? examName) {
    _selectedExamName = examName;
    notifyListeners();
  }

  /// 获取指定学生的错题记录（按当前题库筛选）
  List<Map<String, dynamic>> getStudentWrongQuestions(String studentId) {
    final filtered = filteredWrongQuestions;
    return filtered.where((r) => r['student_id'] == studentId).toList();
  }

  /// 获取指定学生的提交次数（按当前题库筛选）
  int getStudentSubmitCount(String studentId) {
    return _filteredExamRecords
        .where((r) => r['student_id'] == studentId)
        .length;
  }

  /// 获取学生打字平均速度
  ///
  /// [type] 为 `all` 时统计中文+英文全部打字记录。
  int getStudentTypingAvgSpeed(String studentId, String type) {
    final filtered = _typingRecordsOfStudent(studentId, type);
    if (filtered.isEmpty) return 0;
    int totalSpeed = 0;
    int count = 0;
    for (final r in filtered) {
      final speed = (r['speed'] as num?)?.toInt() ?? 0;
      if (speed > 0) {
        totalSpeed += speed;
        count++;
      }
    }
    return count > 0 ? (totalSpeed / count).round() : 0;
  }

  /// 获取学生打字平均准确率
  int getStudentTypingAvgAccuracy(String studentId, String type) {
    final filtered = _typingRecordsOfStudent(studentId, type);
    if (filtered.isEmpty) return 0;
    int totalAccuracy = 0;
    int count = 0;
    for (final r in filtered) {
      final accuracy = (r['accuracy'] as num?)?.toInt() ?? 0;
      if (accuracy > 0) {
        totalAccuracy += accuracy;
        count++;
      }
    }
    return count > 0 ? (totalAccuracy / count).round() : 0;
  }

  /// 获取学生打字详细记录列表
  List<Map<String, dynamic>> getStudentTypingRecords(
      String studentId, String type) {
    return _typingRecordsOfStudent(studentId, type);
  }

  /// 取某学生某类打字的最高分（无记录返回 null，用于表格「中文/英文」列）
  int? getStudentTypingMaxScore(String studentId, String type) {
    final records = _typingRecordsOfStudent(studentId, type);
    if (records.isEmpty) return null;
    int maxScore = 0;
    for (final r in records) {
      final score = (r['score'] as num?)?.toInt() ?? 0;
      if (score > maxScore) maxScore = score;
    }
    return maxScore;
  }

  /// 取某学生某类打字的提交次数
  int getStudentTypingCount(String studentId, String type) {
    return _typingRecordsOfStudent(studentId, type).length;
  }

  /// 取某学生在日期范围内、指定类型的打字记录
  ///
  /// [type] 传 `all` 表示中文+英文全部（合并 Tab 用）。
  List<Map<String, dynamic>> _typingRecordsOfStudent(
      String studentId, String type) {
    return _dateFilteredTypingRecords
        .where((r) =>
            r['student_id'] == studentId &&
            (type == 'all' || r['type'] == type))
        .toList();
  }

  /// 获取题库列表（从 HTTP API）
  List<String> _bankList = [];
  List<String> get bankList => _bankList;

  Future<void> loadBankList() async {
    try {
      final response = await http
          .get(
            Uri.parse('http://localhost:20020/api/question-banks'),
          )
          .timeout(const Duration(seconds: 5));
      if (response.statusCode == 200) {
        final data = json.decode(response.body);
        if (data['success'] == true) {
          _bankList = (data['data'] as List<dynamic>?)
                  ?.map((b) => b['name']?.toString() ?? '')
                  .where((n) => n.isNotEmpty)
                  .toList() ??
              [];
          notifyListeners();
        }
      }
    } catch (e) {
      // ignore
    }
  }

  // ============ 网页任务成绩统计 ============

  /// 日期筛选后的网页任务成绩记录（含同一任务的多次提交）
  List<Map<String, dynamic>> get _dateFilteredWebTaskRecords {
    if (_selectedDateRange == null) return _webTaskRecords;
    return _webTaskRecords.where(_isInDateRange).toList();
  }

  /// 按任务名去重后的网页任务成绩记录（同一任务只保留最高分那次）
  ///
  /// 学生可以重做同一份任务并重新提交，但同一份任务的分数只应计入一次；
  /// 与课堂小测「按考试名取最高分」的口径保持一致。
  /// 任务名为空的历史记录无法判定是否同一份任务，按记录 id 视为独立任务。
  List<Map<String, dynamic>> get _dedupedWebTaskRecords =>
      dedupeWebTaskRecordsByTask(_dateFilteredWebTaskRecords);

  /// 网页任务成绩概览（同一任务只计一次，取最高分）
  StatsOverview get webTaskOverview {
    return _calculateOverview(_dedupedWebTaskRecords, 'score');
  }

  /// 网页任务成绩排名（同一任务只计最高分，与打字口径一致）
  List<StudentSummary> get webTaskRankings {
    return _calculateRankings(_dedupedWebTaskRecords, 'score');
  }

  /// 网页任务成绩分数列表（用于分数段柱状图，同一任务只计一次）
  List<int> get webTaskScores {
    return _dedupedWebTaskRecords
        .map((r) => (r['score'] as num?)?.toInt() ?? 0)
        .where((s) => s > 0)
        .toList();
  }

  /// 获取学生的网页任务详细记录（同一任务只保留最高分那次）
  List<Map<String, dynamic>> getStudentWebTaskRecords(String studentId) {
    return _dedupedWebTaskRecords
        .where((r) => r['student_id'] == studentId)
        .toList();
  }

  /// 获取学生最近一次网页任务提交时间（含被判为重复而未计入统计的提交）
  String getStudentWebTaskLatestSubmitTime(String studentId) {
    String latest = '';
    for (final r in _dateFilteredWebTaskRecords) {
      if (r['student_id'] != studentId) continue;
      final t = r['submit_time']?.toString() ?? '';
      if (t.compareTo(latest) > 0) latest = t;
    }
    return latest;
  }

  // ============ 通用计算方法 ============

  /// 计算概览统计
  StatsOverview _calculateOverview(
      List<Map<String, dynamic>> records, String scoreField) {
    if (records.isEmpty) return StatsOverview.empty();

    final scores = records
        .map((r) => (r[scoreField] as num?)?.toInt() ?? 0)
        .where((s) => s > 0)
        .toList();

    if (scores.isEmpty) return StatsOverview.empty();

    // 参与学生数（去重）
    final studentIds = <String>{};
    for (final record in records) {
      studentIds.add(record['student_id']?.toString() ?? '');
    }

    final avg = scores.reduce((a, b) => a + b) / scores.length;
    final highest = scores.reduce((a, b) => a > b ? a : b);
    final lowest = scores.reduce((a, b) => a < b ? a : b);

    // 分数段分布
    final distribution = _calculateDistribution(scores);

    return StatsOverview(
      participantCount: studentIds.length,
      averageScore: avg,
      highestScore: highest,
      lowestScore: lowest,
      totalSubmissions: records.length,
      distribution: distribution,
    );
  }

  /// 计算分数段分布
  List<ScoreSegment> _calculateDistribution(List<int> scores) {
    final segments = [
      {'label': '90-100', 'min': 90, 'max': 101, 'color': 0},
      {'label': '80-89', 'min': 80, 'max': 90, 'color': 1},
      {'label': '70-79', 'min': 70, 'max': 80, 'color': 2},
      {'label': '60-69', 'min': 60, 'max': 70, 'color': 3},
      {'label': '0-59', 'min': 0, 'max': 60, 'color': 4},
    ];

    final total = scores.length;
    return segments.map((seg) {
      final minVal = seg['min'] as int;
      final maxVal = seg['max'] as int;
      final count = scores.where((s) => s >= minVal && s < maxVal).length;
      final pct = total > 0 ? count / total * 100 : 0.0;
      return ScoreSegment(
        label: seg['label'] as String,
        count: count,
        percentage: pct,
      );
    }).toList();
  }

  /// 计算学生排名（同一学生多次取平均分，按平均分降序排列）
  List<StudentSummary> _calculateRankings(
      List<Map<String, dynamic>> records, String scoreField) {
    final studentMap = <String, StudentSummary>{};

    for (final record in records) {
      final studentId = record['student_id']?.toString() ?? '';
      final studentName = record['student_name']?.toString() ?? '';
      final score = (record[scoreField] as num?)?.toInt() ?? 0;
      final points = (record['points'] as num?)?.toInt() ?? 0;

      if (studentId.isEmpty) continue;

      if (!studentMap.containsKey(studentId)) {
        studentMap[studentId] = StudentSummary(
          studentId: studentId,
          studentName: studentName,
        );
      }

      final summary = studentMap[studentId]!;
      summary.totalScore += score;
      summary.totalCount += 1;
      summary.totalPoints += points;
      if (score > summary.maxScore) summary.maxScore = score;
    }

    // 按平均分降序排列
    final rankings = studentMap.values.toList();
    rankings.sort((a, b) => b.avgScore.compareTo(a.avgScore));
    return rankings;
  }

  // ============ 学生详细数据 ============

  // 选中查看详情的学生ID
  String? _selectedStudentId;
  Map<String, dynamic>? _studentDetail;
  bool _isLoadingDetail = false;

  String? get selectedStudentId => _selectedStudentId;
  Map<String, dynamic>? get studentDetail => _studentDetail;
  bool get isLoadingDetail => _isLoadingDetail;

  /// 加载学生详细数据
  Future<void> loadStudentDetail(String studentId) async {
    _selectedStudentId = studentId;
    _isLoadingDetail = true;
    _studentDetail = null;
    notifyListeners();

    try {
      final response = await http
          .get(
            Uri.parse('http://localhost:20020/api/student-detail/$studentId'),
          )
          .timeout(const Duration(seconds: 10));

      if (response.statusCode == 200) {
        final data = json.decode(response.body);
        if (data['success'] == true) {
          _studentDetail = data['data'] as Map<String, dynamic>?;
        }
      }
    } catch (e) {
      AppLogger.log('加载学生详情失败: $e');
    }

    _isLoadingDetail = false;
    notifyListeners();
  }

  /// 关闭学生详情面板
  void closeStudentDetail() {
    _selectedStudentId = null;
    _studentDetail = null;
    _isLoadingDetail = false;
    notifyListeners();
  }

  void clearError() {
    _error = null;
    notifyListeners();
  }
}
