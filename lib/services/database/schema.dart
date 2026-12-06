/// 教师端 SQLite 数据库结构定义
///
/// 设计要点：
///  1. 业务数据（学生 / 成绩 / 积分 / 错题 / 兑换 / AI / 日志）全部结构化建表，
///     不再使用 information 下的散落 JSON 文件。
///  2. 不再保留 `extra_json` 兜底列：字段一律显式建列，结构变更由
///     [createStatements] 与 `SchemaRepair`（schema_repair.dart）对齐。
///  3. 成绩类表不再保存 `submission_id`：提交幂等与「已落库」核验统一由
///     [logsTable] 的流水（`category = submission`）承担。
///  4. 在线状态（is_online）、最后登录（last_login）、学生端版本上报
///     （student_versions）都不落库，只在教师端内存中维护。
///  5. AI 每日配额并入 [studentsTable]（`ai_quota_day` / `ai_quota_used`）。
///  6. 整文档读写的配置（exam_control / typing_config 等）统一存入 [configKvTable]，
///     它们的代码模式都是「整体读 → 改字段 → 整体写」，无需按字段查询。
class DbSchema {
  DbSchema._();

  // ============ 表名 ============

  static const String metaTable = 'meta';
  static const String classesTable = 'classes';
  static const String studentsTable = 'students';
  static const String examRecordsTable = 'exam_records';
  static const String typingRecordsTable = 'typing_records';
  static const String webTaskRecordsTable = 'web_task_records';
  static const String pointsLedgerTable = 'points_ledger';
  static const String pointsAdjustmentsTable = 'points_adjustments';
  static const String wrongQuestionsTable = 'wrong_questions';
  static const String exchangeItemsTable = 'points_exchange_items';
  static const String exchangeRecordsTable = 'points_exchange_records';
  static const String aiHistoryTable = 'ai_history';
  static const String typingArticlesTable = 'typing_articles';
  static const String configKvTable = 'config_kv';
  static const String logsTable = 'logs';

  // ============ meta 键名 ============

  /// 已完成旧 JSON 导入的时间（ISO8601），为空表示未导入
  static const String metaLegacyImportedAt = 'legacy_imported_at';

  /// 旧 JSON 备份目录绝对路径
  static const String metaLegacyBackupDir = 'legacy_backup_dir';

  /// 网页任务积分改为「按任务名去重取最高分」后，重算全库学生积分的时间。
  ///
  /// 为空表示还没重算过：历史数据里同一份任务被提交多次时积分被重复累加，
  /// 必须在新规则上线后整体重算一次，否则旧积分不会自动回落。
  static const String metaWebTaskPointsDedupedAt = 'web_task_points_deduped_at';

  /// 积分账本（points_ledger）按「同一任务只计最高分」重建的时间。
  ///
  /// v050 起积分只认 points_ledger 一张表：小测/打字/网页任务/手动调整/兑换
  /// 全部落这一张表，去重在读取时按业务键取最高分。历史账本行缺 `score`、
  /// 且兑换消耗没有进账本，必须整体重建一次；为空表示还没重建过。
  static const String metaPointsLedgerRebuiltAt = 'points_ledger_rebuilt_at';

  // ============ config_kv 键名 ============

  static const String configExamControl = 'exam_control';
  static const String configTypingConfig = 'typing_config';
  static const String configQuestionBank = 'question_bank_config';
  static const String configTeacherVersion = 'version_teacher';
  static const String configOnlineUpdate = 'online_update_config';
  static const String configAi = 'ai_config';
  static const String configSchedule = 'schedule';

  /// 学生端「任务测试」网页任务配置（按班级各存一个网页地址）
  static const String configWebTask = 'web_task';

  // ============ logs.category 取值 ============

  /// 收卷请求（原 collect_requests 表）
  static const String logCategoryCollectRequest = 'collect_request';

  /// 学生提交（答卷 / 打字成绩），submission_id 幂等键即落在这里
  static const String logCategorySubmission = 'submission';

  /// 结构比对与重建
  static const String logCategorySchema = 'schema';

  /// information 目录压缩备份
  static const String logCategoryBackup = 'backup';

  // ============ 建表语句（按依赖顺序） ============

