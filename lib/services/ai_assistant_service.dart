import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:path/path.dart' as path;

import '../utils/app_logger.dart';
import 'database/app_database.dart';
import 'database/schema.dart';
import 'repositories/ai_repository.dart';
import 'repositories/class_repository.dart';
import 'repositories/config_repository.dart';

/// AI 学习助手服务（教师端）
///
/// 职责：
///   1. 维护 AI 配置（服务商 / API 地址 / API Key / 模型 / 系统提示词等）
///   2. 代理学生端的提问请求（API Key 只保留在教师端，绝不下发给学生端）
///   3. 持久化学生与 AI 的对话记录（information/manage/ai_history.json）
///
/// 配置文件：information/manage/ai_config.json
/// 历史文件：information/manage/ai_history.json
class AiAssistantService {
  AiAssistantService._();

  static AiAssistantService? _instance;
  static AiAssistantService get instance => _instance ??= AiAssistantService._();

  // ============ 常量 ============

  /// 默认服务商（需求：默认为 DeepSeek）
  static const String providerDeepSeek = 'deepseek';

  /// 其他 OpenAI 兼容服务商（自建 / 中转）
  static const String providerOpenAiCompatible = 'openai_compatible';

  /// DeepSeek 默认 API 地址
  static const String deepSeekBaseUrl = 'https://api.deepseek.com';

  /// DeepSeek 默认模型
  static const String deepSeekModel = 'deepseek-chat';

  /// OpenAI 兼容服务默认 API 地址（占位，教师需按实际服务修改）
  static const String openAiCompatibleBaseUrl = 'https://api.openai.com/v1';

  /// OpenAI 兼容服务默认模型
  static const String openAiCompatibleModel = 'gpt-4o-mini';

  /// 输出格式要求：学生端与教师端都按 Markdown 渲染 AI 回复。
  ///
  /// 老版本保存的系统提示词里没有这条要求，请求时由 [buildSystemPrompt]
  /// 统一兜底追加，避免升级后历史配置仍输出纯文本。
  static const String markdownOutputInstruction =
      '输出格式要求：请使用 Markdown 排版——标题用 ###，要点用有序或无序列表，'
      '代码必须放在 ``` 代码块中并标注语言，重点内容可用 **加粗**，不要输出整段纯文本。';

  /// 默认系统提示词
  static const String defaultSystemPrompt = '你是「信息科技」课堂的 AI 学习助手，面向初中学生。\n'
      '回答要求：\n'
      '1. 使用简洁易懂的中文，先给结论，再解释原因；\n'
      '2. 涉及代码时给出完整可运行的示例，并逐行注释；\n'
      '3. 回答尽量控制在 400 字以内，条理清晰，必要时分点说明；\n'
      '4. 不讨论与学习无关的闲聊话题，礼貌地引导学生回到学习内容；\n'
      '5. 使用 Markdown 排版（标题 / 列表 / 代码块），便于学生阅读。';

  /// 单条提问最大长度（字符）
  static const int maxMessageLength = 2000;

  /// 每个学生保留的历史消息条数上限
  static const int maxHistoryPerStudent = 200;

  /// 历史记录 id 的自增序号：Windows 下 DateTime.now() 的实际分辨率可能只有
  /// 1~15ms，仅用时间戳会让同一时刻的两条消息生成相同 id，被 INSERT OR IGNORE 吞掉。
  static int _historyIdSeq = 0;

  /// 上游请求超时（大模型响应较慢，需放宽）
  static const Duration requestTimeout = Duration(seconds: 90);

  /// 测试连接超时
  static const Duration testTimeout = Duration(seconds: 30);

  /// 默认每人每天提问上限（一节课的合理额度）
  static const int defaultMaxRequestsPerDay = 10;

  /// 兼容旧版「每分钟上限」字段名（读取时回退）
  static const String legacyMinuteLimitKey = 'max_requests_per_minute';

  /// 旧数据（无 session_id）归入的虚拟会话 ID
  static const String legacySessionId = '__legacy__';

  // ============ 状态 ============

  /// 共享 HTTP Client，避免每次请求新建连接
  final http.Client _client = http.Client();

  /// 整文档配置仓库（AI 配置）
  final ConfigRepository _configRepo = ConfigRepository.instance;

  /// AI 历史与配额仓库
  final AiRepository _aiRepo = AiRepository.instance;

  /// 当前配置（内存镜像，落盘见 [configPath]）
  Map<String, dynamic> _config = defaultConfig();

  /// 每日配额：日期(yyyy-MM-dd) -> { studentId -> 已用次数 }
  Map<String, Map<String, int>> _quotas = {};

  /// 历史文件锁（串行化读改写，避免并发丢失记录）
  Future<void>? _historyLock;

  // ============ 路径 ============

  /// 测试用数据库路径覆盖：非空时把数据库指向该文件，
  /// 避免测试污染真实的 information/teacher.db。
  static String? manageDirOverride;

  /// 应用测试覆盖（由 [manageDirOverride] 推导数据库路径）
  static void applyTestOverride() {
    final override = manageDirOverride;
    if (override == null || override.isEmpty) return;
    final dir = Directory(override);
    if (!dir.existsSync()) dir.createSync(recursive: true);
    AppDatabase.instance.overridePath =
        path.join(override, 'ai_test.db');
  }

  /// AI 配置的逻辑标识（实际存储于 SQLite config_kv 表）
  String get configPath => 'db:ai_config';

  /// AI 对话历史的逻辑标识（实际存储于 SQLite ai_history 表）
  String get historyPath => 'db:ai_history';

  /// 每日配额的逻辑标识（实际存储在 SQLite `students.ai_quota_*` 列）
  String get quotaPath => 'db:students.ai_quota';

  // ============ 默认配置 ============

  /// 生成一份默认配置（未启用、DeepSeek、无 Key）
  static Map<String, dynamic> defaultConfig() {
    return {
      'enabled': false,
      'provider': providerDeepSeek,
      'base_url': deepSeekBaseUrl,
      'api_key': '',
      'model': deepSeekModel,
      'system_prompt': defaultSystemPrompt,
      'temperature': 0.7,
      'max_tokens': 2000,
      'context_messages': 10,
      'max_requests_per_day': defaultMaxRequestsPerDay,
      'updated_at': DateTime.now().toIso8601String(),
    };
  }

