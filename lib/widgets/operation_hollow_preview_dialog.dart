import 'package:flutter/material.dart';

import '../theme/app_theme.dart';
import '../utils/operation_hollow_utils.dart';

/// 挖空预览里的一个文件。
class OperationPreviewFile {
  final String fileName;

  /// 教师端保存的完整内容（学生看到答案之前的样子）。
  final String content;

  /// 从检查行推导出的挖空区间。
  final List<HollowRangeData> ranges;

  const OperationPreviewFile({
    required this.fileName,
    required this.content,
    required this.ranges,
  });
}

/// 预览学生打开文件后实际看到的内容（答案已被 ①②③ 顶替）。
Future<void> showOperationHollowPreviewDialog({
  required BuildContext context,
  required List<OperationPreviewFile> files,
}) {
  return showDialog<void>(
    context: context,
    builder: (_) => _OperationHollowPreviewDialog(files: files),
  );
}

class _OperationHollowPreviewDialog extends StatefulWidget {
  final List<OperationPreviewFile> files;

  const _OperationHollowPreviewDialog({required this.files});

  @override
  State<_OperationHollowPreviewDialog> createState() =>
      _OperationHollowPreviewDialogState();
}

class _OperationHollowPreviewDialogState
    extends State<_OperationHollowPreviewDialog> {
  int _index = 0;

  OperationPreviewFile get _file => widget.files[_index];

  @override
  Widget build(BuildContext context) {
    final file = _file;
    final hollowed = hollowContent(file.content, file.ranges);
    final originLines = file.content.split('\n');
    final hollowedLines = hollowed.split('\n');
    final changedCount = <int>{};
    for (var i = 0; i < originLines.length; i++) {
      final after = i < hollowedLines.length ? hollowedLines[i] : '';
      if (originLines[i] != after) changedCount.add(i);
    }

    return Dialog(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      child: Container(
        width: 1080,
        height: 660,
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.visibility_outlined,
                    color: AppTheme.primaryBlue),
                const SizedBox(width: 8),
                const Expanded(
                  child: Text(
                    '挖空预览',
                    style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
                  ),
                ),
                if (widget.files.length > 1)
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    decoration: BoxDecoration(
                      color: const Color(0xFFF8FAFC),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: const Color(0xFFE2E8F0)),
                    ),
                    child: DropdownButton<int>(
                      value: _index,
                      underline: const SizedBox.shrink(),
                      isDense: true,
                      items: List.generate(
                        widget.files.length,
                        (i) => DropdownMenuItem(
                          value: i,
                          child: Text(
                            widget.files[i].fileName,
                            style: const TextStyle(fontSize: 13),
                          ),
                        ),
                      ),
                      onChanged: (value) {
                        if (value == null) return;
                        setState(() => _index = value);
                      },
                    ),
                  ),
                const SizedBox(width: 12),
                IconButton(
                  onPressed: () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.close, size: 22),
                  tooltip: '关闭',
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              '左边是你在题库里保存的完整文件，右边是学生打开时看到的内容'
              '（答案被 ①②③ 顶替）。共 ${changedCount.length} 行会被挖空。',
              style: TextStyle(fontSize: 13, color: AppTheme.textSecondary),
            ),
            const SizedBox(height: 12),
            Expanded(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(
                    child: _buildPane(
                      title: '原文件（含答案）',
                      lines: originLines,
                      highlightLines: changedCount,
                      highlightColor: AppTheme.warningOrange,
                      lineColor: AppTheme.textSecondary,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: _buildPane(
                      title: '学生看到的文件',
                      lines: hollowedLines,
                      highlightLines: changedCount,
                      highlightColor: AppTheme.successGreen,
                      lineColor: AppTheme.textPrimary,
                    ),
                  ),
                ],
              ),
            ),
            if (file.ranges.isEmpty) ...[
              const SizedBox(height: 8),
              Text(
                '这个文件没有配置检查行，学生看到的就是原文件。',
                style: TextStyle(fontSize: 12, color: AppTheme.dangerRed),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildPane({
    required String title,
    required List<String> lines,
    required Set<int> highlightLines,
    required Color highlightColor,
    required Color lineColor,
  }) {
    return Container(
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: const Color(0xFFE2E8F0)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            decoration: const BoxDecoration(
              color: Color(0xFFF8FAFC),
              borderRadius: BorderRadius.vertical(top: Radius.circular(10)),
            ),
            child: Text(
              title,
              style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700),
            ),
          ),
          Expanded(
            child: SingleChildScrollView(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: List.generate(lines.length, (i) {
                  final changed = highlightLines.contains(i);
                  final body = lines[i].endsWith('\r')
                      ? lines[i].substring(0, lines[i].length - 1)
                      : lines[i];
                  return Container(
                    color: changed ? highlightColor.withAlpha(20) : null,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 2,
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        SizedBox(
                          width: 34,
                          child: Text(
                            '${i + 1}',
                            textAlign: TextAlign.right,
                            style: TextStyle(
                              fontFamily: 'Consolas',
                              fontSize: 12,
                              color: AppTheme.textSecondary.withAlpha(160),
                            ),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            body.isEmpty ? ' ' : body,
                            style: TextStyle(
                              fontFamily: 'Consolas',
                              fontSize: 13,
                              height: 1.45,
                              color: changed ? highlightColor : lineColor,
                            ),
                          ),
                        ),
                      ],
                    ),
                  );
                }),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