  static const List<String> createStatements = <String>[
    '''
CREATE TABLE $metaTable(
  key TEXT PRIMARY KEY,
  value TEXT NOT NULL
)''',
    '''
CREATE TABLE $classesTable(
  class_id TEXT PRIMARY KEY
)''',
    '''
CREATE TABLE $studentsTable(
  class_id TEXT NOT NULL,
  id TEXT NOT NULL,
  name TEXT NOT NULL DEFAULT '',
  password TEXT NOT NULL DEFAULT '',
  computer_name TEXT NOT NULL DEFAULT '',
  ip TEXT NOT NULL DEFAULT '',
  points INTEGER NOT NULL DEFAULT 0,
  register_time TEXT,
  last_heartbeat TEXT,
  ai_quota_day TEXT,
  ai_quota_used INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY(class_id, id),
  FOREIGN KEY(class_id) REFERENCES $classesTable(class_id) ON DELETE CASCADE
)''',
    'CREATE INDEX ix_students_name ON $studentsTable(class_id, name)',
    'CREATE INDEX ix_students_device ON $studentsTable(computer_name, ip)',
    'CREATE INDEX ix_students_points ON $studentsTable(class_id, points)',
    'CREATE INDEX ix_students_ai_quota ON $studentsTable(ai_quota_day)',
    '''
CREATE TABLE $examRecordsTable(
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  class_id TEXT NOT NULL,
  student_id TEXT NOT NULL,
  student_name TEXT NOT NULL DEFAULT '',
  exam_name TEXT NOT NULL DEFAULT '',
  score REAL NOT NULL DEFAULT 0,
  points INTEGER NOT NULL DEFAULT 0,
  submit_time TEXT
)''',
    'CREATE INDEX ix_exam_student ON $examRecordsTable(class_id, student_id, exam_name)',
    '''
CREATE TABLE $typingRecordsTable(
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  class_id TEXT NOT NULL,
  student_id TEXT NOT NULL,
  student_name TEXT NOT NULL DEFAULT '',
  type TEXT NOT NULL DEFAULT '',
  speed REAL,
  accuracy REAL,
  score REAL,
  points INTEGER NOT NULL DEFAULT 0,
  elapsed_seconds INTEGER,
  correct_chars INTEGER,
  total_chars INTEGER,
  error_count INTEGER,
  submit_time TEXT
)''',
    'CREATE INDEX ix_typing_student ON $typingRecordsTable(class_id, student_id)',
    '''
CREATE TABLE $webTaskRecordsTable(
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  class_id TEXT NOT NULL,
  student_id TEXT NOT NULL,
  student_name TEXT NOT NULL DEFAULT '',
  task_name TEXT NOT NULL DEFAULT '',
  score REAL NOT NULL DEFAULT 0,
  max_score REAL NOT NULL DEFAULT 0,
  points INTEGER NOT NULL DEFAULT 0,
  duration_seconds INTEGER,
  submit_time TEXT
)''',
    'CREATE INDEX ix_web_task_student ON $webTaskRecordsTable(class_id, student_id)',
    'CREATE INDEX ix_web_task_name ON $webTaskRecordsTable(class_id, task_name)',
    '''
CREATE TABLE $pointsLedgerTable(
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  class_id TEXT NOT NULL,
  student_id TEXT NOT NULL,
  student_name TEXT NOT NULL DEFAULT '',
  points INTEGER NOT NULL DEFAULT 0,
  score REAL NOT NULL DEFAULT 0,
  source TEXT NOT NULL DEFAULT '',
  type TEXT,
  exam_name TEXT,
  date TEXT
)''',
    'CREATE INDEX ix_ledger_student ON $pointsLedgerTable(class_id, student_id)',
    '''
CREATE TABLE $pointsAdjustmentsTable(
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  class_id TEXT NOT NULL,
  student_id TEXT NOT NULL,
  student_name TEXT NOT NULL DEFAULT '',
  delta INTEGER NOT NULL DEFAULT 0,
  reason TEXT NOT NULL DEFAULT '',
  date TEXT
)''',
    'CREATE INDEX ix_adjust_student ON $pointsAdjustmentsTable(class_id, student_id)',
    '''
CREATE TABLE $wrongQuestionsTable(
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  class_id TEXT NOT NULL,
  student_id TEXT NOT NULL,
  student_name TEXT NOT NULL DEFAULT '',
  exam_name TEXT NOT NULL DEFAULT '',
  wrong_count INTEGER NOT NULL DEFAULT 0,
  total_count INTEGER NOT NULL DEFAULT 0,
  wrong_questions_json TEXT,
  submit_time TEXT
)''',
    'CREATE INDEX ix_wrong_student ON $wrongQuestionsTable(class_id, student_id)',
    '''
CREATE TABLE $exchangeItemsTable(
  id INTEGER PRIMARY KEY,
  name TEXT NOT NULL DEFAULT '',
  points_cost INTEGER NOT NULL DEFAULT 0,
  stock INTEGER NOT NULL DEFAULT 0,
  enabled INTEGER NOT NULL DEFAULT 1
)''',
    '''
CREATE TABLE $exchangeRecordsTable(
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  class_id TEXT NOT NULL DEFAULT '',
  student_id TEXT NOT NULL,
  student_name TEXT NOT NULL DEFAULT '',
  item_id INTEGER,
  item_name TEXT NOT NULL DEFAULT '',
  points_cost INTEGER NOT NULL DEFAULT 0,
  exchange_time TEXT NOT NULL
)''',
    'CREATE INDEX ix_exchange_student ON $exchangeRecordsTable(student_id)',
    '''
CREATE TABLE $aiHistoryTable(
  id TEXT PRIMARY KEY,
  session_id TEXT,
  student_id TEXT NOT NULL,
  student_name TEXT NOT NULL DEFAULT '',
  class_id TEXT NOT NULL DEFAULT '',
  role TEXT NOT NULL,
  content TEXT NOT NULL DEFAULT '',
  model TEXT NOT NULL DEFAULT '',
  created_at TEXT NOT NULL
)''',
    'CREATE INDEX ix_ai_history_student ON $aiHistoryTable(student_id, created_at)',
    'CREATE INDEX ix_ai_history_session ON $aiHistoryTable(session_id, created_at)',
    '''
CREATE TABLE $typingArticlesTable(
  type TEXT NOT NULL,
  seq INTEGER NOT NULL,
  title TEXT NOT NULL DEFAULT '',
  content TEXT NOT NULL DEFAULT '',
  PRIMARY KEY(type, seq)
)''',
    '''
CREATE TABLE $configKvTable(
  key TEXT PRIMARY KEY,
  value_json TEXT NOT NULL,
  updated_at TEXT NOT NULL
)''',
    '''
CREATE TABLE $logsTable(
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  category TEXT NOT NULL DEFAULT '',
  level TEXT NOT NULL DEFAULT 'info',
  message TEXT NOT NULL DEFAULT '',
  student_id TEXT,
  class_id TEXT,
  submission_id TEXT,
  detail_json TEXT,
  created_at TEXT NOT NULL
)''',
    'CREATE INDEX ix_logs_category ON $logsTable(category, created_at)',
    'CREATE INDEX ix_logs_created ON $logsTable(created_at)',
    // 提交幂等键：同一班级内 submission_id 唯一，重复提交由唯一索引挡下
    'CREATE UNIQUE INDEX ux_logs_submission ON $logsTable(class_id, submission_id) '
        'WHERE submission_id IS NOT NULL',
  ];