  /// 服务商对应的默认 API 地址
  static String defaultBaseUrlFor(String provider) =>
      provider == providerDeepSeek ? deepSeekBaseUrl : openAiCompatibleBaseUrl;

  /// 服务商对应的默认模型
  static String defaultModelFor(String provider) =>
      provider == providerDeepSeek ? deepSeekModel : openAiCompatibleModel;

  /// 组装最终系统提示词
  ///
  /// 教师自定义提示词未提到 Markdown 时自动追加输出格式要求，
  /// 保证学生端 / 教师端的 Markdown 渲染有内容可排；已提到则尊重教师配置。
  static String buildSystemPrompt(String configuredPrompt) {
    final prompt = configuredPrompt.trim();
    if (prompt.toLowerCase().contains('markdown')) return prompt;
    if (prompt.isEmpty) return markdownOutputInstruction;
    return '$prompt\n\n$markdownOutputInstruction';
  }

  // ============ 配置读取 ============

  /// 是否已启用（学生端是否可见）
  bool get enabled => _config['enabled'] == true;

  /// 当前服务商
  String get provider => _config['provider']?.toString() ?? providerDeepSeek;

  /// 当前 API 地址
  String get baseUrl {
    final raw = (_config['base_url']?.toString() ?? '').trim();
    return raw.isEmpty ? defaultBaseUrlFor(provider) : raw;
  }

  /// 当前模型名
  String get model {
    final raw = (_config['model']?.toString() ?? '').trim();
    return raw.isEmpty ? defaultModelFor(provider) : raw;
  }

  /// 当前 API Key
  String get apiKey => _config['api_key']?.toString() ?? '';

  /// 是否已配置 API Key
  bool get hasApiKey => apiKey.trim().isNotEmpty;

  /// 系统提示词
  String get systemPrompt => (_config['system_prompt']?.toString() ?? '').trim();

  /// 采样温度
  double get temperature => (_config['temperature'] as num?)?.toDouble() ?? 0.7;

  /// 最大输出 token
  int get maxTokens => (_config['max_tokens'] as num?)?.toInt() ?? 2000;

  /// 携带的上下文消息条数
  int get contextMessages =>
      (_config['context_messages'] as num?)?.toInt() ?? 10;

  /// 每名学生每天提问上限（兼容旧的 max_requests_per_minute 字段）
  int get maxRequestsPerDay {
    final value = (_config['max_requests_per_day'] as num?)?.toInt() ??
        (_config[legacyMinuteLimitKey] as num?)?.toInt();
    if (value == null || value <= 0) return defaultMaxRequestsPerDay;
    return value;
  }

  /// 完整配置的只读副本（教师端 UI 使用，含 API Key）
  Map<String, dynamic> get config => Map<String, dynamic>.unmodifiable(_config);

  /// 供学生端读取的公开配置（**不含 API Key**）
  Map<String, dynamic> get publicConfig => {
        'enabled': enabled,
        'provider': provider,
        'model': model,
        'has_api_key': hasApiKey,
      };

  // ============ 初始化 ============

  /// 加载配置 + 确保历史文件存在（教师端启动时调用）
  Future<void> init() async {
    try {
      final data = await _configRepo.read(DbSchema.configAi);
      if (data != null) {
        // 老配置缺少新字段时用默认值补齐
        _config = {...defaultConfig(), ...data};
      } else {
        await saveConfig(_config);
        AppLogger.log('AI 配置不存在，已创建默认配置');
      }
    } catch (e) {
      AppLogger.log('加载 AI 配置失败，使用默认配置: $e');
      _config = defaultConfig();
    }

    AppLogger.log('AI 助手配置: enabled=$enabled, provider=$provider, '
        'model=$model, hasKey=$hasApiKey');

    // 加载每日配额（仅今日）
    await _loadQuotas();
  }

  // ============ 每日配额 ============

  /// 本地日期键（yyyy-MM-dd）
  static String _todayKey() {
    final now = DateTime.now();
    return '${now.year}-${now.month.toString().padLeft(2, '0')}-'
        '${now.day.toString().padLeft(2, '0')}';
  }

  /// 某学生今日已用次数
  int todayUsedCount(String studentId) {
    return _quotas[_todayKey()]?[studentId] ?? 0;
  }

  /// 某学生今日剩余次数
  int todayRemainingCount(String studentId) {
    final remaining = maxRequestsPerDay - todayUsedCount(studentId);
    return remaining < 0 ? 0 : remaining;
  }

  /// 今日各学生已用次数（教师端展示用）
  Map<String, int> todayUsage() =>
      Map<String, int>.unmodifiable(_quotas[_todayKey()] ?? const {});

  /// 加载今日配额（历史日期数据由数据库清理）
  Future<void> _loadQuotas() async {
    try {
      final today = _todayKey();
      // 清理历史日期的配额，避免数据无限增长
      await _aiRepo.purgeQuotasBefore(today);
      final used = await _aiRepo.quotasOfDay(today);
      _quotas = {if (used.isNotEmpty) today: used};
      AppLogger.log('已加载 AI 每日配额，今日已用学生数: ${used.length}');
    } catch (e) {
      AppLogger.log('加载 AI 配额失败: $e');
      _quotas = {};
    }
  }

  /// 原子地「检查 + 扣减」一次配额（一发起就扣）。
  ///
  /// 返回 null 表示扣减成功；返回字符串表示配额已用完（可直接展示给学生）。
  /// SQLite 下由 `UPDATE ... WHERE used < limit` 保证并发安全，无需外层锁。
  Future<String?> _tryConsumeQuota(String studentId) async {
    try {
      final error = await _aiRepo.tryConsumeQuota(
        _todayKey(),
        studentId,
        maxRequestsPerDay,
      );
      if (error != null) {
        final used = maxRequestsPerDay;
        return '今日 AI 提问次数已用完（$used/$maxRequestsPerDay），明天再来吧';
      }
      // 同步内存镜像，供 UI 展示
      final today = _todayKey();
      final dayMap = _quotas.putIfAbsent(today, () => <String, int>{});
      dayMap[studentId] = (dayMap[studentId] ?? 0) + 1;
      return null;
    } catch (e) {
      AppLogger.log('扣减 AI 配额失败: $e');
      return 'AI 配额校验失败，请稍后重试';
    }
  }

