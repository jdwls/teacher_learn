/// 操作题「挖空」相关的纯逻辑（教师端）
///
/// 学生端 `student/lib/utils/operation_hollow.dart` 是真正执行挖空的地方；
/// 教师端这里复刻同一套规则，只为了**出题时能预览**学生将看到的文件内容，
/// 以及校验「行号 / 字符区间 / 占位符」是否自洽。
///
/// 两边规则必须保持一致：
/// - 区间字符位置从 1 开始、闭区间；
/// - 同一行有多个空时按「起始字符倒序」替换，避免下标偏移；
/// - 结束字符超出行长时截到行尾；
/// - 占位符留空时按同一行出现顺序自动编号 ①②③…。
library;

/// 一个行内挖空区间。
class HollowRangeData {
  final int lineNumber;
  final int startChar;
  final int endChar;
  final String placeholder;

  const HollowRangeData({
    required this.lineNumber,
    this.startChar = 0,
    this.endChar = 0,
    this.placeholder = '',
  });

  /// 是否整行挖空（未指定字符区间）。
  bool get isWholeLine => startChar <= 0 || endChar <= 0;
}

/// 宽松解析整型字段（题库里可能写成字符串）。
int parseHollowInt(Object? value) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  return int.tryParse(value?.toString().trim() ?? '') ?? 0;
}

/// 把题库里的「文件路径」统一成「相对 操作题 目录」的键（正斜杠分隔）。
String operationFileKey(String rawPath) {
  if (rawPath.isEmpty) return '';
  var result = rawPath.replaceAll('\\', '/');
  const marker = '/操作题/';
  final idx = result.indexOf(marker);
  if (idx >= 0) {
    result = result.substring(idx + marker.length);
  } else if (result.startsWith('操作题/')) {
    result = result.substring('操作题/'.length);
  }
  while (result.startsWith('/')) {
    result = result.substring(1);
  }
  return result;
}

/// 把 1 开始的下标转成圆圈序号：1→①、2→② … 20→⑳；超界退回 `(n)`。
String circledNumber(int index) {
  const circled = <String>[
    '①', '②', '③', '④', '⑤', '⑥', '⑦', '⑧', '⑨', '⑩', //
    '⑪', '⑫', '⑬', '⑭', '⑮', '⑯', '⑰', '⑱', '⑲', '⑳',
  ];
  if (index >= 1 && index <= circled.length) return circled[index - 1];
  return '($index)';
}

/// 从检查行列表推导挖空区间（占位符留空时按同一行顺序自动编号）。
List<HollowRangeData> buildHollowRanges(
    List<Map<String, dynamic>> checkLines) {
  final ranges = <HollowRangeData>[];
  final perLineOrdinal = <int, int>{};
  for (final cl in checkLines) {
    final lineNumber = parseHollowInt(cl['行号'] ?? cl['lineNumber']);
    if (lineNumber <= 0) continue;
    final startChar = parseHollowInt(cl['起始字符'] ?? cl['startChar']);
    final endChar = parseHollowInt(cl['结束字符'] ?? cl['endChar']);
    var placeholder = (cl['占位符'] ?? cl['placeholder'])?.toString() ?? '';
    if (placeholder.isEmpty) {
      final ordinal = (perLineOrdinal[lineNumber] ?? 0) + 1;
      perLineOrdinal[lineNumber] = ordinal;
      placeholder = circledNumber(ordinal);
    }
    ranges.add(HollowRangeData(
      lineNumber: lineNumber,
      startChar: startChar,
      endChar: endChar,
      placeholder: placeholder,
    ));
  }
  return ranges;
}

/// 按 [ranges] 挖空 [content]，规则与学生端完全一致。
String hollowContent(String content, List<HollowRangeData> ranges) {
  if (content.isEmpty || ranges.isEmpty) return content;

  final lines = content.split('\n');
  var changed = false;

  final byLine = <int, List<HollowRangeData>>{};
  for (final range in ranges) {
    if (range.lineNumber <= 0 || range.lineNumber > lines.length) continue;
    byLine.putIfAbsent(range.lineNumber, () => []).add(range);
  }

  for (final entry in byLine.entries) {
    final index = entry.key - 1;
    final line = lines[index];
    final hasCr = line.endsWith('\r');
    var body = hasCr ? line.substring(0, line.length - 1) : line;
    if (body.isEmpty) continue;

    final lineRanges = entry.value;
    final whole = lineRanges.where((r) => r.isWholeLine).toList();
    if (whole.isNotEmpty) {
      final placeholder = whole.first.placeholder;
      if (body == placeholder) continue;
      body = placeholder;
      changed = true;
    } else {
      final parts = lineRanges
          .where((r) => r.startChar > 0 && r.endChar >= r.startChar)
          .toList()
        ..sort((a, b) => b.startChar.compareTo(a.startChar));

      for (final range in parts) {
        if (range.startChar > body.length) continue;
        final start = range.startChar - 1;
        final end = range.endChar > body.length ? body.length : range.endChar;
        if (end <= start) continue;
        final current = body.substring(start, end);
        if (current == range.placeholder) continue;
        body = body.replaceRange(start, end, range.placeholder);
        changed = true;
      }
    }

    lines[index] = hasCr ? '$body\r' : body;
  }

  return changed ? lines.join('\n') : content;
}

/// 取 [content] 的第 [lineNumber] 行正文（去掉行尾 `\r`），行号非法返回 null。
String? lineOf(String content, int lineNumber) {
  if (content.isEmpty || lineNumber <= 0) return null;
  final lines = content.split('\n');
  if (lineNumber > lines.length) return null;
  final line = lines[lineNumber - 1];
  return line.endsWith('\r') ? line.substring(0, line.length - 1) : line;
}

/// 把某一行按单个区间挖空后的样子（用于行内状态提示预览）。
///
/// 返回 `null` 表示该区间在本行上无效（越界 / 起止倒置）。
String? previewHollowedLine(
  String line,
  int startChar,
  int endChar,
  String placeholder,
) {
  if (startChar <= 0 || endChar < startChar) {
    return placeholder.isEmpty ? '' : placeholder;
  }
  if (startChar > line.length) return null;
  final start = startChar - 1;
  final end = endChar > line.length ? line.length : endChar;
  if (end <= start) return null;
  final mark = placeholder.isEmpty ? '' : placeholder;
  return line.replaceRange(start, end, mark);
}
