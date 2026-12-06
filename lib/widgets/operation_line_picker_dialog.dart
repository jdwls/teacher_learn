import 'package:flutter/material.dart';

import '../theme/app_theme.dart';

/// 「读取」按钮弹出的选段结果。
class OperationLineSelection {
  /// 起始字符（从 1 开始，闭区间）；0 表示整行检查。
  final int startChar;

  /// 结束字符（从 1 开始，闭区间）；0 表示整行检查。
  final int endChar;

  /// 选中/整行的文本（行尾空白已去掉，与旧行为一致）。
  final String text;

  const OperationLineSelection({
    required this.startChar,
    required this.endChar,
    required this.text,
  });

  /// 是否配置了行内区间。
  bool get isRange => startChar > 0 && endChar >= startChar;
}

/// 在弹出的对话框里用鼠标划选「这一行要检查哪一段」。
///
/// 返回值：
/// - `null`：用户取消；
/// - [OperationLineSelection] 且 `isRange == false`：整行检查（起止字符留空）；
/// - [OperationLineSelection] 且 `isRange == true`：行内区间检查。
Future<OperationLineSelection?> showOperationLinePickerDialog({
  required BuildContext context,
  required int lineNumber,
  required String lineContent,
  int initialStart = 0,
  int initialEnd = 0,
}) {
  return showDialog<OperationLineSelection>(
    context: context,
    builder: (ctx) => _OperationLinePickerDialog(
      lineNumber: lineNumber,
      lineContent: lineContent,
      initialStart: initialStart,
      initialEnd: initialEnd,
    ),
  );
}

class _OperationLinePickerDialog extends StatefulWidget {
  final int lineNumber;
  final String lineContent;
  final int initialStart;
  final int initialEnd;

  const _OperationLinePickerDialog({
    required this.lineNumber,
    required this.lineContent,
    required this.initialStart,
    required this.initialEnd,
  });

  @override
  State<_OperationLinePickerDialog> createState() =>
      _OperationLinePickerDialogState();
}