  /// 退还一次配额（仅用于教师端配置类错误，学生无法避免）
  Future<void> _refundQuota(String studentId) async {
    try {
      await _aiRepo.refundQuota(_todayKey(), studentId);
      final dayMap = _quotas[_todayKey()];
      if (dayMap != null) {
        final used = dayMap[studentId] ?? 0;
        if (used <= 1) {
          dayMap.remove(studentId);
        } else {
          dayMap[studentId] = used - 1;
        }
      }
      AppLogger.log('已退还 1 次 AI 配额（教师端配置错误）: $studentId');
    } catch (e) {
      AppLogger.log('退还 AI 配额失败: $e');
    }
  }

  /// 该状态码是否属于「教师端配置错误」——这类错误应退还配额
  static bool _isTeacherConfigError(int statusCode) =>
      statusCode == 401 || statusCode == 402 || statusCode == 404;

  // ============ 配置保存 ============

  /// 保存配置（tmp 写入 + JSON 回读校验 + rename 原子替换）
  Future<bool> saveConfig(Map<String, dynamic> config) async {
    try {
      final merged = {...defaultConfig(), ...config};

      // 旧版字段迁移：只有 max_requests_per_minute 时把它作为每日上限，
      // 否则 defaultConfig 的默认值会把旧配置覆盖掉。
      if (!config.containsKey('max_requests_per_day') &&
          config.containsKey(legacyMinuteLimitKey)) {
        final legacyValue =
            (config[legacyMinuteLimitKey] as num?)?.toInt() ?? 0;
        if (legacyValue > 0) {
          merged['max_requests_per_day'] = legacyValue;
        }
      }
      merged.remove(legacyMinuteLimitKey);

      merged['provider'] = (merged['provider']?.toString() ?? '').trim().isEmpty
          ? providerDeepSeek
          : merged['provider'].toString().trim();
      merged['base_url'] = merged['base_url']?.toString().trim() ?? '';
      merged['model'] = merged['model']?.toString().trim() ?? '';
      merged['api_key'] = merged['api_key']?.toString().trim() ?? '';
      merged['enabled'] = merged['enabled'] == true;
      merged['updated_at'] = DateTime.now().toIso8601String();

      final ok = await _configRepo.write(DbSchema.configAi, merged);
      if (!ok) return false;

      _config = merged;
      AppLogger.log('AI 配置已保存');
      return true;
    } catch (e) {
      AppLogger.log('保存 AI 配置失败: $e');
      return false;
    }
  }

  // ============ 对话 ============

  /// 统一的请求前置校验（非流式与流式共用）
  ///
  /// 返回 null 表示校验通过；返回 [AiChatResult] 表示应直接返回该失败结果。
  AiChatResult? _validateRequest({
    required String studentId,
    required String message,
  }) {
    final trimmed = message.trim();
    if (trimmed.isEmpty) {
      return AiChatResult.failure('提问内容不能为空', statusCode: 400);
    }
    if (trimmed.length > maxMessageLength) {
      return AiChatResult.failure('提问内容过长（最多 $maxMessageLength 字）',
          statusCode: 400);
    }
    if (!enabled) {
      return AiChatResult.failure('教师尚未开启 AI 助手', statusCode: 403);
    }
    if (!hasApiKey) {
      return AiChatResult.failure('教师尚未配置 AI 的 API Key', statusCode: 503);
    }
    if (studentId.trim().isEmpty) {
      return AiChatResult.failure('缺少学生身份信息', statusCode: 400);
    }
    return null;
  }

  /// 组装发给上游的 messages（system 提示词 + 当前会话历史 + 本次提问）
  Future<List<Map<String, String>>> _buildUpstreamMessages({
    required String studentId,
    required String message,
    required String sessionId,
  }) async {
    final history = await _recentMessages(studentId, contextMessages, sessionId);
    final prompt = buildSystemPrompt(systemPrompt);
    return [
      if (prompt.isNotEmpty) {'role': 'system', 'content': prompt},
      ...history,
      {'role': 'user', 'content': message.trim()},
    ];
  }

  /// 学生端提问（经教师端代理调用上游大模型，非流式）
  ///
  /// [sessionId] 为空表示新建一个会话，响应会回传实际使用的 session_id。
  /// 返回 [AiChatResult]，失败时 [AiChatResult.error] 为可直接展示给学生的话术。
  Future<AiChatResult> chat({
    required String studentId,
    required String studentName,
    required String classId,
    required String message,
    String sessionId = '',
  }) async {
    // 前置校验
    final invalid = _validateRequest(studentId: studentId, message: message);
    if (invalid != null) return invalid;
    final trimmed = message.trim();

    // 配额：一发起就扣（原子检查 + 扣减）
    final quotaError = await _tryConsumeQuota(studentId);
    if (quotaError != null) {
      return AiChatResult.failure(quotaError, statusCode: 429);
    }

    // 会话：未指定则新建
    final effectiveSessionId = sessionId.trim().isEmpty
        ? '${DateTime.now().millisecondsSinceEpoch}_$studentId'
        : sessionId.trim();

    final messages = await _buildUpstreamMessages(
      studentId: studentId,
      message: trimmed,
      sessionId: effectiveSessionId,
    );

    final requestTime = DateTime.now();
    try {
      final response = await _client
          .post(
            Uri.parse('${_normalizedBaseUrl()}/chat/completions'),
            headers: {
              'Content-Type': 'application/json',
              'Authorization': 'Bearer ${apiKey.trim()}',
            },
            body: json.encode({
              'model': model,
              'messages': messages,
              'temperature': temperature,
              'max_tokens': maxTokens,
              'stream': false,
            }),
          )
          .timeout(requestTimeout);

      if (response.statusCode != 200) {
        final error =
            _describeHttpError(response.statusCode, _decodeBody(response));
        AppLogger.log('AI 请求失败(${response.statusCode}): $error');
        // 教师端配置类错误退还配额，学生无法避免
        if (_isTeacherConfigError(response.statusCode)) {
          await _refundQuota(studentId);
        }
        return AiChatResult.failure(error, statusCode: 502);
      }

      final reply = _extractReply(_decodeBody(response));
      if (reply.isEmpty) {
        AppLogger.log('AI 返回内容为空: ${_decodeBody(response)}');
        return AiChatResult.failure('AI 未返回有效内容，请重试', statusCode: 502);
      }

      // 记录本次问答（失败不影响返回结果）
      await _appendHistory([
        _buildRecord(studentId, studentName, classId, 'user', trimmed, '',
            requestTime, effectiveSessionId),
        _buildRecord(studentId, studentName, classId, 'assistant', reply, model,
            DateTime.now(), effectiveSessionId),
      ]);

      return AiChatResult.success(
        reply,
        model: model,
        createdAt: requestTime.toIso8601String(),
        sessionId: effectiveSessionId,
        remainingQuota: todayRemainingCount(studentId),
      );
    } on TimeoutException {
      AppLogger.log('AI 请求超时（${requestTimeout.inSeconds}s）');
      return AiChatResult.failure('AI 响应超时，请稍后重试', statusCode: 504);
    } catch (e) {
      AppLogger.log('AI 请求异常: $e');
      return AiChatResult.failure('AI 请求失败: $e', statusCode: 502);
    }
  }

