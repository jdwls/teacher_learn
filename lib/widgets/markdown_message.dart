import 'package:flutter/material.dart';
import 'package:flutter_markdown/flutter_markdown.dart';

import '../theme/app_theme.dart';

/// AI 回复的 Markdown 渲染组件（教师端）
///
/// 与 `student/lib/widgets/markdown_message.dart` 保持一致：
/// AI 以 Markdown 输出，教师端「学生详情 → AI 对话」同样按 Markdown 排版，
/// 便于老师阅读标题、列表与代码块。
class MarkdownMessage extends StatelessWidget {
  const MarkdownMessage({
    super.key,
    required this.data,
    this.textStyle,
    this.selectable = true,
    this.showCursor = false,
  });

  /// Markdown 原文
  final String data;

  /// 正文样式（默认 12.5px / 行高 1.5 / 主题主文字色）
  final TextStyle? textStyle;

  /// 是否允许选中复制
  final bool selectable;

  /// 流式输出时是否在末尾追加光标（教师端目前无流式，保留以便复用）
  final bool showCursor;

  /// 流式光标字符（方块）
  static const String cursorChar = '▌';

  @override
  Widget build(BuildContext context) {
    final base = textStyle ??
        const TextStyle(
          fontSize: 12.5,
          height: 1.5,
          color: AppTheme.textPrimary,
        );
    final source = showCursor ? '$data$cursorChar' : data;

    return MarkdownBody(
      data: source,
      selectable: selectable,
      styleSheet: _buildStyleSheet(context, base),
    );
  }

  /// 在主题默认样式上覆盖弹窗内的排版细节
  MarkdownStyleSheet _buildStyleSheet(BuildContext context, TextStyle base) {
    final themeSheet = MarkdownStyleSheet.fromTheme(Theme.of(context));
    final codeStyle = base.copyWith(
      fontFamily: 'Consolas',
      fontFamilyFallback: const <String>['Courier New', 'monospace'],
      fontSize: (base.fontSize ?? 12.5) - 1,
      height: 1.45,
      color: const Color(0xFF0F172A),
      backgroundColor: const Color(0xFFF1F5F9),
    );

    return themeSheet.copyWith(
      p: base,
      a: base.copyWith(
        color: AppTheme.primaryBlue,
        decoration: TextDecoration.underline,
      ),
      em: base.copyWith(fontStyle: FontStyle.italic),
      strong: base.copyWith(fontWeight: FontWeight.w700),
      del: base.copyWith(decoration: TextDecoration.lineThrough),
      code: codeStyle,
      h1: base.copyWith(
          fontSize: 17, height: 1.35, fontWeight: FontWeight.w700),
      h2: base.copyWith(
          fontSize: 15.5, height: 1.35, fontWeight: FontWeight.w700),
      h3: base.copyWith(
          fontSize: 14, height: 1.4, fontWeight: FontWeight.w700),
      h4: base.copyWith(
          fontSize: 13, height: 1.4, fontWeight: FontWeight.w600),
      h5: base.copyWith(
          fontSize: 12.5, height: 1.4, fontWeight: FontWeight.w600),
      h6: base.copyWith(
          fontSize: 12.5, height: 1.4, fontWeight: FontWeight.w600),
      blockSpacing: 7,
      listIndent: 18,
      listBullet: base,
      blockquote: base.copyWith(color: AppTheme.textSecondary),
      blockquotePadding: const EdgeInsets.fromLTRB(9, 5, 7, 5),
      blockquoteDecoration: const BoxDecoration(
        color: Color(0xFFF8FAFC),
        border: Border(left: BorderSide(color: Color(0xFFCBD5E1), width: 3)),
      ),
      codeblockPadding: const EdgeInsets.all(9),
      codeblockDecoration: BoxDecoration(
        color: const Color(0xFFF8FAFC),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: const Color(0xFFE2E8F0)),
      ),
      horizontalRuleDecoration: const BoxDecoration(
        border: Border(top: BorderSide(color: Color(0xFFE2E8F0))),
      ),
      tableHead: base.copyWith(fontWeight: FontWeight.w700),
      tableBody: base,
      tableBorder: TableBorder.all(color: const Color(0xFFE2E8F0)),
      tableCellsPadding: const EdgeInsets.symmetric(horizontal: 7, vertical: 4),
      tableColumnWidth: const FlexColumnWidth(),
    );
  }
}