class _OperationLinePickerDialogState
    extends State<_OperationLinePickerDialog> {
  late final TextEditingController _lineController;
  final TextEditingController _startController = TextEditingController();
  final TextEditingController _endController = TextEditingController();
  bool _syncing = false;

  /// 当前是否处于「整行」模式（起止字符留空）。
  bool _wholeLine = true;

  @override
  void initState() {
    super.initState();
    _lineController = TextEditingController(text: widget.lineContent);
    final hasInitial = widget.initialStart > 0 &&
        widget.initialEnd >= widget.initialStart &&
        widget.initialStart <= widget.lineContent.length;
    if (hasInitial) {
      _wholeLine = false;
      _startController.text = widget.initialStart.toString();
      _endController.text = widget.initialEnd.toString();
      _applySelectionToLine(widget.initialStart, widget.initialEnd);
    }
    _lineController.addListener(_onLineSelectionChanged);
  }

  @override
  void dispose() {
    _lineController.removeListener(_onLineSelectionChanged);
    _lineController.dispose();
    _startController.dispose();
    _endController.dispose();
    super.dispose();
  }

  /// 把起止字符反映到上面的只读文本框（高亮选中）。
  void _applySelectionToLine(int start, int end) {
    if (start <= 0 || end < start || start > _lineController.text.length) {
      return;
    }
    final safeEnd = end > _lineController.text.length
        ? _lineController.text.length
        : end;
    _syncing = true;
    _lineController.selection = TextSelection(
      baseOffset: start - 1,
      extentOffset: safeEnd,
    );
    _syncing = false;
  }

  /// 用户用鼠标在只读文本框里划选时，回填起止字符。
  void _onLineSelectionChanged() {
    if (_syncing) return;
    final selection = _lineController.selection;
    if (!selection.isValid || selection.isCollapsed) {
      if (!_wholeLine) {
        setState(() {
          _wholeLine = true;
          _startController.clear();
          _endController.clear();
        });
      }
      return;
    }
    final start = selection.start + 1;
    final end = selection.end;
    setState(() {
      _wholeLine = false;
      _startController.text = start.toString();
      _endController.text = end.toString();
    });
  }

  void _setWholeLine() {
    setState(() {
      _wholeLine = true;
      _startController.clear();
      _endController.clear();
      _syncing = true;
      _lineController.selection = const TextSelection.collapsed(offset: 0);
      _syncing = false;
    });
  }

  /// 手动改数字后同步高亮。
  ///
  /// 注意：只有「两个框都空」才回到整行模式；填了但不合法时保持区间模式，
  /// 由 [_currentSelection] 返回 null 把「确定」按钮置灰，而不是静默退回整行。
  void _onNumberFieldChanged() {
    final startText = _startController.text.trim();
    final endText = _endController.text.trim();
    final bothEmpty = startText.isEmpty && endText.isEmpty;
    setState(() {
      _wholeLine = bothEmpty;
    });
    if (!bothEmpty) {
      _applySelectionToLine(
        int.tryParse(startText) ?? 0,
        int.tryParse(endText) ?? 0,
      );
    }
  }

  /// 归一化后的选区；`null` 表示输入不合法。
  ({int start, int end, String text})? get _currentSelection {
    if (_wholeLine) {
      return (
        start: 0,
        end: 0,
        text: widget.lineContent.trimRight(),
      );
    }
    final start = int.tryParse(_startController.text.trim()) ?? 0;
    final end = int.tryParse(_endController.text.trim()) ?? 0;
    if (start <= 0 || end < start || start > widget.lineContent.length) {
      return null;
    }
    final safeEnd =
        end > widget.lineContent.length ? widget.lineContent.length : end;
    return (
      start: start,
      end: safeEnd,
      text: widget.lineContent.substring(start - 1, safeEnd),
    );
  }

  String get _summary {
    final selection = _currentSelection;
    if (selection == null) {
      return '起止字符需要满足 1 ≤ 起 ≤ 止 ≤ ${widget.lineContent.length}';
    }
    if (selection.start == 0) {
      return '整行检查：共 ${widget.lineContent.length} 个字符';
    }
    return '第 ${selection.start} ~ ${selection.end} 个字符'
        '（共 ${selection.text.length} 个字符）：${selection.text}';
  }

  @override
  Widget build(BuildContext context) {
    final selection = _currentSelection;
    final valid = selection != null;
    // 闭包里无法做空值提升，先把值取出来
    final selectionStart = selection?.start ?? 0;
    final selectionEnd = selection?.end ?? 0;
    final selectionText = selection?.text ?? '';

    return Dialog(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      child: Container(
        width: 760,
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.text_fields, color: AppTheme.primaryBlue),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '选择检查内容（第 ${widget.lineNumber} 行）',
                    style: const TextStyle(
                      fontSize: 18,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                IconButton(
                  onPressed: () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.close, size: 22),
                  tooltip: '取消',
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              '用鼠标在下面这一行里划选要检查的那一段；不划选则按整行检查。',
              style: TextStyle(fontSize: 13, color: AppTheme.textSecondary),
            ),
            const SizedBox(height: 12),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
              decoration: BoxDecoration(
                color: const Color(0xFFF8FAFC),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: const Color(0xFFE2E8F0)),
              ),
              child: TextField(
                controller: _lineController,
                readOnly: true,
                maxLines: null,
                enableInteractiveSelection: true,
                style: const TextStyle(
                  fontFamily: 'Consolas',
                  fontSize: 15,
                  height: 1.5,
                ),
                decoration: const InputDecoration(
                  border: InputBorder.none,
                  hintText: '（这一行是空的）',
                ),
              ),
            ),
            const SizedBox(height: 14),
            Row(
              children: [
                SizedBox(
                  width: 76,
                  child: TextField(
                    controller: _startController,
                    keyboardType: TextInputType.number,
                    textAlign: TextAlign.center,
                    style: const TextStyle(fontSize: 14),
                    onChanged: (_) => _onNumberFieldChanged(),
                    decoration: _numberDecoration('起'),
                  ),
                ),
                const SizedBox(width: 8),
                const Text('~', style: TextStyle(fontSize: 16)),
                const SizedBox(width: 8),
                SizedBox(
                  width: 76,
                  child: TextField(
                    controller: _endController,
                    keyboardType: TextInputType.number,
                    textAlign: TextAlign.center,
                    style: const TextStyle(fontSize: 14),
                    onChanged: (_) => _onNumberFieldChanged(),
                    decoration: _numberDecoration('止'),
                  ),
                ),
                const SizedBox(width: 12),
                TextButton.icon(
                  onPressed: _setWholeLine,
                  icon: const Icon(Icons.clear_all, size: 16),
                  label: const Text('整行', style: TextStyle(fontSize: 13)),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '共 ${widget.lineContent.length} 个字符',
                    style: TextStyle(
                      fontSize: 12,
                      color: AppTheme.textSecondary,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              decoration: BoxDecoration(
                color: valid
                    ? const Color(0xFFEFF6FF)
                    : const Color(0xFFFEF2F2),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Text(
                _summary,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: valid ? AppTheme.primaryBlue : AppTheme.dangerRed,
                ),
              ),
            ),
            const SizedBox(height: 18),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton(
                  onPressed: () => Navigator.of(context).pop(),
                  child: const Text('取消'),
                ),
                const SizedBox(width: 8),
                ElevatedButton(
                  onPressed: !valid
                      ? null
                      : () => Navigator.of(context).pop(
                            OperationLineSelection(
                              startChar: selectionStart,
                              endChar: selectionEnd,
                              text: selectionText,
                            ),
                          ),
                  style: AppTheme.primaryButtonStyle,
                  child: const Text('确定'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  InputDecoration _numberDecoration(String hint) {
    return InputDecoration(
      hintText: hint,
      hintStyle: const TextStyle(fontSize: 13),
      contentPadding: const EdgeInsets.symmetric(horizontal: 6, vertical: 10),
      filled: true,
      fillColor: Colors.white,
      border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(8),
        borderSide: const BorderSide(color: AppTheme.borderMain),
      ),
    );
  }
}