  // ============ 流式对话 ============

  /// 流式提问：逐块产出上游增量内容（SSE 透传）
  ///
  /// 事件顺序：`meta` → `delta` × N → `done`；
  /// 出错时产出 `error` 并结束流。
  ///
  /// 配额在**发起时**即扣减（一发起就扣）；仅教师端配置类错误（401/402/404）
  /// 会退还配额，其余失败不退。
  Stream<AiStreamChunk> chatStream({
    required String studentId,
    required String studentName,
    required String classId,
    required String message,
    String sessionId = '',
  }) async* {
    // 前置校验
    final invalid = _validateRequest(studentId: studentId, message: message);
    if (invalid != null) {
      yield AiStreamChunk.error(invalid.error);
      return;
    }
    final trimmed = message.trim();

    // 配额：一发起就扣（原子检查 + 扣减）
    final quotaError = await _tryConsumeQuota(studentId);
    if (quotaError != null) {
      yield AiStreamChunk.error(quotaError);
      return;
    }

    // 会话：未指定则新建
    final effectiveSessionId = sessionId.trim().isEmpty
        ? '${DateTime.now().millisecondsSinceEpoch}_$studentId'
        : sessionId.trim();

    final messages = await _buildUpstreamMessages(
      studentId: studentId,
      message: trimmed,
      sessionId: effectiveSessionId,
    );

    final requestTime = DateTime.now();
    final replyBuffer = StringBuffer();
    http.StreamedResponse? streamed;

    try {
      // 用 send() 拿流式响应；post() 会把整个响应读完，无法流式
      final request = http.Request(
        'POST',
        Uri.parse('${_normalizedBaseUrl()}/chat/completions'),
      )
        ..headers['Content-Type'] = 'application/json'
        ..headers['Authorization'] = 'Bearer ${apiKey.trim()}'
        ..body = json.encode({
          'model': model,
          'messages': messages,
          'temperature': temperature,
          'max_tokens': maxTokens,
          'stream': true,
        });

      streamed = await _client.send(request).timeout(requestTimeout);
    } on TimeoutException {
      AppLogger.log('AI 流式建连超时（${requestTimeout.inSeconds}s）');
      yield AiStreamChunk.error('AI 响应超时，请稍后重试');
      return;
    } catch (e) {
      AppLogger.log('AI 流式建连异常: $e');
      yield AiStreamChunk.error('AI 请求失败: $e');
      return;
    }

    // 上游返回非 200：读完整 body 解析错误
    if (streamed.statusCode != 200) {
      String body = '';
      try {
        final bytes = await streamed.stream.toBytes();
        body = utf8.decode(bytes, allowMalformed: true);
      } catch (_) {}
      final error = _describeHttpError(streamed.statusCode, body);
      AppLogger.log('AI 流式请求失败(${streamed.statusCode}): $error');
      if (_isTeacherConfigError(streamed.statusCode)) {
        await _refundQuota(studentId);
      }
      yield AiStreamChunk.error(error);
      return;
    }

    // 下发 meta（含会话 ID、模型、扣减后的剩余次数）
    yield AiStreamChunk.meta(
      sessionId: effectiveSessionId,
      model: model,
      remainingQuota: todayRemainingCount(studentId),
    );

    var sawSseData = false;
    var streamFailed = false;

    try {
      // utf8.decoder 有状态，能正确处理跨 chunk 被切断的多字节汉字
      final lines = streamed.stream
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .timeout(const Duration(seconds: 60));

      await for (final line in lines) {
        final trimmedLine = line.trim();
        if (trimmedLine.isEmpty) continue;

        if (!trimmedLine.startsWith('data:')) {
          // 非 SSE 行（可能是上游直接返回的完整 JSON），先暂存
          if (!sawSseData && trimmedLine.startsWith('{')) {
            replyBuffer.write(trimmedLine);
          }
          continue;
        }

        sawSseData = true;
        final payload = trimmedLine.substring(5).trim();
        if (payload == '[DONE]') break;
        if (payload.isEmpty) continue;

        final delta = _extractStreamDelta(payload);
        if (delta == null) continue;
        if (delta.isEmpty) continue;

        replyBuffer.write(delta);
        yield AiStreamChunk.delta(delta);
      }
    } on TimeoutException {
      AppLogger.log('AI 流式读取超时（块间超过 60 秒）');
      streamFailed = true;
    } catch (e) {
      AppLogger.log('AI 流式读取异常: $e');
      streamFailed = true;
    }

    // 兼容非 SSE 上游：整个响应是一个 JSON，一次性解析并下发
    if (!sawSseData && replyBuffer.isNotEmpty) {
      final whole = _extractReply(replyBuffer.toString());
      if (whole.isNotEmpty) {
        replyBuffer
          ..clear()
          ..write(whole);
        yield AiStreamChunk.delta(whole);
      }
    }

    final fullReply = replyBuffer.toString();
    if (fullReply.isEmpty) {
      yield AiStreamChunk.error(streamFailed ? 'AI 响应中断，请重试' : 'AI 未返回有效内容，请重试');
      return;
    }

    // 落库：即使中途断流也保存已收到的内容，避免学生白费配额
    await _appendHistory([
      _buildRecord(studentId, studentName, classId, 'user', trimmed, '',
          requestTime, effectiveSessionId),
      _buildRecord(studentId, studentName, classId, 'assistant', fullReply,
          model, DateTime.now(), effectiveSessionId),
    ]);

    if (streamFailed) {
      AppLogger.log('AI 流式中断，已保存部分回答（${fullReply.length} 字）');
    }

    yield AiStreamChunk.done();
  }

