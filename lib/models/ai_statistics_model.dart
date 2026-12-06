/// AI 使用统计数据模型（教师端「统计 → AI 助手」）
///
/// 数据来源：`GET /api/ai/stats`，由教师端从 `ai_history` 聚合而来。
library;

/// AI 配置与开关状态
class AiStatsConfig {
  final bool enabled;
  final bool hasApiKey;
  final String model;

  /// 每人每天提问上限
  final int dailyLimit;

  const AiStatsConfig({
    this.enabled = false,
    this.hasApiKey = false,
    this.model = '',
    this.dailyLimit = 0,
  });

  factory AiStatsConfig.fromJson(Map<String, dynamic> json) => AiStatsConfig(
        enabled: json['enabled'] == true,
        hasApiKey: json['has_api_key'] == true,
        model: json['model']?.toString() ?? '',
        dailyLimit: (json['daily_limit'] as num?)?.toInt() ?? 0,
      );

  /// AI 是否可用（已开启且已配置 Key）
  bool get isAvailable => enabled && hasApiKey;
}

/// 统计概览
class AiStatsOverview {
  final int questionCount;
  final int replyCount;
  final int sessionCount;
  final int studentCount;

  /// 当前筛选范围内的班级（或全部班级）人数
  final int classStudentCount;
  final int todayQuestionCount;
  final int todayStudentCount;
  final int todayQuotaUsed;
  final int todayQuotaLimit;
  final double avgQuestionsPerStudent;
  final double avgQuestionsPerSession;
  final String lastActiveAt;

  const AiStatsOverview({
    this.questionCount = 0,
    this.replyCount = 0,
    this.sessionCount = 0,
    this.studentCount = 0,
    this.classStudentCount = 0,
    this.todayQuestionCount = 0,
    this.todayStudentCount = 0,
    this.todayQuotaUsed = 0,
    this.todayQuotaLimit = 0,
    this.avgQuestionsPerStudent = 0,
    this.avgQuestionsPerSession = 0,
    this.lastActiveAt = '',
  });

  factory AiStatsOverview.fromJson(Map<String, dynamic> json) =>
      AiStatsOverview(
        questionCount: (json['question_count'] as num?)?.toInt() ?? 0,
        replyCount: (json['reply_count'] as num?)?.toInt() ?? 0,
        sessionCount: (json['session_count'] as num?)?.toInt() ?? 0,
        studentCount: (json['student_count'] as num?)?.toInt() ?? 0,
        classStudentCount: (json['class_student_count'] as num?)?.toInt() ?? 0,
        todayQuestionCount:
            (json['today_question_count'] as num?)?.toInt() ?? 0,
        todayStudentCount: (json['today_student_count'] as num?)?.toInt() ?? 0,
        todayQuotaUsed: (json['today_quota_used'] as num?)?.toInt() ?? 0,
        todayQuotaLimit: (json['today_quota_limit'] as num?)?.toInt() ?? 0,
        avgQuestionsPerStudent:
            (json['avg_questions_per_student'] as num?)?.toDouble() ?? 0,
        avgQuestionsPerSession:
            (json['avg_questions_per_session'] as num?)?.toDouble() ?? 0,
        lastActiveAt: json['last_active_at']?.toString() ?? '',
      );

  /// 是否有任何提问记录
  bool get isEmpty => questionCount == 0 && studentCount == 0;
}

/// 每日提问趋势的一个点
class AiDailyPoint {
  final String date;
  final int questions;
  final int students;

  const AiDailyPoint({
    required this.date,
    this.questions = 0,
    this.students = 0,
  });

  factory AiDailyPoint.fromJson(Map<String, dynamic> json) => AiDailyPoint(
        date: json['date']?.toString() ?? '',
        questions: (json['questions'] as num?)?.toInt() ?? 0,
        students: (json['students'] as num?)?.toInt() ?? 0,
      );