  // ============ 结构分组（供 schema_repair 使用） ============

  static Map<String, List<String>>? _statementsByTable;

  /// 建表语句按表分组：表名 -> [CREATE TABLE, CREATE INDEX...]
  ///
  /// 供 `SchemaRepair` 逐表比对/重建，避免结构定义写两份。
  static Map<String, List<String>> get statementsByTable =>
      _statementsByTable ??= _groupStatements();

  static Map<String, List<String>> _groupStatements() {
    final grouped = <String, List<String>>{};
    final tablePattern =
        RegExp(r'^CREATE\s+TABLE\s+(\w+)', caseSensitive: false);
    final indexPattern =
        RegExp(r'^CREATE\s+(?:UNIQUE\s+)?INDEX\s+\w+\s+ON\s+(\w+)',
            caseSensitive: false);

    for (final raw in createStatements) {
      final statement = raw.trim();
      final tableMatch = tablePattern.firstMatch(statement);
      if (tableMatch != null) {
        final table = tableMatch.group(1)!;
        grouped[table] = <String>[statement];
        continue;
      }
      final indexMatch = indexPattern.firstMatch(statement);
      if (indexMatch != null) {
        grouped.putIfAbsent(indexMatch.group(1)!, () => <String>[]).add(statement);
      }
    }
    return grouped;
  }

  /// 期望的表名集合（不含 sqlite_ 内部表）
  static Set<String> get expectedTables => statementsByTable.keys.toSet();
}