  /// 从一条 SSE data 载荷中提取增量文本
  ///
  /// 返回 null 表示该块无需处理（如仅含 role 的首块）；返回空串表示无内容。
  String? _extractStreamDelta(String payload) {
    try {
      final data = json.decode(payload);
      if (data is! Map) return null;
      final choices = data['choices'];
      if (choices is! List || choices.isEmpty) return null;
      final first = choices.first;
      if (first is! Map) return null;
      final delta = first['delta'];
      if (delta is! Map) {
        // 部分服务商在流式里仍返回 message
        final message = first['message'];
        if (message is Map && message['content'] is String) {
          return message['content'] as String;
        }
        return null;
      }
      final content = delta['content'];
      if (content is String) return content;
      return '';
    } catch (e) {
      AppLogger.log('解析流式块失败: $e');
      return null;
    }
  }

  /// 测试连接（教师端「测试连接」按钮使用，不写入历史）
  Future<AiTestResult> testConnection() async {
    if (!hasApiKey) {
      return AiTestResult.failure('请先填写 API Key');
    }
    try {
      final response = await _client
          .post(
            Uri.parse('${_normalizedBaseUrl()}/chat/completions'),
            headers: {
              'Content-Type': 'application/json',
              'Authorization': 'Bearer ${apiKey.trim()}',
            },
            body: json.encode({
              'model': model,
              'messages': [
                {
                  'role': 'user',
                  'content': '请只回复两个字：成功',
                }
              ],
              'temperature': 0,
              'max_tokens': 16,
              'stream': false,
            }),
          )
          .timeout(testTimeout);

      if (response.statusCode != 200) {
        return AiTestResult.failure(
            _describeHttpError(response.statusCode, _decodeBody(response)));
      }
      final reply = _extractReply(_decodeBody(response));
      return AiTestResult.success(
          '连接成功，模型回复：${reply.isEmpty ? '(空)' : reply}');
    } on TimeoutException {
      return AiTestResult.failure('连接超时，请检查网络或 API 地址');
    } catch (e) {
      return AiTestResult.failure('连接失败: $e');
    }
  }

  // ============ 历史记录 ============

  /// 读取历史消息（按时间正序，供学生端恢复会话）
  ///
  /// [studentId] / [classId] / [sessionId] 为空表示不按该维度过滤。
  Future<List<Map<String, dynamic>>> loadHistory({
    String? studentId,
    String? classId,
    String? sessionId,
    int limit = 200,
  }) async {
    final records = await _readHistoryRecords();
    final filtered = records.where((r) {
      if (studentId != null &&
          studentId.isNotEmpty &&
          r['student_id']?.toString() != studentId) {
        return false;
      }
      if (classId != null &&
          classId.isNotEmpty &&
          r['class_id']?.toString() != classId) {
        return false;
      }
      if (sessionId != null &&
          sessionId.isNotEmpty &&
          r['session_id']?.toString() != sessionId) {
        return false;
      }
      return true;
    }).toList();

    if (limit <= 0 || filtered.length <= limit) return filtered;
    return filtered.sublist(filtered.length - limit);
  }

  /// 读取某学生的会话列表（按最近时间倒序）
  ///
  /// 每条：session_id / title（首条提问前 20 字）/ last_time / message_count
  /// 旧数据（无 session_id）归入 [legacySessionId]。
  Future<List<Map<String, dynamic>>> loadSessions(String studentId) async {
    if (studentId.trim().isEmpty) return const [];
    final records = await _readHistoryRecords();
    final mine = records
        .where((r) => r['student_id']?.toString() == studentId)
        .where((r) => (r['content']?.toString() ?? '').trim().isNotEmpty)
        .toList();

    // 按 session_id 分组（旧数据归入 legacy）
    final grouped = <String, List<Map<String, dynamic>>>{};
    for (final r in mine) {
      final sid = (r['session_id']?.toString() ?? '').trim();
      final key = sid.isEmpty ? legacySessionId : sid;
      grouped.putIfAbsent(key, () => <Map<String, dynamic>>[]).add(r);
    }

    final sessions = <Map<String, dynamic>>[];
    for (final entry in grouped.entries) {
      final list = entry.value
        ..sort((a, b) => (a['created_at']?.toString() ?? '')
            .compareTo(b['created_at']?.toString() ?? ''));
      // 标题取首条「用户提问」，没有则退化为首条内容
      final firstUser = list.firstWhere(
        (r) => r['role']?.toString() == 'user',
        orElse: () => list.first,
      );
      var title = (firstUser['content']?.toString() ?? '').trim();
      if (title.length > 20) title = '${title.substring(0, 20)}…';
      if (title.isEmpty) title = '未命名对话';

      sessions.add({
        'session_id': entry.key,
        'title': title,
        'last_time': list.last['created_at']?.toString() ?? '',
        'message_count': list.length,
      });
    }

    // 旧数据永远排在最后
    sessions.sort((a, b) {
      if (a['session_id'] == legacySessionId) return 1;
      if (b['session_id'] == legacySessionId) return -1;
      return (b['last_time']?.toString() ?? '')
          .compareTo(a['last_time']?.toString() ?? '');
    });
    return sessions;
  }

  /// 读取历史（按时间倒序，供教师端查看）
  Future<List<Map<String, dynamic>>> loadAllHistory({
    String? classId,
    String? studentId,
    int limit = 200,
  }) async {
    final records = await loadHistory(
      studentId: studentId,
      classId: classId,
      limit: limit,
    );
    return records.reversed.toList();
  }

