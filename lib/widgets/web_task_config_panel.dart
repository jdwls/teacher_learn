import 'package:flutter/material.dart';

import '../services/http_server_service.dart';
import '../theme/app_theme.dart';

/// 网页任务配置面板（教师端「学生端控制 → 网页任务」Tab）
///
/// 全局只有一个任务，所有班级共用：学生端首页的「任务测试」按钮会打开
/// 这里配置的网页。配置项为标题 + 网址 + 是否启用。
class WebTaskConfigPanel extends StatefulWidget {
  const WebTaskConfigPanel({super.key});

  @override
  State<WebTaskConfigPanel> createState() => _WebTaskConfigPanelState();
}

class _WebTaskConfigPanelState extends State<WebTaskConfigPanel> {
  final HttpServerService _httpService = HttpServerService.instance;

  final TextEditingController _titleController = TextEditingController();
  final TextEditingController _urlController = TextEditingController();

  bool _enabled = true;
  bool _isSaving = false;

  @override
  void initState() {
    super.initState();
    _loadTask();
  }

  @override
  void dispose() {
    _titleController.dispose();
    _urlController.dispose();
    super.dispose();
  }

  /// 把已保存的任务回显到表单
  void _loadTask() {
    final task = _httpService.getWebTask();
    _titleController.text = task['title']?.toString() ?? '';
    _urlController.text = task['url']?.toString() ?? '';
    _enabled = task['enabled'] == true;
    if (!mounted) return;
    setState(() {});
  }

  Future<void> _save() async {
    final url = _urlController.text.trim();
    if (url.isEmpty) {
      _showSnack('请填写任务网址', isError: true);
      return;
    }
    if (HttpServerService.normalizeWebTaskUrl(url) == null) {
      _showSnack('网址格式不正确，只支持 http / https 网址', isError: true);
      return;
    }

    setState(() => _isSaving = true);
    final ok = await _httpService.setWebTask(
      title: _titleController.text.trim(),
      url: url,
      enabled: _enabled,
    );
    if (!mounted) return;
    setState(() => _isSaving = false);
    if (ok) {
      _loadTask();
      _showSnack('网页任务已保存');
    } else {
      _showSnack('保存失败，请检查网址是否正确', isError: true);
    }
  }

  Future<void> _clear() async {
    setState(() => _isSaving = true);
    final ok = await _httpService.setWebTask(
      title: '',
      url: '',
      enabled: false,
    );
    if (!mounted) return;
    setState(() => _isSaving = false);
    if (ok) {
      _loadTask();
      _showSnack('已清除网页任务');
    } else {
      _showSnack('清除失败', isError: true);
    }
  }

  void _showSnack(String message, {bool isError = false}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(message),
      backgroundColor: isError ? AppTheme.dangerRed : AppTheme.primaryBlue,
      duration: const Duration(seconds: 1),
    ));
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _buildHeader(),
        const SizedBox(height: 16),
        _buildEditorCard(),
      ],
    );
  }

  Widget _buildHeader() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const Text(
              '网页任务',
              style: TextStyle(
                fontSize: 18,
                fontWeight: FontWeight.w800,
                color: AppTheme.textPrimary,
              ),
            ),
            const SizedBox(width: 12),
            IconButton(
              tooltip: '重新载入已保存的任务',
              onPressed: () => setState(_loadTask),
              icon: const Icon(Icons.refresh, size: 18),
              color: AppTheme.textSecondary,
            ),
          ],
        ),
        const SizedBox(height: 6),
        Text(
          '为学生端的「任务测试」指定要打开的网页。'
          '学生端点击按钮后，会在内嵌浏览器中打开这里配置的网址。',
          style: TextStyle(
            fontSize: 13,
            color: AppTheme.textSecondary,
            height: 1.5,
          ),
        ),
      ],
    );
  }

  Widget _buildEditorCard() {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: AppTheme.cardWhite,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _buildTextField(
            label: '任务名称',
            hint: '例如：信息科技练习',
            controller: _titleController,
          ),
          const SizedBox(height: 14),
          _buildTextField(
            label: '任务网址',
            hint: '例如：https://www.example.com/exercise',
            controller: _urlController,
            keyboardType: TextInputType.url,
          ),
          const SizedBox(height: 14),
          Row(
            children: [
              Switch(
                value: _enabled,
                activeColor: AppTheme.primaryBlue,
                onChanged: (value) => setState(() => _enabled = value),
              ),
              const SizedBox(width: 8),
              Text(
                _enabled ? '已启用（学生端可见）' : '已停用（学生端不显示入口）',
                style: const TextStyle(
                  fontSize: 13,
                  color: AppTheme.textPrimary,
                ),
              ),
            ],
          ),
          const SizedBox(height: 18),
          Row(
            children: [
              ElevatedButton.icon(
                onPressed: _isSaving ? null : _save,
                style: AppTheme.primaryButtonStyle,
                icon: _isSaving
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: Colors.white,
                        ),
                      )
                    : const Icon(Icons.save_outlined, size: 18),
                label: const Text('保存'),
              ),
              const SizedBox(width: 12),
              OutlinedButton.icon(
                onPressed: _isSaving ? null : _clear,
                style: AppTheme.secondaryButtonStyle,
                icon: const Icon(Icons.delete_outline, size: 18),
                label: const Text('清除任务'),
              ),
            ],
          ),
          const SizedBox(height: 18),
          _buildCurrentTaskHint(),
        ],
      ),
    );
  }

  /// 底部提示：当前已保存的任务（方便确认保存结果）
  Widget _buildCurrentTaskHint() {
    final task = _httpService.getWebTask();
    final url = task['url']?.toString() ?? '';
    if (url.isEmpty) {
      return const Text(
        '当前未配置任务，学生端点击「任务测试」会提示联系老师。',
        style: TextStyle(fontSize: 13, color: AppTheme.textSecondary),
      );
    }
    final title = task['title']?.toString() ?? '';
    final enabled = task['enabled'] == true;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      decoration: BoxDecoration(
        color: AppTheme.backgroundMain,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title.isEmpty ? '(未命名任务)' : title,
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: AppTheme.textPrimary,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  url,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 12,
                    color: AppTheme.textSecondary,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 12),
          AppTheme.statusPill(
            enabled ? '已启用' : '已停用',
            enabled ? AppTheme.pillOnline : AppTheme.pillOffline,
            enabled ? AppTheme.pillOnlineText : AppTheme.pillOfflineText,
          ),
        ],
      ),
    );
  }

  Widget _buildTextField({
    required String label,
    required String hint,
    required TextEditingController controller,
    TextInputType? keyboardType,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: const TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w600,
            color: AppTheme.textPrimary,
          ),
        ),
        const SizedBox(height: 6),
        TextField(
          controller: controller,
          keyboardType: keyboardType,
          style: const TextStyle(fontSize: 14),
          decoration: InputDecoration(
            hintText: hint,
            isDense: true,
          ),
        ),
      ],
    );
  }
}