  /// 图表标签（MM/DD）
  String get shortLabel {
    if (date.length < 10) return date;
    return '${date.substring(5, 7)}/${date.substring(8, 10)}';
  }
}

/// 学生使用情况
class AiStudentUsage {
  final String studentId;
  final String studentName;
  final String classId;
  final int questions;
  final int sessions;
  final int todayUsed;
  final int quotaLimit;
  final String lastAt;

  const AiStudentUsage({
    required this.studentId,
    this.studentName = '',
    this.classId = '',
    this.questions = 0,
    this.sessions = 0,
    this.todayUsed = 0,
    this.quotaLimit = 0,
    this.lastAt = '',
  });

  factory AiStudentUsage.fromJson(Map<String, dynamic> json) => AiStudentUsage(
        studentId: json['student_id']?.toString() ?? '',
        studentName: json['student_name']?.toString() ?? '',
        classId: json['class_id']?.toString() ?? '',
        questions: (json['questions'] as num?)?.toInt() ?? 0,
        sessions: (json['sessions'] as num?)?.toInt() ?? 0,
        todayUsed: (json['today_used'] as num?)?.toInt() ?? 0,
        quotaLimit: (json['quota_limit'] as num?)?.toInt() ?? 0,
        lastAt: json['last_at']?.toString() ?? '',
      );

  /// 展示用姓名（历史记录可能没有姓名）
  String get displayName => studentName.isNotEmpty
      ? studentName
      : (studentId.isNotEmpty ? studentId : '未知学生');
}

/// 模型使用分布
class AiModelUsage {
  final String model;
  final int count;

  const AiModelUsage({this.model = '', this.count = 0});

  factory AiModelUsage.fromJson(Map<String, dynamic> json) => AiModelUsage(
        model: json['model']?.toString() ?? '',
        count: (json['count'] as num?)?.toInt() ?? 0,
      );

  /// 展示用模型名（空模型归为「未记录」）
  String get displayName => model.isNotEmpty ? model : '未记录';
}

/// 完整统计结果
class AiStats {
  final AiStatsConfig config;
  final AiStatsOverview overview;
  final List<AiDailyPoint> daily;
  final List<AiStudentUsage> students;
  final List<AiModelUsage> models;

  /// 时间范围天数（0 表示全部）
  final int days;
  final String rangeLabel;

  const AiStats({
    this.config = const AiStatsConfig(),
    this.overview = const AiStatsOverview(),
    this.daily = const [],
    this.students = const [],
    this.models = const [],
    this.days = 7,
    this.rangeLabel = '近 7 天',
  });

  /// 空统计（首次加载 / 无数据时使用）
  static const AiStats empty = AiStats();

  factory AiStats.fromJson(Map<String, dynamic> json) {
    final range = (json['range'] as Map?)?.cast<String, dynamic>() ??
        const <String, dynamic>{};
    return AiStats(
      config: AiStatsConfig.fromJson(
          (json['config'] as Map?)?.cast<String, dynamic>() ??
              const <String, dynamic>{}),
      overview: AiStatsOverview.fromJson(
          (json['overview'] as Map?)?.cast<String, dynamic>() ??
              const <String, dynamic>{}),
      daily: (json['daily'] as List? ?? const [])
          .whereType<Map>()
          .map((e) => AiDailyPoint.fromJson(Map<String, dynamic>.from(e)))
          .toList(),
      students: (json['students'] as List? ?? const [])
          .whereType<Map>()
          .map((e) => AiStudentUsage.fromJson(Map<String, dynamic>.from(e)))
          .toList(),
      models: (json['models'] as List? ?? const [])
          .whereType<Map>()
          .map((e) => AiModelUsage.fromJson(Map<String, dynamic>.from(e)))
          .toList(),
      days: (range['days'] as num?)?.toInt() ?? 7,
      rangeLabel: range['label']?.toString() ?? '近 7 天',
    );
  }
}