  /// 清空历史记录（可按学生 / 班级过滤；都不传则清空全部）
  Future<bool> clearHistory({String? studentId, String? classId}) async {
    final hasStudent = studentId != null && studentId.isNotEmpty;
    final hasClass = classId != null && classId.isNotEmpty;

    return _withHistoryLock(() async {
      try {
        final removed = await _aiRepo.clearHistory(
          studentId: hasStudent ? studentId : null,
          classId: hasClass ? classId : null,
        );
        if (removed > 0) {
          AppLogger.log('已清空 AI 历史记录 $removed 条 '
              '(student=$studentId, class=$classId)');
        }
        return true;
      } catch (e) {
        AppLogger.log('清空 AI 历史失败: $e');
        return false;
      }
    });
  }

  /// 历史记录中出现过的班级（教师端筛选下拉使用）
  Future<List<String>> historyClassIds() async {
    final records = await _readHistoryRecords();
    final ids = <String>{};
    for (final r in records) {
      final id = r['class_id']?.toString() ?? '';
      if (id.isNotEmpty) ids.add(id);
    }
    final list = ids.toList()..sort();
    return list;
  }

  // ============ 统计（教师端「统计 → AI 助手」） ============
  /// 统计结果的时间范围标签（[days] = 0 表示全部）
  static String rangeLabel(int days) {
    if (days <= 0) return '全部';
    return '近 $days 天';
  }

  /// 自定义日期范围的展示标签（[end] 为开区间，展示时回退一天）
  static String formatRangeLabel({
    required int days,
    String? start,
    String? end,
  }) {
    final hasCustom =
        (start ?? '').trim().isNotEmpty && (end ?? '').trim().isNotEmpty;
    if (!hasCustom) return rangeLabel(days);
    final startLabel = _shortDate(start!);
    final endLabel = _shortDate(end!, endExclusive: true);
    return startLabel == endLabel ? startLabel : '$startLabel ~ $endLabel';
  }

  /// ISO 时间转 yyyy-MM-dd（[endExclusive] 为 true 时回退一天）
  static String _shortDate(String iso, {bool endExclusive = false}) {
    try {
      var dt = DateTime.parse(iso);
      if (endExclusive) dt = dt.subtract(const Duration(days: 1));
      return '${dt.year}-${dt.month.toString().padLeft(2, '0')}-'
          '${dt.day.toString().padLeft(2, '0')}';
    } catch (_) {
      return iso;
    }
  }

  /// 组装 AI 使用统计
  ///
  /// [days] 为 0 表示不限时间；[classId] 为空表示全部班级。
  /// 传入 [start] / [end]（ISO，左闭右开）时优先使用自定义日期范围，
  /// 与统计页顶部日期筛选保持一致。
  /// 返回结构与 `/api/ai/stats` 一致（含补零后的每日序列）。
  Future<Map<String, dynamic>> loadStatistics({
    String? classId,
    int days = 7,
    String? start,
    String? end,
  }) async {
    final normalizedClass = (classId ?? '').trim();
    final today = DateTime.now();
    final todayKey = _todayKey();

    final customStart = (start ?? '').trim();
    final customEnd = (end ?? '').trim();
    final hasCustom = customStart.isNotEmpty && customEnd.isNotEmpty;

    // 时间范围：[start, end) 左闭右开，直接用 ISO 字符串比较
    String? rangeStart;
    String? rangeEnd;
    if (hasCustom) {
      rangeStart = customStart;
      rangeEnd = customEnd;
    } else if (days > 0) {
      final from = DateTime(today.year, today.month, today.day)
          .subtract(Duration(days: days - 1));
      final to = DateTime(today.year, today.month, today.day)
          .add(const Duration(days: 1));
      rangeStart = from.toIso8601String();
      rangeEnd = to.toIso8601String();
    }
    final label = hasCustom
        ? formatRangeLabel(days: days, start: customStart, end: customEnd)
        : rangeLabel(days);

    final overviewRow = await _aiRepo.statsOverview(
      classId: normalizedClass,
      start: rangeStart,
      end: rangeEnd,
    );
    final dailyRows = await _aiRepo.statsDaily(
      classId: normalizedClass,
      start: rangeStart,
      end: rangeEnd,
    );
    final studentRows = await _aiRepo.statsByStudent(
      classId: normalizedClass,
      start: rangeStart,
      end: rangeEnd,
    );
    final modelRows = await _aiRepo.statsByModel(
      classId: normalizedClass,
      start: rangeStart,
      end: rangeEnd,
    );

    // 今日：提问数 / 活跃学生数（与时间范围无关，始终统计今天）
    final todayStart = DateTime(today.year, today.month, today.day)
        .toIso8601String();
    final todayEnd = DateTime(today.year, today.month, today.day)
        .add(const Duration(days: 1))
        .toIso8601String();
    final todayOverview = await _aiRepo.statsOverview(
      classId: normalizedClass,
      start: todayStart,
      end: todayEnd,
    );

    // 今日配额（students.ai_quota_day 只保留当天）
    final quotaMap = await _aiRepo.statsQuotaOfDay(
      todayKey,
      classId: normalizedClass,
    );

    // 班级人数：指定班级取该班人数，全部班级取总数
    int classStudentCount;
    try {
      final counts = await ClassRepository.instance.studentCounts();
      classStudentCount = normalizedClass.isEmpty
          ? counts.values.fold<int>(0, (sum, value) => sum + value)
          : counts[normalizedClass] ?? 0;
    } catch (e) {
      AppLogger.log('统计 AI 使用情况时读取班级人数失败: $e');
      classStudentCount = 0;
    }

    final questionCount = (overviewRow['question_count'] as int?) ?? 0;
    final studentCount = (overviewRow['student_count'] as int?) ?? 0;
    final sessionCount = (overviewRow['session_count'] as int?) ?? 0;
    final todayQuotaUsed =
        quotaMap.values.fold<int>(0, (sum, value) => sum + value);

    // 学生排行补上今日配额
    final students = studentRows.map((row) {
      final studentId = row['student_id']?.toString() ?? '';
      return <String, dynamic>{
        ...row,
        'today_used': quotaMap[studentId] ?? 0,
        'quota_limit': maxRequestsPerDay,
      };
    }).toList();

    return <String, dynamic>{
      'config': {
        'enabled': enabled,
        'has_api_key': hasApiKey,
        'model': model,
        'daily_limit': maxRequestsPerDay,
      },
      'range': {
        'days': days,
        'label': label,
        'start': rangeStart ?? '',
        'end': rangeEnd ?? '',
      },
      'overview': {
        ...overviewRow,
        'class_student_count': classStudentCount,
        'today_question_count':
            (todayOverview['question_count'] as int?) ?? 0,
        'today_student_count': (todayOverview['student_count'] as int?) ?? 0,
        'today_quota_used': todayQuotaUsed,
        // 今日配额总量 = 每人上限 × 班级人数（全部班级则为所有班级人数）
        'today_quota_limit': maxRequestsPerDay * classStudentCount,
        'avg_questions_per_student': studentCount > 0
            ? double.parse((questionCount / studentCount).toStringAsFixed(1))
            : 0.0,
        'avg_questions_per_session': sessionCount > 0
            ? double.parse((questionCount / sessionCount).toStringAsFixed(1))
            : 0.0,
      },
      'daily': hasCustom
          ? _fillDailyGapsBetween(dailyRows, start: rangeStart!, end: rangeEnd!)
          : _fillDailyGaps(dailyRows, days: days, today: today),
      'students': students,
      'models': modelRows,
    };
  }

