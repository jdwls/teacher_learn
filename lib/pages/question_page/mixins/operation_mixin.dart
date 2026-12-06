import 'dart:convert';
import 'dart:io';
import '../../../utils/app_logger.dart';
import 'package:path/path.dart' as p;
import 'package:flutter/material.dart';
import '../../../theme/app_theme.dart';
import '../../../services/file_picker_service.dart';
import '../../../utils/app_path.dart';
import '../../../models/question_models.dart';
import '../controllers.dart';
import '../../../utils/operation_hollow_utils.dart';
import '../../../widgets/operation_hollow_preview_dialog.dart';
import '../../../widgets/operation_line_picker_dialog.dart';

/// Mixin providing all operation question logic for the QuestionsPage
mixin OperationQuestionMixin on State {
  // ========== Operation Question State ==========
  // These fields must be declared in the host state class:
  //   List<OperationQuestion> _operationQuestions;
  //   TextEditingController _operationQuestionController;
  //   TextEditingController _operationScoreController;
  //   int? _editingOperationIndex;
  //   List<OperationFileController> _operationFileControllers;
  //   List<OperationAnswerController> _operationAnswerControllers;
  //   int _operationFileCount;
  //   int _operationAnswerCount;
  //   String? _selectedOperationFileName;
  //   String? _selectedBank;

  // ========== Stub Methods ==========

  Future<bool> saveQuestionsToFile() async {
    // This will be implemented in the host state class
    return true;
  }

  // ========== File Helper Methods ==========

  /// 截断文件名显示（超过7个字显示省略号）
  String truncateFileName(String fileName) {
    if (fileName.length > 7) {
      return '${fileName.substring(0, 7)}...';
    }
    return fileName;
  }

  /// 生成挖空后的初始文件内容
  String generateHollowedContent(String originalContent, List<int> linesToHollow) {
    final lines = originalContent.split('\n');
    final sortedLines = linesToHollow.toList()..sort((a, b) => b.compareTo(a));
    for (final lineNum in sortedLines) {
      final index = lineNum - 1;
      if (index >= 0 && index < lines.length) {
        lines[index] = '';
      }
    }
    return lines.join('\n');
  }

  /// 获取可用的初始文件名列表
  List<String> getAvailableFileNames() {
    final self = this as dynamic;
    final controllers = self.operationFileControllers as List<OperationFileController>;
    final fileCount = self.operationFileCount as int;

    final fileNames = <String>[];
    for (int i = 0; i < fileCount; i++) {
      if (i < controllers.length) {
        final fileName = controllers[i].fileNameController.text;
        if (fileName.isNotEmpty) {
          fileNames.add(fileName);
        }
      }
    }
    return fileNames;
  }

  // ========== File Picking Methods ==========

  Future<void> pickOperationFile(int index) async {
    try {
      final result = await FilePickerService.pickSingleFile();
      if (result == null) return;

      final self = this as dynamic;
      final controllers = self.operationFileControllers as List<OperationFileController>;

      while (controllers.length <= index) {
        controllers.add(OperationFileController());
      }
      final ctrl = controllers[index];

      setState(() {
        ctrl.sourceFilePath = result.filePath;
        ctrl.fileNameController.text = result.fileName;
        ctrl.contentController.text = result.content;
        self.selectedOperationFileName = result.fileName;
      });

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('已选择文件: ${result.fileName}'),
            backgroundColor: AppTheme.successGreen,
            duration: const Duration(seconds: 1),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('选择文件失败: $e'),
            backgroundColor: Colors.red,
          ),
        );
      }
    }
  }

  void clearOperationFile(int index) {
    final self = this as dynamic;
    final controllers = self.operationFileControllers as List<OperationFileController>;
    if (index < controllers.length) {
      final ctrl = controllers[index];
      setState(() {
        ctrl.sourceFilePath = null;
        ctrl.fileNameController.clear();
        ctrl.contentController.clear();
      });
    }
  }

  Future<void> pickBottomOperationFile() async {
    try {
      final result = await FilePickerService.pickAndCacheFile();
      if (result == null) return;

      final self = this as dynamic;
      final controllers = self.operationFileControllers as List<OperationFileController>;

      while (controllers.isEmpty) {
        controllers.add(OperationFileController());
      }

      controllers[0].sourceFilePath = result.filePath;
      controllers[0].cachePath = result.cachePath;
      controllers[0].fileNameController.text = result.fileName;
      controllers[0].contentController.text = result.content;

      setState(() {
        self.operationFileCount = 1;
        self.selectedOperationFileName = result.fileName;
      });

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('已选择文件: ${truncateFileName(result.fileName)}'),
            backgroundColor: AppTheme.successGreen,
            duration: const Duration(seconds: 1),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('选择文件失败: $e'),
            backgroundColor: Colors.red,
          ),
        );
      }
    }
  }

  Future<void> pickAnswerFile(int answerIndex) async {
    try {
      final result = await FilePickerService.pickSingleFile();
      if (result == null) return;

      final self = this as dynamic;
      final controllers = self.operationFileControllers as List<OperationFileController>;
      final fileCount = self.operationFileCount as int;

      while (controllers.length <= fileCount) {
        controllers.add(OperationFileController());
      }

      if (answerIndex < 0 ||
          answerIndex >=
              (self.operationAnswerControllers as List<OperationAnswerController>).length) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('答案索引超出范围')),
          );
        }
        return;
      }
      final newIndex = fileCount;
      controllers[newIndex].sourceFilePath = result.filePath;
      controllers[newIndex].fileNameController.text = result.fileName;
      controllers[newIndex].contentController.text = result.content;

      setState(() {
        self.operationFileCount = newIndex + 1;
        final answerControllers =
            self.operationAnswerControllers as List<OperationAnswerController>;
        answerControllers[answerIndex].targetPathController.text = result.fileName;
      });

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('已选择文件: ${truncateFileName(result.fileName)}'),
            backgroundColor: AppTheme.successGreen,
            duration: const Duration(seconds: 1),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('选择文件失败: $e'),
            backgroundColor: Colors.red,
          ),
        );
      }
    }
  }

  /// 把检查行 Map 里可能存在的行内区间 / 占位符回填到控制器。
  static void _applyRangeToController(
      OperationLineCheckController lineCtrl, Map cl) {
    final start = cl['起始字符'] ?? cl['startChar'];
    final end = cl['结束字符'] ?? cl['endChar'];
    final placeholder = cl['占位符'] ?? cl['placeholder'];
    lineCtrl.startCharController.text = start?.toString() ?? '';
    lineCtrl.endCharController.text = end?.toString() ?? '';
    lineCtrl.placeholderController.text = placeholder?.toString() ?? '';
  }

  /// 读取指定行，并弹出选段对话框让教师划选要检查的那一段。
  ///
  /// 选中一段 → 自动回填「起始字符 / 结束字符 / 期望内容」；
  /// 不划选    → 整行检查（起止字符留空，与旧行为一致）。
  Future<void> readLineFromInitialFile(int answerIndex, int lineCheckIndex) async {
    final self = this as dynamic;
    final answerControllers =
        self.operationAnswerControllers as List<OperationAnswerController>;

    if (answerIndex >= answerControllers.length) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('答案索引超出范围'),
          backgroundColor: Colors.red,
        ),
      );
      return;
    }
    final answerCtrl = answerControllers[answerIndex];

    if (lineCheckIndex >= answerCtrl.lineCheckControllers.length) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('检查行索引超出范围'),
          backgroundColor: Colors.red,
        ),
      );
      return;
    }
    final lineCheckCtrl = answerCtrl.lineCheckControllers[lineCheckIndex];
    final lineNumber =
        int.tryParse(lineCheckCtrl.lineNumberController.text.trim());
    final selectedFileName = self.selectedOperationFileName as String?;

    if (selectedFileName == null || selectedFileName.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('请先点击底部"选择文件"按钮选择文件'),
          backgroundColor: Colors.orange,
        ),
      );
      return;
    }

    if (lineNumber == null || lineNumber < 1) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('请输入有效的行号'),
          backgroundColor: Colors.orange,
        ),
      );
      return;
    }

    String? fileContent;
    String? matchedFilePath;
    final controllers =
        self.operationFileControllers as List<OperationFileController>;
    final fileCount = self.operationFileCount as int;

    for (int i = 0; i < fileCount; i++) {
      if (i < controllers.length) {
        final ctrl = controllers[i];
        if (ctrl.fileNameController.text == selectedFileName) {
          fileContent = ctrl.contentController.text;
          final editingIndex = self.editingOperationIndex as int?;
          final selectedBank = self.selectedBank as String?;
          final questionId = editingIndex != null
              ? '题目${editingIndex + 1}'
              : '题目${(self.operationQuestions as List).length + 1}';
          matchedFilePath =
              '题库/$selectedBank/操作题/$questionId/${ctrl.fileNameController.text}';
          break;
        }
      }
    }

    if (fileContent == null || fileContent.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('未找到文件内容: ${truncateFileName(selectedFileName)}'),
          backgroundColor: Colors.red,
        ),
      );
      return;
    }

    final lines = fileContent.split('\n');
    if (lineNumber > lines.length) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('行号超出范围，文件共 ${lines.length} 行'),
          backgroundColor: Colors.orange,
        ),
      );
      return;
    }

    // 先绑定文件路径：学生端靠它定位文件，未绑定会在保存时被丢弃
    if (matchedFilePath != null) {
      lineCheckCtrl.filePathController.text = matchedFilePath;
    }

    // 去掉行尾 \r：与学生端 split('\n') 取行的字符计数保持一致
    final rawLine = lines[lineNumber - 1];
    final lineText = rawLine.endsWith('\r')
        ? rawLine.substring(0, rawLine.length - 1)
        : rawLine;

    final initialStart =
        int.tryParse(lineCheckCtrl.startCharController.text.trim()) ?? 0;
    final initialEnd =
        int.tryParse(lineCheckCtrl.endCharController.text.trim()) ?? 0;

    if (!mounted) return;
    final selection = await showOperationLinePickerDialog(
      context: context,
      lineNumber: lineNumber,
      lineContent: lineText,
      initialStart: initialStart,
      initialEnd: initialEnd,
    );
    if (selection == null || !mounted) return;

    setState(() {
      lineCheckCtrl.expectedContentController.text = selection.text;
      lineCheckCtrl.startCharController.text =
          selection.isRange ? selection.startChar.toString() : '';
      lineCheckCtrl.endCharController.text =
          selection.isRange ? selection.endChar.toString() : '';
    });

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          selection.isRange
              ? '已读取第 $lineNumber 行 第 ${selection.startChar}~${selection.endChar} 个字符'
              : '已读取第 $lineNumber 行（整行检查）',
        ),
        backgroundColor: AppTheme.successGreen,
        duration: const Duration(seconds: 1),
      ),
    );
  }

  /// 复制一个检查项（同一文件、同一行、同样的区间与分值），期望内容留空。
  ///
  /// 用于在同一行 / 同一文件上快速添加第二个空。
  void duplicateOperationAnswer(int index) {
    final self = this as dynamic;
    final answerControllers =
        self.operationAnswerControllers as List<OperationAnswerController>;
    if (index < 0 || index >= answerControllers.length) return;
    final source = answerControllers[index];
    if (source.lineCheckControllers.isEmpty) return;
    final sourceLine = source.lineCheckControllers.first;

    setState(() {
      self.operationAnswerCount = (self.operationAnswerCount as int) + 1;
      final newIndex = (self.operationAnswerCount as int) - 1;
      final created = OperationAnswerController();
      created.lineCheckControllers.add(OperationLineCheckController());
      final target = created.lineCheckControllers.first;
      target.lineNumberController.text = sourceLine.lineNumberController.text;
      target.filePathController.text = sourceLine.filePathController.text;
      target.startCharController.text = sourceLine.startCharController.text;
      target.endCharController.text = sourceLine.endCharController.text;
      target.scoreController.text = sourceLine.scoreController.text;
      // 占位符与期望内容留空：同一行的下一个空由系统按顺序自动编号 ②③
      while (answerControllers.length <= newIndex) {
        answerControllers.add(OperationAnswerController());
      }
      answerControllers[newIndex] = created;
    });
  }

  /// 按「文件路径」找到教师端已选文件的完整内容（用于区间校验与挖空预览）。
  String? operationFileContentFor(String filePath) {
    if (filePath.isEmpty) return null;
    final self = this as dynamic;
    final controllers =
        self.operationFileControllers as List<OperationFileController>;
    final fileCount = self.operationFileCount as int;
    final base = p.basename(filePath.trim());
    if (base.isEmpty) return null;
    for (int i = 0; i < fileCount && i < controllers.length; i++) {
      final name = controllers[i].fileNameController.text.trim();
      if (name.isEmpty) continue;
      if (name == base) {
        final content = controllers[i].contentController.text;
        // 空内容说明这个文件还没被读取过（老题库里只存了文件名与行号），
        // 此时无法预检行号，交给调用方按「未知」处理，不要误报越界。
        return content.trim().isEmpty ? null : content;
      }
    }
    return null;
  }

  /// 从磁盘读取操作题初始文件内容（老题库的 JSON 里没有 `内容` 字段）。
  String? readOperationFileContentFromDisk(String filePath) {
    final trimmed = filePath.trim();
    if (trimmed.isEmpty) return null;
    final candidates = <String>[
      p.join(AppPath.projectRoot, trimmed),
      p.join(File(Platform.resolvedExecutable).parent.path, trimmed),
    ];
    for (final candidate in candidates) {
      try {
        final file = File(candidate);
        if (!file.existsSync()) continue;
        return const Utf8Decoder(allowMalformed: true)
            .convert(file.readAsBytesSync());
      } catch (e) {
        AppLogger.log('读取操作题文件失败($candidate): $e');
      }
    }
    return null;
  }

  /// 检查项当前配置的状态提示（实时校验，出题阶段就能发现填错）。
  ({String text, Color color}) operationAnswerStatus(
      OperationLineCheckController lineCtrl) {
    final filePath = lineCtrl.filePathController.text.trim();
    if (filePath.isEmpty) {
      return (
        text: '未绑定文件：点「读取」选择文件与行号后会自动绑定',
        color: AppTheme.warningOrange,
      );
    }
    final lineNumber =
        int.tryParse(lineCtrl.lineNumberController.text.trim()) ?? 0;
    if (lineNumber < 1) {
      return (text: '请填写行号（从 1 开始）', color: AppTheme.dangerRed);
    }

    final expected = lineCtrl.expectedContentController.text.trimRight();
    if (expected.trim().isEmpty) {
      return (
        text: '期望内容为空：学生端只会检查文件是否存在，不再判对错',
        color: AppTheme.dangerRed,
      );
    }

    final start = int.tryParse(lineCtrl.startCharController.text.trim()) ?? 0;
    final end = int.tryParse(lineCtrl.endCharController.text.trim()) ?? 0;
    final hasStart = start > 0;
    final hasEnd = end > 0;
    if (hasStart != hasEnd) {
      return (
        text: '起止字符要成对填写：都留空＝整行检查，都填＝行内区间检查',
        color: AppTheme.dangerRed,
      );
    }

    final content = operationFileContentFor(filePath);
    final lineText = content == null ? null : lineOf(content, lineNumber);
    if (content != null && lineText == null) {
      return (
        text: '第 $lineNumber 行超出文件行数，判分永远不通过',
        color: AppTheme.dangerRed,
      );
    }

    if (!hasStart) {
      final preview = lineText == null ? '' : '（原文：$lineText）';
      return (
        text: '整行检查：学生看到「①」，需整行重写$preview',
        color: AppTheme.successGreen,
      );
    }

    if (end < start) {
      return (text: '结束字符不能小于起始字符', color: AppTheme.dangerRed);
    }

    final rangeLength = end - start + 1;
    if (lineText == null) {
      return (
        text: '第 $lineNumber 行 [$start-$end]（未找到文件内容，无法校验区间）',
        color: AppTheme.warningOrange,
      );
    }
    if (start > lineText.length) {
      return (
        text: '起始字符 $start 超出该行长度（该行共 ${lineText.length} 个字符）',
        color: AppTheme.dangerRed,
      );
    }

    final safeEnd = end > lineText.length ? lineText.length : end;
    final origin = lineText.substring(start - 1, safeEnd);
    final preview = previewHollowedLine(lineText, start, end, '①') ?? origin;
    final ok = expected.length == rangeLength;
    final note = ok
        ? ''
        : '  ⚠ 答案 ${expected.length} 字 ≠ 区间 $rangeLength 字，学生填完位置会错位';
    return (
      text: '第 $lineNumber 行 [$start-$end] 原文「$origin」→ 学生看到 $preview$note',
      color: ok ? AppTheme.successGreen : AppTheme.warningOrange,
    );
  }

  /// 打开挖空预览：按当前所有检查项生成学生将看到的文件内容。
  Future<void> previewOperationHollow() async {
    final self = this as dynamic;
    final controllers =
        self.operationFileControllers as List<OperationFileController>;
    final fileCount = self.operationFileCount as int;
    final answerControllers =
        self.operationAnswerControllers as List<OperationAnswerController>;

    // 与保存时同样的分组：文件路径 -> 检查行
    final fileCheckLines = <String, List<Map<String, dynamic>>>{};
    for (final answerCtrl in answerControllers) {
      for (final lineCtrl in answerCtrl.lineCheckControllers) {
        final filePath = lineCtrl.filePathController.text.trim();
        final lineNumber =
            int.tryParse(lineCtrl.lineNumberController.text.trim());
        if (filePath.isEmpty || lineNumber == null || lineNumber < 1) continue;
        final startChar =
            int.tryParse(lineCtrl.startCharController.text.trim()) ?? 0;
        final endChar =
            int.tryParse(lineCtrl.endCharController.text.trim()) ?? 0;
        final checkLine = <String, dynamic>{
          '行号': lineNumber,
          '内容': lineCtrl.expectedContentController.text.trim(),
          '分值': int.tryParse(lineCtrl.scoreController.text.trim()) ?? 5,
        };
        if (startChar > 0 && endChar >= startChar) {
          checkLine['起始字符'] = startChar;
          checkLine['结束字符'] = endChar;
        }
        final placeholder = lineCtrl.placeholderController.text;
        if (placeholder.isNotEmpty) checkLine['占位符'] = placeholder;
        fileCheckLines.putIfAbsent(filePath, () => []).add(checkLine);
      }
    }

    final files = <OperationPreviewFile>[];
    for (int i = 0; i < fileCount && i < controllers.length; i++) {
      final name = controllers[i].fileNameController.text.trim();
      if (name.isEmpty) continue;
      final ranges = <HollowRangeData>[];
      for (final entry in fileCheckLines.entries) {
        if (p.basename(entry.key) != name) continue;
        ranges.addAll(buildHollowRanges(entry.value));
      }
      files.add(OperationPreviewFile(
        fileName: name,
        content: controllers[i].contentController.text,
        ranges: ranges,
      ));
    }

    if (files.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('请先选择操作题的初始文件'),
          backgroundColor: Colors.orange,
        ),
      );
      return;
    }
    if (!mounted) return;
    await showOperationHollowPreviewDialog(context: context, files: files);
  }

  // ========== List Management Methods ==========

  void addOperationFile() {
    final self = this as dynamic;
    final controllers = self.operationFileControllers as List<OperationFileController>;
    setState(() {
      self.operationFileCount++;
      final newIndex = (self.operationFileCount as int) - 1;
      while (controllers.length <= newIndex) {
        controllers.add(OperationFileController());
      }
    });
  }

  void removeOperationFile(int index) {
    final self = this as dynamic;
    final fileCount = self.operationFileCount as int;
    if (fileCount > 1) {
      setState(() {
        self.operationFileCount--;
        final controllers = self.operationFileControllers as List<OperationFileController>;
        if (index < controllers.length) {
          controllers[index].dispose();
          controllers.removeAt(index);
        }
      });
    }
  }

  void addOperationAnswer() {
    final self = this as dynamic;
    setState(() {
      self.operationAnswerCount++;
      final index = (self.operationAnswerCount as int) - 1;
      final answerControllers = self.operationAnswerControllers as List<OperationAnswerController>;
      while (answerControllers.length <= index) {
        answerControllers.add(OperationAnswerController());
      }
      if (answerControllers[index].lineCheckControllers.isEmpty) {
        answerControllers[index].lineCheckControllers.add(OperationLineCheckController());
      }
    });
  }

  void removeOperationAnswer(int index) {
    final self = this as dynamic;
    final answerCount = self.operationAnswerCount as int;
    if (answerCount > 1) {
      setState(() {
        self.operationAnswerCount--;
        final answerControllers =
            self.operationAnswerControllers as List<OperationAnswerController>;
        if (index < answerControllers.length) {
          answerControllers[index].dispose();
          answerControllers.removeAt(index);
        }
      });
    }
  }

  // ========== Save/Load/Delete Methods ==========

  Future<void> saveOperationQuestion() async {
    final self = this as dynamic;
    final questionController = self.operationQuestionController as TextEditingController;
    final selectedBank = self.selectedBank as String?;
    final editingIndex = self.editingOperationIndex as int?;
    final operationQuestions = self.operationQuestions as List<OperationQuestion>;
    final answerCount = self.operationAnswerCount as int;
    final answerControllers = self.operationAnswerControllers as List<OperationAnswerController>;

    if (questionController.text.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('请输入题目描述'),
          backgroundColor: Colors.orange,
        ),
      );
      return;
    }

    if (selectedBank == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('请先选择题库'),
          backgroundColor: Colors.orange,
        ),
      );
      return;
    }

    // 构建初始文件：按文件路径分组，同文件的多行检查合并到检查行列表
    final initialFiles = <OperationFile>[];
    final controllers = self.operationFileControllers as List<OperationFileController>;

    // 先从 fileControllers 获取完整文件内容（按文件名索引）
    final fileContentByFileName = <String, String>{};
    final fileCount = self.operationFileCount as int;
    for (int i = 0; i < fileCount; i++) {
      final fileName = i < controllers.length ? controllers[i].fileNameController.text.trim() : '';
      if (fileName.isNotEmpty) {
        fileContentByFileName[fileName] =
            i < controllers.length ? controllers[i].contentController.text : '';
      }
    }

    // 按文件路径分组：key=文件路径, value=检查行列表
    final fileCheckLines = <String, List<Map<String, dynamic>>>{};
    final filePaths = <String, String>{}; // 文件路径 -> 文件名

    var skippedCount = 0;
    var rangeMismatchCount = 0;

    for (int i = 0; i < answerCount; i++) {
      if (i < answerControllers.length) {
        final ctrl = answerControllers[i];
        // 从 lineCheckControllers 中获取文件路径和检查行信息
        for (int j = 0; j < ctrl.lineCheckControllers.length; j++) {
          final lineCtrl = ctrl.lineCheckControllers[j];
          final filePath = lineCtrl.filePathController.text.trim();
          final lineNumber = int.tryParse(lineCtrl.lineNumberController.text);
          final expectedContent = lineCtrl.expectedContentController.text.trim();
          final lineScore = int.tryParse(lineCtrl.scoreController.text) ?? 5;
          // 行内区间（留空则 0，表示整行检查）；占位符留空则自动 ①②③
          final startChar =
              int.tryParse(lineCtrl.startCharController.text.trim()) ?? 0;
          final endChar =
              int.tryParse(lineCtrl.endCharController.text.trim()) ?? 0;
          final placeholder = lineCtrl.placeholderController.text;

          if (filePath.isEmpty || lineNumber == null || lineNumber < 1) {
            skippedCount++;
            continue;
          }
          if (startChar > 0 &&
              endChar >= startChar &&
              expectedContent.length != endChar - startChar + 1) {
            rangeMismatchCount++;
          }

          if (!fileCheckLines.containsKey(filePath)) {
            fileCheckLines[filePath] = [];
            filePaths[filePath] = filePath.split('/').last;
          }
          final checkLine = <String, dynamic>{
            '行号': lineNumber,
            '内容': expectedContent,
            '分值': lineScore,
          };
          // 只有配了区间才写这两个键，避免给旧题库塞无用字段
          if (startChar > 0 && endChar >= startChar) {
            checkLine['起始字符'] = startChar;
            checkLine['结束字符'] = endChar;
          }
          if (placeholder.isNotEmpty) {
            checkLine['占位符'] = placeholder;
          }
          fileCheckLines[filePath]!.add(checkLine);
        }
      }
    }

    // 从 filePaths 构建 OperationFile 对象
    for (final entry in fileCheckLines.entries) {
      final filePath = entry.key;
      final checkLines = entry.value;
      final fileName = filePaths[filePath]!;
      final totalFileScore = checkLines.fold<int>(0, (sum, cl) => sum + (cl['分值'] as int));

      initialFiles.add(OperationFile(
        fileName: fileName,
        filePath: filePath,
        checkLines: checkLines,
        score: totalFileScore,
        content: fileContentByFileName[fileName] ?? '',
      ));
    }

    if (skippedCount > 0) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('有 $skippedCount 个检查项因「未绑定文件」或「行号无效」被跳过'),
          backgroundColor: Colors.orange,
        ),
      );
    }
    if (rangeMismatchCount > 0) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
              '有 $rangeMismatchCount 个区间检查项答案长度与区间不一致，学生可能判分失败'),
          backgroundColor: Colors.orange,
        ),
      );
    }

    if (initialFiles.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('请至少添加一个有效的检查项（文件路径、行号和期望内容）'),
          backgroundColor: Colors.orange,
        ),
      );
      return;
    }

    // 计算总分（所有检查项分值之和）
    final totalScore = initialFiles.fold<int>(0, (sum, f) => sum + f.score);

    final operationQuestion = OperationQuestion(
      questionText: questionController.text,
      score: totalScore > 0 ? totalScore : 10,
      initialFiles: initialFiles,
    );

    // P1：先验证所有文件能否成功写入
    final questionId =
        editingIndex != null ? '题目${editingIndex + 1}' : '题目${operationQuestions.length}';
    final safeBank = selectedBank.replaceAll(RegExp(r'[<>:"/\\|?*]'), '_');
    final safeQuestionId = questionId.replaceAll(RegExp(r'[<>:"/\\|?*]'), '_');

    // 验证文件写入（逐文件 tmp + rename 原子写入，避免半截文件）
    bool fileSaveSuccess = true;
    for (final file in initialFiles) {
      if (file.fileName.isNotEmpty) {
        try {
          final safeFileName = p.basename(file.fileName);
          final targetDir =
              Directory(p.join(AppPath.projectRoot, '题库', safeBank, '操作题', safeQuestionId));
          if (!targetDir.existsSync()) {
            targetDir.createSync(recursive: true);
          }
          final targetFile = File(p.join(targetDir.path, safeFileName));
          final sourceContent = fileContentByFileName[file.fileName];
          if (sourceContent != null && sourceContent.isNotEmpty) {
            // 原子写入：先写临时文件，成功后再替换正式文件
            final tempFile = File('${targetFile.path}.tmp');
            tempFile.writeAsStringSync(sourceContent, flush: true);
            if (targetFile.existsSync()) {
              targetFile.deleteSync();
            }
            tempFile.renameSync(targetFile.path);
          }
          // 更新 filePath 为实际文件系统路径
          file.filePath = '题库/$selectedBank/操作题/$questionId/${file.fileName}';
        } catch (e) {
          AppLogger.log('操作题文件保存失败: ${file.fileName}: $e');
          fileSaveSuccess = false;
          break;
        }
      }
    }

    if (!fileSaveSuccess) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('操作题文件保存失败，请重试'),
            backgroundColor: Colors.red,
          ),
        );
      }
      return;
    }

    // P2：文件成功写入后，更新内存列表
    setState(() {
      if (editingIndex != null) {
        operationQuestions[editingIndex] = operationQuestion;
      } else {
        operationQuestions.add(operationQuestion);
      }
    });

    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(editingIndex != null
              ? '操作题 ${editingIndex + 1} 已更新'
              : '操作题已添加，当前共 ${operationQuestions.length} 题'),
          backgroundColor: AppTheme.successGreen,
        ),
      );
    }

    final saveSuccess = await saveQuestionsToFile();
    if (!saveSuccess && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('题目已添加，但保存配置失败，请检查存储空间'),
          backgroundColor: Colors.orange,
          duration: Duration(seconds: 2),
        ),
      );
    }

    clearOperationForm();
  }

  void locClearOperationForm() {
    final self = this as dynamic;
    final questionController = self.operationQuestionController as TextEditingController;
    final scoreController = self.operationScoreController as TextEditingController;
    final controllers = self.operationFileControllers as List<OperationFileController>;
    final answerControllers = self.operationAnswerControllers as List<OperationAnswerController>;

    questionController.clear();
    scoreController.text = '10';
    setState(() {
      self.editingOperationIndex = null;
      self.operationFileCount = 1;
      self.operationAnswerCount = 1;
      self.selectedOperationFileName = null;
    });
    // 清除所有文件控制器并保留第一个以备复用
    for (int i = 1; i < controllers.length; i++) {
      controllers[i].dispose();
    }
    if (controllers.isNotEmpty) {
      controllers[0].clear();
      controllers.removeRange(1, controllers.length);
    } else {
      controllers.add(OperationFileController());
    }
    // 清除所有答案控制器并保留第一个以备复用
    for (int i = 1; i < answerControllers.length; i++) {
      answerControllers[i].dispose();
    }
    if (answerControllers.isNotEmpty) {
      answerControllers[0].clear();
      answerControllers.removeRange(1, answerControllers.length);
      answerControllers[0].lineCheckControllers.clear();
    } else {
      answerControllers.add(OperationAnswerController());
    }
    // 确保至少有一个 lineCheckController
    if (answerControllers.isNotEmpty && answerControllers[0].lineCheckControllers.isEmpty) {
      answerControllers[0].lineCheckControllers.add(OperationLineCheckController());
    }
  }

  /// 统一清除操作题表单
  void clearOperationForm() {
    locClearOperationForm();
  }

  void loadOperationQuestionToForm(int index) {
    final self = this as dynamic;
    final operationQuestions = self.operationQuestions as List<OperationQuestion>;
    final questionController = self.operationQuestionController as TextEditingController;
    final scoreController = self.operationScoreController as TextEditingController;
    final controllers = self.operationFileControllers as List<OperationFileController>;
    final answerControllers = self.operationAnswerControllers as List<OperationAnswerController>;

    final q = operationQuestions[index];

    // 先清空旧表单
    locClearOperationForm();

    questionController.text = q.questionText;
    scoreController.text = q.score.toString();

    // 计算展开后的检查行总数
    int totalCheckLines = 0;
    for (final file in q.initialFiles) {
      if (file.checkLines != null && file.checkLines!.isNotEmpty) {
        totalCheckLines += file.checkLines!.length;
      } else {
        totalCheckLines += 1;
      }
    }

    final fileCount = q.initialFiles.length.clamp(1, 100);
    setState(() {
      self.editingOperationIndex = index;
      self.operationFileCount = fileCount;
      self.operationAnswerCount = totalCheckLines.clamp(1, 100);
    });

    // 填充文件控制器
    while (controllers.length < q.initialFiles.length) {
      controllers.add(OperationFileController());
    }
    for (int i = 0; i < q.initialFiles.length; i++) {
      final file = q.initialFiles[i];
      controllers[i].fileNameController.text = file.fileName;
      final storedContent = file.content ?? '';
      // 老题库只存了文件名 + 行号，没存 `内容`；读题时从磁盘补上，
      // 这样状态提示与挖空预览才能按真实行数校验。
      controllers[i].contentController.text = storedContent.trim().isEmpty
          ? (readOperationFileContentFromDisk(file.filePath ?? '') ?? '')
          : storedContent;
    }

    // 设置选中的文件名
    if (q.initialFiles.isNotEmpty) {
      self.selectedOperationFileName = q.initialFiles[0].fileName;
    }

    // 展开检查行：每个 checkLine 对应一个答案控制器
    while (answerControllers.length < totalCheckLines) {
      answerControllers.add(OperationAnswerController());
    }
    int answerIdx = 0;
    for (final item in q.initialFiles) {
      final filePath = item.filePath ?? item.fileName;
      if (item.checkLines != null && item.checkLines!.isNotEmpty) {
        for (final cl in item.checkLines!) {
          final lineNum = cl['行号'] ?? cl['lineNumber'] ?? 1;
          final content = cl['内容'] ?? cl['content'] ?? '';
          final lineScore = cl['分值'] ?? cl['score'] ?? 5;

          final answerCtrl = answerControllers[answerIdx];
          answerCtrl.targetPathController.text = filePath;
          answerCtrl.keywordsController.text = '';
          answerCtrl.scoreController.text = lineScore.toString();

          if (answerCtrl.lineCheckControllers.isEmpty) {
            answerCtrl.lineCheckControllers.add(OperationLineCheckController());
          }
          final lineCtrl = answerCtrl.lineCheckControllers[0];
          lineCtrl.lineNumberController.text = lineNum.toString();
          lineCtrl.expectedContentController.text = content.toString();
          lineCtrl.scoreController.text = lineScore.toString();
          lineCtrl.filePathController.text = filePath;
          _applyRangeToController(lineCtrl, cl);

          answerIdx++;
        }
      } else {
        // 兼容旧格式：没有 checkLines，使用单行号/内容
        final answerCtrl = answerControllers[answerIdx];
        answerCtrl.targetPathController.text = filePath;
        answerCtrl.keywordsController.text = '';
        answerCtrl.scoreController.text = item.score.toString();

        if (answerCtrl.lineCheckControllers.isEmpty) {
          answerCtrl.lineCheckControllers.add(OperationLineCheckController());
        }
        final lineCtrl = answerCtrl.lineCheckControllers[0];
        lineCtrl.lineNumberController.text = item.lineNumber.toString();
        lineCtrl.expectedContentController.text = item.expectedContent;
        lineCtrl.scoreController.text = item.score.toString();
        lineCtrl.filePathController.text = filePath;

        answerIdx++;
      }
    }

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('已加载第 ${index + 1} 题到编辑区'),
        backgroundColor: AppTheme.primaryBlue,
      ),
    );
  }

  /// 删除操作题及其所有关联文件
  /// 确保目录删除成功后再更新数据结构
  Future<void> deleteOperationQuestion() async {
    final self = this as dynamic;
    final editingIndex = self.editingOperationIndex as int?;
    final selectedBank = self.selectedBank as String?;
    final operationQuestions = self.operationQuestions as List<OperationQuestion>;

    if (editingIndex == null) return;

    if (!mounted) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('确认删除'),
        content: Text('确定要删除第 ${editingIndex + 1} 题操作题吗？\n此操作不可恢复。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            style: TextButton.styleFrom(foregroundColor: Colors.red),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    if (!mounted) return;

    final deletedIndex = editingIndex;
    final questionId = '题目${deletedIndex + 1}';

    // 1. 首先尝试删除磁盘文件
    bool fileDeleteSuccess = true;
    String? deleteErrorMsg;

    if (selectedBank != null) {
      try {
        final targetDir = '${Directory.current.path}/题库/$selectedBank/操作题/$questionId';
        final dir = Directory(targetDir);
        if (await dir.exists()) {
          await dir.delete(recursive: true);
          debugPrint('已删除操作题目录: $targetDir');
        }
      } catch (e) {
        fileDeleteSuccess = false;
        deleteErrorMsg = '删除操作题文件失败: $e';
        debugPrint(deleteErrorMsg);
      }
    }

    // 2. 如果文件删除失败，显示错误并返回
    if (!fileDeleteSuccess) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(deleteErrorMsg ?? '删除操作题文件失败'),
          backgroundColor: Colors.red,
          duration: const Duration(seconds: 3),
        ),
      );
      return;
    }

    // 3. 文件删除成功，更新数据结构
    operationQuestions.removeAt(deletedIndex);
    clearOperationForm();

    // 4. 保存 JSON（已更新后的题目列表）
    if (selectedBank != null) {
      final saveSuccess = await saveQuestionsToFile();
      if (!saveSuccess) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('删除操作题文件成功，但保存配置失败，请重试'),
            backgroundColor: Colors.orange,
            duration: Duration(seconds: 3),
          ),
        );
        return;
      }
    }

    // 5. 全部成功
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('已删除第 ${deletedIndex + 1} 题'),
        backgroundColor: Colors.grey,
      ),
    );
  }

  // ========== Operation Question UI ==========

  Widget buildOperationQuestionForm() {
    final self = this as dynamic;
    final hasBank = (self.selectedBank as String?) != null;
    final questionController = self.operationQuestionController as TextEditingController;
    final editingIndex = self.editingOperationIndex as int?;
    final answerCount = self.operationAnswerCount as int;
    final selectedFileName = self.selectedOperationFileName as String?;

    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: const Color(0xFFE2E8F0)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextField(
            controller: questionController,
            enabled: hasBank,
            maxLines: 3,
            decoration: InputDecoration(
              hintText: hasBank ? '请输入操作题题目描述...' : '请先选择题库',
              labelText: '题目描述',
              filled: true,
              fillColor: hasBank ? const Color(0xFFF8FAFC) : Colors.grey[200],
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: const BorderSide(color: AppTheme.borderMain),
              ),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: const BorderSide(color: AppTheme.borderMain),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: const BorderSide(color: AppTheme.primaryBlue, width: 2),
              ),
              disabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: BorderSide(color: Colors.grey[300]!),
              ),
            ),
          ),
          const SizedBox(height: 16),
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: Colors.green[50],
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: Colors.green[200]!),
            ),
            child: SizedBox(
              height: 250,
              child: SingleChildScrollView(
                child: Column(
                  children: List.generate(answerCount, (index) {
                    return buildOperationAnswerRow(index, hasBank);
                  }),
                ),
              ),
            ),
          ),
          const SizedBox(height: 16),
          Wrap(
            alignment: WrapAlignment.start,
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (editingIndex == null)
                ElevatedButton.icon(
                  onPressed: hasBank ? saveOperationQuestion : null,
                  icon: const Icon(Icons.add, size: 18),
                  label: const Text('添加操作题'),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: hasBank ? AppTheme.primaryBlue : Colors.grey,
                    foregroundColor: Colors.white,
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                  ),
                ),
              if (editingIndex != null)
                ElevatedButton.icon(
                  onPressed: hasBank ? saveOperationQuestion : null,
                  icon: const Icon(Icons.save, size: 18),
                  label: const Text('保存'),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: hasBank ? Colors.orange : Colors.grey,
                    foregroundColor: Colors.white,
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                  ),
                ),
              if (editingIndex != null) ...[
                const SizedBox(width: 8),
                ElevatedButton.icon(
                  onPressed: hasBank ? deleteOperationQuestion : null,
                  icon: const Icon(Icons.delete_outline, size: 18),
                  label: const Text('删除题目'),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: hasBank ? Colors.red[400] : Colors.grey[300],
                    foregroundColor: Colors.white,
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                  ),
                ),
              ],
              ElevatedButton.icon(
                onPressed: hasBank ? pickBottomOperationFile : null,
                icon: Icon(
                  selectedFileName != null ? Icons.file_present : Icons.folder_open,
                  size: 18,
                ),
                label: Text(
                  selectedFileName != null ? '选择文件: ${truncateFileName(selectedFileName)}' : '选择文件',
                ),
                style: ElevatedButton.styleFrom(
                  backgroundColor: hasBank
                      ? (selectedFileName != null ? Colors.green[600] : Colors.blue[400])
                      : Colors.grey,
                  foregroundColor: Colors.white,
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              ElevatedButton.icon(
                onPressed: hasBank ? previewOperationHollow : null,
                icon: const Icon(Icons.visibility_outlined, size: 18),
                label: const Text('挖空预览'),
                style: ElevatedButton.styleFrom(
                  backgroundColor:
                      hasBank ? AppTheme.purpleAccent : Colors.grey[300],
                  foregroundColor: Colors.white,
                  padding:
                      const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              ElevatedButton.icon(
                onPressed: hasBank ? addOperationAnswer : null,
                icon: const Icon(Icons.add, size: 18),
                label: Text('添加检查项 ($answerCount)'),
                style: ElevatedButton.styleFrom(
                  backgroundColor: hasBank ? Colors.green[600] : Colors.grey[300],
                  foregroundColor: Colors.white,
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                ),
              ),
              if (editingIndex != null) ...[
                const SizedBox(width: 8),
                ElevatedButton.icon(
                  onPressed: () => self.clearOperationForm(),
                  icon: const Icon(Icons.close, size: 18),
                  label: const Text('取消'),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: Colors.grey,
                    foregroundColor: Colors.white,
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                  ),
                ),
              ],
            ],
          ),
        ],
      ),
    );
  }

  Widget buildOperationFileRow(int index, bool enabled) {
    final self = this as dynamic;
    final controllers = self.operationFileControllers as List<OperationFileController>;
    if (index < 0 || index >= controllers.length) {
      return const SizedBox.shrink();
    }
    final ctrl = controllers[index];
    final hasFile = ctrl.sourceFilePath != null;
    final fileCount = self.operationFileCount as int;

    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      child: Row(
        children: [
          Container(
            width: 28,
            height: 28,
            decoration: BoxDecoration(
              color: AppTheme.primaryBlue.withAlpha(26),
              borderRadius: BorderRadius.circular(6),
            ),
            child: Center(
              child: Text(
                '${index + 1}',
                style: const TextStyle(
                  fontWeight: FontWeight.bold,
                  color: AppTheme.primaryBlue,
                  fontSize: 12,
                ),
              ),
            ),
          ),
          const SizedBox(width: 8),
          ElevatedButton.icon(
            onPressed: enabled ? () => pickOperationFile(index) : null,
            icon: Icon(
              hasFile ? Icons.file_present : Icons.folder_open,
              size: 16,
            ),
            label: Text(
              hasFile ? '已选择' : '选择文件',
              style: const TextStyle(fontSize: 12),
            ),
            style: ElevatedButton.styleFrom(
              backgroundColor: hasFile ? Colors.green[600] : Colors.blue[400],
              foregroundColor: Colors.white,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(6),
              ),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: TextField(
              controller: ctrl.fileNameController,
              enabled: false,
              decoration: InputDecoration(
                hintText: '文件名（自动填充）',
                contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                filled: true,
                fillColor: Colors.grey[100],
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(8),
                ),
                disabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(8),
                  borderSide: BorderSide(color: Colors.grey[300]!),
                ),
              ),
            ),
          ),
          const SizedBox(width: 4),
          IconButton(
            onPressed: enabled && hasFile ? () => clearOperationFile(index) : null,
            icon: Icon(
              Icons.clear,
              color: hasFile ? Colors.orange : Colors.grey,
              size: 18,
            ),
            tooltip: '清除文件',
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
          ),
          const SizedBox(width: 4),
          IconButton(
            onPressed: enabled && fileCount > 1 ? () => removeOperationFile(index) : null,
            icon: Icon(
              Icons.close,
              color: enabled && fileCount > 1 ? Colors.red : Colors.grey,
              size: 18,
            ),
            tooltip: '删除此文件',
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
          ),
        ],
      ),
    );
  }

  Widget buildOperationAnswerRow(int index, bool enabled) {
    final self = this as dynamic;
    final answerControllers =
        self.operationAnswerControllers as List<OperationAnswerController>;
    if (index < 0 || index >= answerControllers.length) {
      return const SizedBox.shrink();
    }
    final ctrl = answerControllers[index];
    if (ctrl.lineCheckControllers.isEmpty) {
      // 控制器在事件/初始化阶段创建，build 阶段不修改状态
      return const SizedBox.shrink();
    }
    final lineCtrl = ctrl.lineCheckControllers.first;
    final answerCount = self.operationAnswerCount as int;
    final fileName = p.basename(lineCtrl.filePathController.text.trim());
    final hasFile = fileName.isNotEmpty;

    // 监听本行所有输入框，让状态提示实时刷新
    final listenable = Listenable.merge(<Listenable>[
      lineCtrl.lineNumberController,
      lineCtrl.expectedContentController,
      lineCtrl.startCharController,
      lineCtrl.endCharController,
      lineCtrl.placeholderController,
      lineCtrl.scoreController,
      lineCtrl.filePathController,
    ]);

    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Colors.green[50],
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: Colors.green[200]!),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 32,
                height: 36,
                decoration: BoxDecoration(
                  color: Colors.green.withAlpha(26),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Center(
                  child: Text(
                    '${index + 1}',
                    style: TextStyle(
                      fontWeight: FontWeight.bold,
                      color: Colors.green[700],
                      fontSize: 14,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Container(
                  height: 36,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  decoration: BoxDecoration(
                    color: hasFile ? Colors.white : const Color(0xFFFFF7ED),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(
                      color:
                          hasFile ? AppTheme.borderMain : AppTheme.warningOrange,
                    ),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        hasFile
                            ? Icons.insert_drive_file_outlined
                            : Icons.link_off,
                        size: 15,
                        color: hasFile
                            ? AppTheme.textSecondary
                            : AppTheme.warningOrange,
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          hasFile ? fileName : '未绑定文件',
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13,
                            color: hasFile
                                ? AppTheme.textPrimary
                                : AppTheme.warningOrange,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(width: 6),
              buildOperationSmallField(
                controller: lineCtrl.lineNumberController,
                enabled: enabled,
                hint: '行号',
                width: 70,
                numeric: true,
              ),
              const SizedBox(width: 6),
              ElevatedButton.icon(
                onPressed: enabled
                    ? () => readLineFromInitialFile(index, 0)
                    : null,
                icon: const Icon(Icons.download, size: 14),
                label: const Text('读取', style: TextStyle(fontSize: 12)),
                style: ElevatedButton.styleFrom(
                  backgroundColor: Colors.blue[400],
                  foregroundColor: Colors.white,
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                  minimumSize: const Size(60, 36),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(8),
                  ),
                ),
              ),
              const SizedBox(width: 6),
              buildOperationSmallField(
                controller: lineCtrl.startCharController,
                enabled: enabled,
                hint: '起',
                width: 52,
                numeric: true,
              ),
              const SizedBox(width: 4),
              buildOperationSmallField(
                controller: lineCtrl.endCharController,
                enabled: enabled,
                hint: '止',
                width: 52,
                numeric: true,
              ),
              const SizedBox(width: 4),
              buildOperationSmallField(
                controller: lineCtrl.placeholderController,
                enabled: enabled,
                hint: '占位',
                width: 62,
              ),
              const SizedBox(width: 6),
              buildOperationSmallField(
                controller: lineCtrl.scoreController,
                enabled: enabled,
                hint: '分',
                width: 50,
                numeric: true,
              ),
              const SizedBox(width: 4),
              IconButton(
                onPressed: enabled ? () => duplicateOperationAnswer(index) : null,
                icon: Icon(
                  Icons.copy_all,
                  color: hasFile ? Colors.blue[400] : Colors.grey,
                  size: 18,
                ),
                tooltip: '复制为新检查项（同一文件同一行，期望内容清空）',
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 30, minHeight: 30),
              ),
              IconButton(
                onPressed: enabled && answerCount > 1
                    ? () => removeOperationAnswer(index)
                    : null,
                icon: Icon(
                  Icons.close,
                  color: enabled && answerCount > 1 ? Colors.red : Colors.grey,
                  size: 20,
                ),
                tooltip: '删除此检查项',
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 34, minHeight: 36),
              ),
            ],
          ),
          const SizedBox(height: 8),
          SizedBox(
            height: 36,
            child: TextField(
              controller: lineCtrl.expectedContentController,
              enabled: enabled,
              style: const TextStyle(fontSize: 13),
              decoration: InputDecoration(
                hintText: '期望内容（点「读取」自动填入，可手工修改）',
                hintStyle: const TextStyle(fontSize: 12),
                contentPadding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                filled: true,
                fillColor: Colors.white,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(8),
                ),
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(8),
                  borderSide: const BorderSide(color: AppTheme.borderMain),
                ),
              ),
            ),
          ),
          const SizedBox(height: 6),
          AnimatedBuilder(
            animation: listenable,
            builder: (context, _) {
              final status = operationAnswerStatus(lineCtrl);
              return Tooltip(
                message: status.text,
                child: Row(
                  children: [
                    Icon(Icons.info_outline, size: 14, color: status.color),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        status.text,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 12, color: status.color),
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
        ],
      ),
    );
  }

  /// 检查项里的紧凑输入框（行号 / 起 / 止 / 占位 / 分值）。
  Widget buildOperationSmallField({
    required TextEditingController controller,
    required bool enabled,
    required String hint,
    required double width,
    bool numeric = false,
  }) {
    return SizedBox(
      width: width,
      height: 36,
      child: TextField(
        controller: controller,
        enabled: enabled,
        keyboardType: numeric ? TextInputType.number : TextInputType.text,
        textAlign: TextAlign.center,
        style: const TextStyle(fontSize: 13),
        decoration: InputDecoration(
          hintText: hint,
          hintStyle: const TextStyle(fontSize: 12),
          contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
          filled: true,
          fillColor: Colors.white,
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(8),
          ),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(8),
            borderSide: const BorderSide(color: AppTheme.borderMain),
          ),
        ),
      ),
    );
  }

  Widget buildOperationQuestionTable() {
    final self = this as dynamic;
    final operationQuestions = self.operationQuestions as List<OperationQuestion>;

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: const Color(0xFFE2E8F0)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.table_chart, color: AppTheme.primaryBlue),
              const SizedBox(width: 8),
              const Text(
                '操作题列表',
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.bold,
                  color: AppTheme.textPrimary,
                ),
              ),
              const Spacer(),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                decoration: BoxDecoration(
                  color: AppTheme.primaryBlue.withAlpha(26),
                  borderRadius: BorderRadius.circular(16),
                ),
                child: Text(
                  '共 ${operationQuestions.length} 题',
                  style: const TextStyle(
                    color: AppTheme.primaryBlue,
                    fontWeight: FontWeight.w600,
                    fontSize: 12,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          operationQuestions.isEmpty ? buildEmptyOperationTable() : buildOperationTable(),
        ],
      ),
    );
  }

  Widget buildEmptyOperationTable() {
    return Container(
      padding: const EdgeInsets.all(32),
      decoration: BoxDecoration(
        color: Colors.grey[100],
        borderRadius: BorderRadius.circular(12),
      ),
      child: Center(
        child: Column(
          children: [
            Icon(
              Icons.computer_outlined,
              size: 48,
              color: Colors.grey[400],
            ),
            const SizedBox(height: 8),
            Text(
              '暂无操作题，点击上方按钮添加',
              style: TextStyle(
                color: Colors.grey[500],
                fontSize: 14,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget buildOperationTable() {
    final self = this as dynamic;
    final operationQuestions = self.operationQuestions as List<OperationQuestion>;
    final editingIndex = self.editingOperationIndex as int?;

    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: DataTable(
        showCheckboxColumn: false,
        headingRowColor: MaterialStateProperty.all(
          AppTheme.primaryBlue.withAlpha(26),
        ),
        border: TableBorder.all(
          color: AppTheme.borderMain,
          width: 1,
          borderRadius: BorderRadius.circular(8),
        ),
        columns: const [
          DataColumn(label: Text('题型', style: TextStyle(fontWeight: FontWeight.bold))),
          DataColumn(label: Text('题号', style: TextStyle(fontWeight: FontWeight.bold))),
          DataColumn(label: Text('题目描述', style: TextStyle(fontWeight: FontWeight.bold))),
          DataColumn(label: Text('初始文件', style: TextStyle(fontWeight: FontWeight.bold))),
          DataColumn(label: Text('检查项', style: TextStyle(fontWeight: FontWeight.bold))),
          DataColumn(label: Text('分值', style: TextStyle(fontWeight: FontWeight.bold))),
        ],
        rows: operationQuestions.asMap().entries.map((entry) {
          final index = entry.key;
          final q = entry.value;
          final isEditing = editingIndex == index;
          final previewText =
              q.questionText.length > 30 ? '${q.questionText.substring(0, 30)}...' : q.questionText;
          final fileCount = q.initialFiles.length;
          int answerCount = 0;
          int totalScore = 0;
          for (final f in q.initialFiles) {
            if (f.checkLines != null && f.checkLines!.isNotEmpty) {
              answerCount += f.checkLines!.length;
              for (final cl in f.checkLines!) {
                totalScore += (cl['分值'] ?? cl['score'] ?? 5) as int;
              }
            } else {
              answerCount += 1;
              totalScore += f.score;
            }
          }
          return DataRow(
            color: MaterialStateProperty.all(isEditing ? AppTheme.primaryBlue.withAlpha(26) : null),
            onSelectChanged: (_) => loadOperationQuestionToForm(index),
            cells: [
              DataCell(Text('操作题')),
              DataCell(Text('${index + 1}')),
              DataCell(SizedBox(
                width: 200,
                child: Text(previewText, overflow: TextOverflow.ellipsis),
              )),
              DataCell(Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: Colors.blue.withAlpha(26),
                  borderRadius: BorderRadius.circular(4),
                ),
                child: Text(
                  '$fileCount 个文件',
                  style: TextStyle(
                    color: Colors.blue[700],
                    fontWeight: FontWeight.bold,
                    fontSize: 12,
                  ),
                ),
              )),
              DataCell(Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: Colors.green.withAlpha(26),
                  borderRadius: BorderRadius.circular(4),
                ),
                child: Text(
                  '$answerCount 项',
                  style: TextStyle(
                    color: Colors.green[700],
                    fontWeight: FontWeight.bold,
                    fontSize: 12,
                  ),
                ),
              )),
              DataCell(Text('$totalScore 分')),
            ],
          );
        }).toList(),
      ),
    );
  }
}
