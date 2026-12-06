/// 班级命名规则（v051）。
///
/// 统一命名：`<年份>级<两位班号>班`，例如 `2026级01班`、`2026级12班`。
///
/// 旧命名 `初一01班` / `初二01班` / `初三01班` 仍然可以被识别，
/// 并按**当前学年**换算成对应的年份：
/// - 初一 = 当前学年起始年（2026-2027 学年 → 2026级）
/// - 初二 = 起始年 - 1（→ 2025级）
/// - 初三 = 起始年 - 2（→ 2024级）
///
/// 「学年起始年」按 9 月划界：9 月及以后算新学年，否则仍属上一学年。
class ClassNaming {
  ClassNaming._();

  /// 班号允许范围（生成下拉与校验共用）。
  static const int minClassNumber = 1;
  static const int maxClassNumber = 20;

  /// 初中三年，年级序号 1..3。
  static const int lastGradeIndex = 3;

  static final RegExp _yearPattern = RegExp(r'^(\d{4})级(\d{1,2})班$');
  static final RegExp _legacyPattern = RegExp(r'^初([一二三])(\d{1,2})班$');

  static const Map<String, int> _legacyGradeIndex = {'一': 1, '二': 2, '三': 3};

  static const List<String> _gradeLabels = ['初一', '初二', '初三'];

  /// 当前学年起始年。9 月开学，所以 8 月仍算上一学年。
  static int schoolYearStart([DateTime? now]) {
    final current = now ?? DateTime.now();
    return current.month >= 9 ? current.year : current.year - 1;
  }

  /// 年级序号（1=初一，2=初二，3=初三）对应的年份。
  static int yearOfGradeIndex(int gradeIndex, [DateTime? now]) =>
      schoolYearStart(now) - (gradeIndex - 1);

  /// 新命名解析出的年份，不是新命名时返回 null。
  static int? yearOf(String classId) {
    final match = _yearPattern.firstMatch(classId.trim());
    if (match == null) return null;
    return int.tryParse(match.group(1)!);
  }

  /// 班号（1..20），无法解析时返回 null。
  static int? classNumberOf(String classId) {
    final trimmed = classId.trim();
    final match = _yearPattern.firstMatch(trimmed) ??
        _legacyPattern.firstMatch(trimmed);
    if (match == null) return null;
    return int.tryParse(match.group(2)!);
  }

  /// 旧命名（初一/初二/初三）的年级序号，不是旧命名时返回 null。
  static int? legacyGradeIndexOf(String classId) {
    final match = _legacyPattern.firstMatch(classId.trim());
    if (match == null) return null;
    return _legacyGradeIndex[match.group(1)!];
  }

  /// 年级序号：旧命名按 初一/初二/初三；新命名按学年换算。
  ///
  /// 只有落在初一~初三范围内的班级才有年级序号，更早的届别（已毕业）返回 null。
  static int? gradeIndexOf(String classId, [DateTime? now]) {
    final legacy = legacyGradeIndexOf(classId);
    if (legacy != null) return legacy;

    final year = yearOf(classId);
    if (year == null) return null;
    final index = schoolYearStart(now) - year + 1;
    if (index < 1 || index > lastGradeIndex) return null;
    return index;
  }

  /// 年级标签：`初一` / `初二` / `初三` 或 `2026级`。无法识别返回 null。
  static String? gradeLabelOf(String classId) {
    final legacy = legacyGradeIndexOf(classId);
    if (legacy != null) return _gradeLabels[legacy - 1];
    final year = yearOf(classId);
    return year == null ? null : '$year级';
  }

  /// 是否已是「年份 + 级」的新命名。
  static bool isYearStyle(String classId) => yearOf(classId) != null;

  /// 是否是可识别的班级名（新命名或旧命名）。
  static bool isValidClassId(String classId) =>
      isYearStyle(classId) || legacyGradeIndexOf(classId) != null;

  /// 拼出班级名：`format(2026, 1)` → `2026级01班`。
  static String format(int year, int classNumber) =>
      '$year级${classNumber.toString().padLeft(2, '0')}班';

  /// 旧命名对应的新命名（`初一01班` → `2026级01班`）；已是新命名返回 null。
  static String? yearStyleOf(String classId, [DateTime? now]) {
    final legacy = legacyGradeIndexOf(classId);
    if (legacy == null) return null;
    final number = classNumberOf(classId);
    if (number == null || number <= 0) return null;
    return format(yearOfGradeIndex(legacy, now), number);
  }

  /// 年级排序键：初一在最前，然后是初二、初三，已毕业的届别排最后。
  static int gradeSortKey(String classId, [DateTime? now]) {
    final index = gradeIndexOf(classId, now);
    if (index != null) return index;
    final year = yearOf(classId);
    if (year != null) return 100 + (schoolYearStart(now) - year);
    return 999;
  }

  /// 班级排序：先按年级，再按班号，再按名字。
  static int compareClassIds(String a, String b, [DateTime? now]) {
    final gradeCompare =
        gradeSortKey(a, now).compareTo(gradeSortKey(b, now));
    if (gradeCompare != 0) return gradeCompare;
    final numberCompare =
        (classNumberOf(a) ?? 0).compareTo(classNumberOf(b) ?? 0);
    if (numberCompare != 0) return numberCompare;
    return a.compareTo(b);
  }

  /// 年级标签排序（用于「学生管理」的年级下拉）。
  static int compareGradeLabels(String a, String b, [DateTime? now]) {
    final yearA = RegExp(r'^(\d{4})级$').firstMatch(a);
    final yearB = RegExp(r'^(\d{4})级$').firstMatch(b);
    if (yearA != null && yearB != null) {
      return int.parse(yearB.group(1)!)
          .compareTo(int.parse(yearA.group(1)!));
    }
    final indexA = _gradeLabels.indexOf(a);
    final indexB = _gradeLabels.indexOf(b);
    if (indexA >= 0 && indexB >= 0) return indexA.compareTo(indexB);
    // 旧命名排在年份命名之前
    if (indexA >= 0) return -1;
    if (indexB >= 0) return 1;
    return a.compareTo(b);
  }

  /// 「创建班级」年份下拉：默认从下一届（明年入学）到 5 年前。
  static List<int> yearOptions([DateTime? now]) {
    final base = schoolYearStart(now);
    return [for (var year = base + 1; year >= base - 5; year--) year];
  }

  /// 班号下拉：`01班`..`20班`。
  static List<String> classNumberOptions() => [
        for (var number = minClassNumber; number <= maxClassNumber; number++)
          '${number.toString().padLeft(2, '0')}班',
      ];
}