  /// 补零每日序列：保证柱状图日期连续（近 N 天固定 N 个点）
  List<Map<String, dynamic>> _fillDailyGaps(
    List<Map<String, dynamic>> rows, {
    required int days,
    required DateTime today,
  }) {
    final byDate = <String, Map<String, dynamic>>{
      for (final row in rows) row['date']?.toString() ?? '': row,
    };

    if (days <= 0) return rows;

    final points = <Map<String, dynamic>>[];
    for (var offset = days - 1; offset >= 0; offset--) {
      final day = DateTime(today.year, today.month, today.day)
          .subtract(Duration(days: offset));
      final key = '${day.year}-${day.month.toString().padLeft(2, '0')}-'
          '${day.day.toString().padLeft(2, '0')}';
      points.add(byDate[key] ??
          <String, dynamic>{'date': key, 'questions': 0, 'students': 0});
    }
    return points;
  }

  /// 补零自定义日期范围（[start, end) 左闭右开）
  ///
  /// 范围超过 400 天时直接返回原始结果，避免生成巨量空柱子。
  List<Map<String, dynamic>> _fillDailyGapsBetween(
    List<Map<String, dynamic>> rows, {
    required String start,
    required String end,
  }) {
    DateTime from;
    DateTime to;
    try {
      from = DateTime.parse(start);
      to = DateTime.parse(end);
    } catch (_) {
      return rows;
    }

    final byDate = <String, Map<String, dynamic>>{
      for (final row in rows) row['date']?.toString() ?? '': row,
    };

    final points = <Map<String, dynamic>>[];
    var cursor = DateTime(from.year, from.month, from.day);
    final last = DateTime(to.year, to.month, to.day);
    while (cursor.isBefore(last)) {
      if (points.length >= 400) return rows;
      final key = '${cursor.year}-${cursor.month.toString().padLeft(2, '0')}-'
          '${cursor.day.toString().padLeft(2, '0')}';
      points.add(byDate[key] ??
          <String, dynamic>{'date': key, 'questions': 0, 'students': 0});
      cursor = cursor.add(const Duration(days: 1));
    }
    return points;
  }

  // ============ 内部实现 ============

  /// 安全解码上游响应体。
  ///
  /// 关键：`http` 包在 `Content-Type` 缺少 `charset` 时按 **latin1** 解码
  /// `response.body`，中文会变成乱码（如「ä½ å¥½」）。很多 OpenAI 兼容
  /// 中转服务只返回 `Content-Type: application/json`（无 charset），
  /// 因此这里统一用 `bodyBytes` + UTF-8 解码。
  String _decodeBody(http.Response response) {
    try {
      return utf8.decode(response.bodyBytes);
    } catch (_) {
      // 极端情况下（非 UTF-8 响应）回退到 http 包的默认解码
      return response.body;
    }
  }

  /// 规范化 API 地址：去掉末尾斜杠
  String _normalizedBaseUrl() {
    var url = baseUrl.trim();
    while (url.endsWith('/')) {
      url = url.substring(0, url.length - 1);
    }
    return url;
  }

  /// 取该学生当前会话最近 [limit] 条对话，组装成上游 messages 格式
  ///
  /// [sessionId] 非空时只取该会话的记录，实现「新建对话」的话题隔离。
  Future<List<Map<String, String>>> _recentMessages(
      String studentId, int limit, [String sessionId = '']) async {
    if (limit <= 0) return const [];
    final records = await _readHistoryRecords();
    final mine = records
        .where((r) => r['student_id']?.toString() == studentId)
        .where((r) =>
            sessionId.isEmpty || r['session_id']?.toString() == sessionId)
        .where((r) => r['role'] == 'user' || r['role'] == 'assistant')
        .where((r) => (r['content']?.toString() ?? '').trim().isNotEmpty)
        .toList();
    final start = mine.length > limit ? mine.length - limit : 0;
    return mine
        .sublist(start)
        .map((r) => {
              'role': r['role'].toString(),
              'content': r['content'].toString(),
            })
        .toList();
  }

  /// 构造一条历史记录
  Map<String, dynamic> _buildRecord(
    String studentId,
    String studentName,
    String classId,
    String role,
    String content,
    String model,
    DateTime createdAt,
    String sessionId,
  ) {
    // 时间戳 + 自增序号保证唯一：仅用时间戳在同一时钟刻度内会重复
    final stamp = createdAt.microsecondsSinceEpoch;
    final seq = _historyIdSeq++;
    return {
      'id': '${stamp}_${role}_${studentId}_$seq',
      'session_id': sessionId,
      'student_id': studentId,
      'student_name': studentName,
      'class_id': classId,
      'role': role,
      'content': content,
      'model': model,
      'created_at': createdAt.toIso8601String(),
    };
  }

  /// 追加历史记录（增量插入 + 按学生裁剪）
  ///
  /// 不再「读全表 → 删全表 → 写全表」：旧实现每次聊天都会清空所有学生的历史，
  /// 一旦重新插入失败（磁盘/锁/进程中断）历史会整体丢失，且性能随历史量线性下降。
  Future<bool> _appendHistory(List<Map<String, dynamic>> newRecords) async {
    if (newRecords.isEmpty) return true;
    return _withHistoryLock(() async {
      try {
        await _aiRepo.appendHistory(newRecords);
        final studentIds = newRecords
            .map((r) => r['student_id']?.toString() ?? '')
            .where((id) => id.isNotEmpty)
            .toSet();
        for (final id in studentIds) {
          await _aiRepo.pruneStudentHistory(id, maxHistoryPerStudent);
        }
        return true;
      } catch (e) {
        AppLogger.log('写入 AI 历史失败: $e');
        return false;
      }
    });
  }

