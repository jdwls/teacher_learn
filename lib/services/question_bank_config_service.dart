import '../utils/app_logger.dart';
import 'database/schema.dart';
import 'repositories/config_repository.dart';

/// 题库配置服务 - 管理题库选择的持久化
///
/// 原实现读写 information/manage/question_bank_config.json，且用
/// Directory.current 拼路径（打包后指向错误目录）。现改为 SQLite
/// config_kv 表的 question_bank_config 键。
class QuestionBankConfigService {
  static ConfigRepository get _repo => ConfigRepository.instance;

  /// 加载题库配置
  static Future<Map<String, dynamic>> loadConfig() async {
    try {
      final data = await _repo.read(DbSchema.configQuestionBank);
      if (data != null) return data;
    } catch (e) {
      AppLogger.log('加载题库配置失败: $e');
    }

    // 返回默认配置
    return {
      'selected_bank': null,
      'last_sync_time': null,
    };
  }

  /// 保存题库配置
  static Future<bool> saveConfig({
    String? selectedBank,
    String? lastSyncTime,
  }) async {
    try {
      final config = await loadConfig();
      if (selectedBank != null) {
        config['selected_bank'] = selectedBank;
      }
      if (lastSyncTime != null) {
        config['last_sync_time'] = lastSyncTime;
      }
      config['updated_at'] = DateTime.now().toIso8601String();

      final ok = await _repo.write(DbSchema.configQuestionBank, config);
      if (ok) AppLogger.log('题库配置已保存');
      return ok;
    } catch (e) {
      AppLogger.log('保存题库配置失败: $e');
      return false;
    }
  }

  /// 获取当前选中的题库
  static Future<String?> getSelectedBank() async {
    final config = await loadConfig();
    return config['selected_bank'] as String?;
  }

  /// 设置当前选中的题库
  static Future<bool> setSelectedBank(String bankName) async {
    return saveConfig(selectedBank: bankName);
  }
}
