import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../models/ai_statistics_model.dart';
import '../providers/ai_statistics_provider.dart';
import '../theme/app_theme.dart';
import 'student_detail_dialog.dart';

/// 教师端「统计 → AI 助手」Tab
///
/// 班级与日期筛选复用统计页顶部控件（与课堂小测 / 中文打字 / 英文打字一致），
/// 本 Tab 只负责展示 AI 提问的聚合数据：概览 / 趋势 / 学生排行 / 模型分布。
/// 数据全部来自 `ai_history`（教师端 SQLite）。
class AiStatisticsTab extends StatefulWidget {
  const AiStatisticsTab({super.key, this.classId, this.dateRange});

  /// 与统计页共享的班级筛选（null / 空表示尚未选择）
  final String? classId;

  /// 与统计页共享的日期筛选（null 表示全部日期）
  final DateTimeRange? dateRange;

  @override
  State<AiStatisticsTab> createState() => _AiStatisticsTabState();
}

class _AiStatisticsTabState extends State<AiStatisticsTab> {
  bool _loadScheduled = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_loadScheduled) return;
    _loadScheduled = true;
    _scheduleLoad();
  }

  @override
  void didUpdateWidget(covariant AiStatisticsTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.classId != widget.classId ||
        oldWidget.dateRange != widget.dateRange) {
      _scheduleLoad();
    }
  }

  /// 延迟到下一帧再请求，避免在 build 阶段触发 Provider 通知
  void _scheduleLoad() {
    final classId = widget.classId;
    if (classId == null || classId.isEmpty) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      context.read<AiStatisticsProvider>().load(
            classId: widget.classId,
            dateRange: widget.dateRange,
          );
    });
  }

  @override
  Widget build(BuildContext context) {
    final classId = widget.classId;
    if (classId == null || classId.isEmpty) {
      return const Center(
        child: Text(
          '请先选择一个班级',
          style: TextStyle(fontSize: 14, color: AppTheme.textSecondary),
        ),
      );
    }

    final provider = context.watch<AiStatisticsProvider>();
    final stats = provider.stats;
    final firstLoading = provider.isLoading && stats.overview.isEmpty;

    if (provider.error != null) {
      return _buildErrorState(provider);
    }
    if (firstLoading) {
      return const Center(child: CircularProgressIndicator());
    }
    return _buildContent(provider);
  }

  /// AI 开关状态徽标
  Widget _buildAiStatusBadge(AiStatsConfig config) {
    final Color color;
    final String text;
    if (!config.enabled) {
      color = AppTheme.textSecondary;
      text = 'AI 助手未开启';
    } else if (!config.hasApiKey) {
      color = AppTheme.warningOrange;
      text = '未配置 API Key';
    } else {
      color = AppTheme.successGreen;
      text = config.model.isEmpty ? 'AI 助手运行中' : 'AI 助手运行中 · ${config.model}';
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
      decoration: BoxDecoration(
        color: color.withAlpha(20),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: color.withAlpha(70)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.smart_toy_outlined, size: 15, color: color),
          const SizedBox(width: 6),
          Text(text,
              style: TextStyle(
                  fontSize: 13, fontWeight: FontWeight.w700, color: color)),
        ],
      ),
    );
  }

  // ==================== 内容区 ====================

  /// 加载失败：展示错误信息 + 重试
  Widget _buildErrorState(AiStatisticsProvider provider) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.error_outline, size: 44, color: AppTheme.dangerRed),
          const SizedBox(height: 12),
          Text(provider.error ?? '加载失败',
              textAlign: TextAlign.center,
              style:
                  const TextStyle(fontSize: 14, color: AppTheme.textSecondary)),
          const SizedBox(height: 16),
          ElevatedButton.icon(
            onPressed: provider.refresh,
            icon: const Icon(Icons.refresh, size: 18),
            label: const Text('重试'),
          ),
        ],
      ),
    );
  }

  /// 内容区顶部：当前筛选范围 + AI 状态徽标
  Widget _buildHeader(AiStats stats) {
    return Row(
      children: [
        Text(stats.rangeLabel,
            style: const TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: AppTheme.textSecondary)),
        const Spacer(),
        _buildAiStatusBadge(stats.config),
      ],
    );
  }

  Widget _buildContent(AiStatisticsProvider provider) {
    final stats = provider.stats;
    if (stats.overview.isEmpty && stats.students.isEmpty) {
      return _buildEmptyState(stats.config);
    }

    return SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _buildHeader(stats),
          const SizedBox(height: 16),
          if (!stats.config.isAvailable) ...[
            _buildConfigWarning(stats.config),
            const SizedBox(height: 16),
          ],
          _buildOverviewCards(stats),
          const SizedBox(height: 20),
          _buildStudentTable(stats),
        ],
      ),
    );
  }

  /// AI 未开启 / 未配置 Key 时的提示条（历史统计仍可查看）
  Widget _buildConfigWarning(AiStatsConfig config) {
    final message = !config.enabled
        ? 'AI 助手当前已关闭，学生无法提问；下方为历史使用统计。'
        : 'AI 助手已开启但未配置 API Key，学生暂时无法提问；下方为历史使用统计。';
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      decoration: BoxDecoration(
        color: AppTheme.warningOrange.withAlpha(20),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: AppTheme.warningOrange.withAlpha(70)),
      ),
      child: Row(
        children: [
          const Icon(Icons.info_outline,
              size: 18, color: AppTheme.warningOrange),
          const SizedBox(width: 8),
          Expanded(
            child: Text(message,
                style: const TextStyle(
                    fontSize: 13, color: AppTheme.textPrimary)),
          ),
        ],
      ),
    );
  }

  Widget _buildEmptyState(AiStatsConfig config) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.insights_outlined,
                size: 56, color: AppTheme.primaryBlue.withAlpha(120)),
            const SizedBox(height: 16),
            const Text('暂无 AI 使用记录',
                style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                    color: AppTheme.textPrimary)),
            const SizedBox(height: 8),
            Text(
              config.isAvailable
                  ? '学生提问后会在这里看到提问次数、活跃学生与使用排行。'
                  : 'AI 助手尚未开启，开启后学生的提问会统计到这里。',
              textAlign: TextAlign.center,
              style: const TextStyle(
                  fontSize: 13, color: AppTheme.textSecondary),
            ),
          ],
        ),
      ),
    );
  }

  // ==================== 概览卡片 ====================

  Widget _buildOverviewCards(AiStats stats) {
    final overview = stats.overview;
    final cards = <Widget>[
      _buildStatCard('提问总数', '${overview.questionCount}', Icons.forum_outlined,
          AppTheme.primaryBlue),
      _buildStatCard(
          '提问学生',
          overview.classStudentCount > 0
              ? '${overview.studentCount}/${overview.classStudentCount}'
              : '${overview.studentCount}',
          Icons.people_outline,
          AppTheme.successGreen),
      _buildStatCard('会话数', '${overview.sessionCount}',
          Icons.chat_bubble_outline, AppTheme.purpleAccent),
      _buildStatCard('今日提问', '${overview.todayQuestionCount}',
          Icons.today_outlined, AppTheme.warningOrange,
          subtitle: '活跃学生 ${overview.todayStudentCount} 人'),
    ];

    // 四张卡片等宽等高（Row + Expanded + 统一高度）
    return Row(
      children: [
        for (var i = 0; i < cards.length; i++) ...[
          if (i > 0) const SizedBox(width: 12),
          Expanded(child: SizedBox(height: 160, child: cards[i])),
        ],
      ],
    );
  }

  Widget _buildStatCard(String label, String value, IconData icon, Color color,
      {String? subtitle}) {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(12),
        boxShadow: [
          BoxShadow(
              color: Colors.black.withAlpha(8),
              blurRadius: 8,
              offset: const Offset(0, 2)),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
                color: color.withAlpha(20),
                borderRadius: BorderRadius.circular(8)),
            child: Icon(icon, color: color, size: 22),
          ),
          const SizedBox(height: 12),
          Text(value,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                  fontSize: 24, fontWeight: FontWeight.w800, color: color)),
          const SizedBox(height: 4),
          Text(label,
              style: const TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                  color: AppTheme.textSecondary)),
          const Spacer(),
          const SizedBox(height: 2),
          Text(subtitle ?? '',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                  fontSize: 11, color: AppTheme.textSecondary)),
        ],
      ),
    );
  }

  /// 统一的分区卡片外壳
  Widget _buildSectionCard({
    required String title,
    required String subtitle,
    required IconData icon,
    required Widget child,
  }) {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(12),
        boxShadow: [
          BoxShadow(
              color: Colors.black.withAlpha(8),
              blurRadius: 8,
              offset: const Offset(0, 2)),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 18, color: AppTheme.primaryBlue),
              const SizedBox(width: 6),
              Text(title,
                  style: const TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                      color: AppTheme.textPrimary)),
              const SizedBox(width: 8),
              Expanded(
                child: Text(subtitle,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                        fontSize: 12, color: AppTheme.textSecondary)),
              ),
            ],
          ),
          const SizedBox(height: 14),
          child,
        ],
      ),
    );
  }

  // ==================== 学生排行 ====================

  Widget _buildStudentTable(AiStats stats) {
    final students = stats.students;
    if (students.isEmpty) return const SizedBox.shrink();

    return _buildSectionCard(
      title: '学生使用排行',
      subtitle: '共 ${students.length} 名学生 · 点击查看对话',
      icon: Icons.leaderboard_outlined,
      child: Column(
        children: [
          _buildStudentTableHeader(),
          ...students.asMap().entries.map(
                (entry) => _buildStudentRow(entry.key + 1, entry.value),
              ),
        ],
      ),
    );
  }

  Widget _buildStudentTableHeader() {
    const style = TextStyle(
        fontSize: 12,
        fontWeight: FontWeight.w700,
        color: AppTheme.textSecondary);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
      decoration: const BoxDecoration(
        color: Color(0xFFF8FAFC),
        borderRadius: BorderRadius.vertical(top: Radius.circular(6)),
      ),
      child: const Row(
        children: [
          SizedBox(width: 40, child: Text('排名', style: style)),
          Expanded(flex: 3, child: Text('学生', style: style)),
          Expanded(
              flex: 2,
              child: Text('提问次数',
                  textAlign: TextAlign.center, style: style)),
          Expanded(
              flex: 2,
              child: Text('会话数', textAlign: TextAlign.center, style: style)),
          Expanded(
              flex: 3,
              child: Text('最近提问',
                  textAlign: TextAlign.center, style: style)),
        ],
      ),
    );
  }

  Widget _buildStudentRow(int rank, AiStudentUsage usage) {
    final rankColor = rank == 1
        ? const Color(0xFFF59E0B)
        : rank == 2
            ? const Color(0xFF94A3B8)
            : rank == 3
                ? const Color(0xFFB45309)
                : AppTheme.textSecondary;

    return InkWell(
      onTap: () => _openStudentDetail(usage),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
        decoration: const BoxDecoration(
          border: Border(bottom: BorderSide(color: Color(0xFFF1F5F9))),
        ),
        child: Row(
          children: [
            SizedBox(
              width: 40,
              child: Text('$rank',
                  style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w800,
                      color: rankColor)),
            ),
            Expanded(
              flex: 3,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(usage.displayName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: AppTheme.textPrimary)),
                  if (usage.classId.isNotEmpty)
                    Text(usage.classId,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                            fontSize: 11, color: AppTheme.textSecondary)),
                ],
              ),
            ),
            Expanded(
              flex: 2,
              child: Text('${usage.questions}',
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                      color: AppTheme.primaryBlue)),
            ),
            Expanded(
              flex: 2,
              child: Text('${usage.sessions}',
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                      fontSize: 13, color: AppTheme.textPrimary)),
            ),

            Expanded(
              flex: 3,
              child: Text(_formatTime(usage.lastAt),
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                      fontSize: 12, color: AppTheme.textSecondary)),
            ),
          ],
        ),
      ),
    );
  }

  void _openStudentDetail(AiStudentUsage usage) {
    if (usage.studentId.isEmpty) return;
    StudentDetailDialog.show(
      context,
      studentId: usage.studentId,
      studentName: usage.displayName,
    );
  }

  /// 时间展示：当天显示 HH:mm，其余显示 MM/DD HH:mm
  String _formatTime(String isoTime) {
    if (isoTime.isEmpty) return '-';
    try {
      final dt = DateTime.parse(isoTime);
      final now = DateTime.now();
      final sameDay =
          dt.year == now.year && dt.month == now.month && dt.day == now.day;
      final hh = dt.hour.toString().padLeft(2, '0');
      final mm = dt.minute.toString().padLeft(2, '0');
      if (sameDay) return '$hh:$mm';
      return '${dt.month}/${dt.day} $hh:$mm';
    } catch (_) {
      return isoTime;
    }
  }

}