  /// 读取全部历史记录（来自 SQLite）
  Future<List<Map<String, dynamic>>> _readHistoryRecords() async {
    try {
      return await _aiRepo.allHistory();
    } catch (e) {
      AppLogger.log('读取 AI 历史失败: $e');
      return [];
    }
  }


  /// 串行化历史文件的读改写，避免并发请求互相覆盖
  Future<T> _withHistoryLock<T>(Future<T> Function() action) async {
    final previous = _historyLock;
    final current = Completer<void>();
    _historyLock = current.future;
    if (previous != null) {
      await previous.catchError((_) {});
    }
    try {
      return await action();
    } finally {
      if (!current.isCompleted) current.complete();
      if (identical(_historyLock, current.future)) {
        _historyLock = null;
      }
    }
  }

  /// 从上游响应中提取回答正文
  String _extractReply(String body) {
    try {
      final data = json.decode(body);
      if (data is Map && data['choices'] is List) {
        final choices = data['choices'] as List;
        if (choices.isEmpty) return '';
        final first = choices.first;
        if (first is Map) {
          final message = first['message'];
          if (message is Map) {
            final content = message['content'];
            if (content is String) return content.trim();
          }
        }
      }
    } catch (e) {
      AppLogger.log('解析 AI 响应失败: $e');
    }
    return '';
  }

  /// 把上游 HTTP 错误翻译成学生/教师能看懂的话术
  String _describeHttpError(int statusCode, String body) {
    var detail = '';
    try {
      final data = json.decode(body);
      if (data is Map) {
        final error = data['error'];
        if (error is Map && error['message'] != null) {
          detail = error['message'].toString();
        } else if (data['message'] != null) {
          detail = data['message'].toString();
        }
      }
    } catch (_) {
      // 非 JSON 响应，忽略细节
    }
    final suffix = detail.isEmpty ? '' : '：$detail';

    switch (statusCode) {
      case 400:
        return 'AI 请求参数有误$suffix';
      case 401:
        return 'API Key 无效或已过期$suffix';
      case 402:
        return 'AI 账户余额不足$suffix';
      case 404:
        return 'API 地址或模型不存在$suffix';
      case 429:
        return 'AI 服务请求过于频繁，请稍后再试$suffix';
      default:
        if (statusCode >= 500) {
          return 'AI 服务暂不可用（HTTP $statusCode）$suffix';
        }
        return 'AI 请求失败（HTTP $statusCode）$suffix';
    }
  }
}

/// AI 提问结果
class AiChatResult {
  final bool success;
  final String reply;
  final String model;
  final String createdAt;
  final String error;
  final int statusCode;

  /// 本次问答所属会话 ID（新建会话时由服务端生成）
  final String sessionId;

  /// 本次成功后该学生今日剩余提问次数
  final int remainingQuota;

  const AiChatResult({
    required this.success,
    this.reply = '',
    this.model = '',
    this.createdAt = '',
    this.error = '',
    this.statusCode = 200,
    this.sessionId = '',
    this.remainingQuota = -1,
  });

  factory AiChatResult.success(
    String reply, {
    String model = '',
    String createdAt = '',
    String sessionId = '',
    int remainingQuota = -1,
  }) =>
      AiChatResult(
        success: true,
        reply: reply,
        model: model,
        createdAt: createdAt,
        sessionId: sessionId,
        remainingQuota: remainingQuota,
      );

  factory AiChatResult.failure(String error, {int statusCode = 500}) =>
      AiChatResult(success: false, error: error, statusCode: statusCode);
}

/// 流式事件的类型
enum AiStreamEventType {
  /// 流开始：携带会话 ID / 模型 / 剩余配额
  meta,

  /// 增量文本
  delta,

  /// 正常结束
  done,

  /// 出错
  error,
}

/// 一个流式事件（教师端内部 + SSE 传输格式）
class AiStreamChunk {
  final AiStreamEventType type;

  /// delta 时有效：本次增量文本
  final String content;

  /// meta 时有效：实际使用的会话 ID
  final String sessionId;

  /// meta 时有效：模型名
  final String model;

  /// meta 时有效：扣减后的今日剩余次数
  final int remainingQuota;

  /// error 时有效：可直接展示的错误话术
  final String error;

  const AiStreamChunk({
    required this.type,
    this.content = '',
    this.sessionId = '',
    this.model = '',
    this.remainingQuota = -1,
    this.error = '',
  });

  factory AiStreamChunk.meta({
    required String sessionId,
    required String model,
    required int remainingQuota,
  }) =>
      AiStreamChunk(
        type: AiStreamEventType.meta,
        sessionId: sessionId,
        model: model,
        remainingQuota: remainingQuota,
      );

  factory AiStreamChunk.delta(String content) =>
      AiStreamChunk(type: AiStreamEventType.delta, content: content);

  factory AiStreamChunk.done() => const AiStreamChunk(
        type: AiStreamEventType.done,
      );

  factory AiStreamChunk.error(String error) =>
      AiStreamChunk(type: AiStreamEventType.error, error: error);

  /// 转成 SSE 的 JSON 载荷
  Map<String, dynamic> toJson() {
    switch (type) {
      case AiStreamEventType.meta:
        return {
          'type': 'meta',
          'session_id': sessionId,
          'model': model,
          'remaining_quota': remainingQuota,
        };
      case AiStreamEventType.delta:
        return {'type': 'delta', 'content': content};
      case AiStreamEventType.done:
        return {'type': 'done'};
      case AiStreamEventType.error:
        return {'type': 'error', 'message': error};
    }
  }
}

/// AI 连接测试结果
class AiTestResult {
  final bool success;
  final String message;

  const AiTestResult({required this.success, required this.message});

  factory AiTestResult.success(String message) =>
      AiTestResult(success: true, message: message);

  factory AiTestResult.failure(String message) =>
      AiTestResult(success: false, message: message);
}
