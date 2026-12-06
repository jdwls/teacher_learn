import '../utils/app_logger.dart';
import '../utils/class_naming.dart';
import 'package:flutter/material.dart';
import '../theme/app_theme.dart';
import '../services/http_server_service.dart';

/// 学生管理页面（包含学生管理和班级管理两个Tab）
class StudentManagementPage extends StatefulWidget {
  const StudentManagementPage({super.key});

  @override
  State<StudentManagementPage> createState() => _StudentManagementPageState();
}

class _StudentManagementPageState extends State<StudentManagementPage>
    with SingleTickerProviderStateMixin {
  late TabController _tabController;
  final _httpService = HttpServerService.instance;

  // 积分兑换数据
  List<Map<String, dynamic>> _exchangeItems = [];
  List<Map<String, dynamic>> _exchangeRecords = [];
  final _itemNameController = TextEditingController();
  final _itemPointsController = TextEditingController();
  final _itemStockController = TextEditingController();
  // 时间筛选
  DateTime? _filterDate;

  // 班级数据
  List<String> _allClassIds = [];
  List<String> _grades = [];
  String? _selectedGrade;
  String? _selectedClassId;
  List<Map<String, dynamic>> _students = [];
  int? _sortColumnIndex;
  bool _sortAscending = true;

  // 【v051】创建班级：年份 + 班号 → 「2026级01班」
  int _newClassYear = ClassNaming.schoolYearStart();
  String _newClassNumber = '01班';
  bool _creatingClass = false;
  bool _migratingClassNames = false;
  // 【v053】正在删除的班级（用于按钮禁用与 loading）
  String? _deletingClassId;

  // 编辑区控制器
  Map<String, dynamic>? _editingStudent;
  final _editNameController = TextEditingController();
  final _editPasswordController = TextEditingController();
  final _editComputerController = TextEditingController();
  final _editIpController = TextEditingController();
  final _editPointsController = TextEditingController();
  String? _editSelectedClassId;

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 3, vsync: this);
    _loadClassData();
    _loadPointsExchangeData();
  }

  @override
  void dispose() {
    _tabController.dispose();
    _editNameController.dispose();
    _editPasswordController.dispose();
    _editComputerController.dispose();
    _editIpController.dispose();
    _editPointsController.dispose();
    super.dispose();
  }

  /// 【性能优化】改为异步加载：
  /// 1. 先并行预热所有班级的学生缓存（不再在 build 内同步读盘）
  /// 2. 班级目录扫描改用异步版本 getAllClassIdsAsync
  Future<void> _loadClassData() async {
    await _httpService.preloadAllClassCaches();
    if (!mounted) return;
    _allClassIds = await _httpService.getAllClassIdsAsync();
    if (!mounted) return;
    final gradeSet = <String>{};
    for (final classId in _allClassIds) {
      final grade = _extractGrade(classId);
      if (grade.isNotEmpty) gradeSet.add(grade);
    }
    _grades = gradeSet.toList()..sort(ClassNaming.compareGradeLabels);

    if (_grades.isNotEmpty) {
      _selectedGrade = _grades.first;
      setState(() {
        _updateClassList();
      });
    }
  }

  String _extractGrade(String classId) =>
      ClassNaming.gradeLabelOf(classId) ?? '';

  void _updateClassList() {
    if (_selectedGrade == null) return;
    final classIds =
        _allClassIds.where((id) => id.startsWith(_selectedGrade!)).toList();
    if (classIds.isNotEmpty) {
      _selectedClassId = classIds.first;
      _editSelectedClassId ??= _selectedClassId;
      _loadStudents();
    }
  }

  Future<void> _loadStudents() async {
    final classId = _selectedClassId;
    if (classId == null) {
      setState(() => _students = []);
      return;
    }
    setState(() => _students = _httpService.loadClassStudents(classId));
    // v050：积分只认 points_ledger，切班/刷新时按当前班级账本重算一次，
    // 教师端看到的就是「当前选择班级」的积分，而不是历史快照。
    await _httpService.resyncClassPoints(classId);
    if (!mounted || _selectedClassId != classId) return;
    setState(() => _students = _httpService.loadClassStudents(classId));
  }

  void _sortStudents(
      int columnIndex, Comparable Function(Map<String, dynamic>) key) {
    setState(() {
      if (_sortColumnIndex == columnIndex) {
        _sortAscending = !_sortAscending;
      } else {
        _sortColumnIndex = columnIndex;
        _sortAscending = true;
      }
      _students.sort((a, b) {
        final comparison = key(a).compareTo(key(b));
        return _sortAscending ? comparison : -comparison;
      });
    });
  }

  List<String> _getClassIdsForGrade() {
    if (_selectedGrade == null) return [];
    return _allClassIds.where((id) => id.startsWith(_selectedGrade!)).toList();
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        // Tab 栏
        Container(
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(12),
          ),
          child: TabBar(
            controller: _tabController,
            labelColor: AppTheme.primaryBlue,
            unselectedLabelColor: AppTheme.textSecondary,
            indicatorColor: AppTheme.primaryBlue,
            indicatorSize: TabBarIndicatorSize.label,
            tabs: const [
              Tab(text: '学生管理'),
              Tab(text: '创建班级'),
              Tab(text: '积分兑换'),
            ],
          ),
        ),
        // Tab 内容
        Expanded(
          child: TabBarView(
            controller: _tabController,
            children: [
              // Tab 1: 学生管理
              _buildStudentManagementTab(),
              // Tab 2: 班级管理
              _buildClassManagementTab(),
              // Tab 3: 积分兑换
              _buildPointsExchangeTab(),
            ],
          ),
        ),
      ],
    );
  }

  // ==================== Tab 1: 学生管理 ====================

  Widget _buildStudentManagementTab() {
    return LayoutBuilder(
      builder: (context, constraints) {
        return SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _buildStudentContent(),
            ],
          ),
        );
      },
    );
  }

  Widget _buildStudentContent() {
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
          _buildClassSelector(),
          const SizedBox(height: 24),
          _buildEditPanel(),
          const SizedBox(height: 24),
          _buildButtonRow(),
          const SizedBox(height: 24),
          _buildStudentTable(),
        ],
      ),
    );
  }

  // ==================== Tab 2: 创建班级 ====================

  Widget _buildClassManagementTab() {
    return SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _buildCreateClassCard(),
          const SizedBox(height: 16),
          _buildClassListCard(),
        ],
      ),
    );
  }

  /// 创建班级卡片：年份 + 班号 → 「2026级01班」
  Widget _buildCreateClassCard() {
    final previewClassId = _previewClassId();
    final yearOptions = ClassNaming.yearOptions();
    final legacyClasses = _legacyClassIds();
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
              const Icon(Icons.add_circle_outline,
                  size: 20, color: AppTheme.primaryBlue),
              const SizedBox(width: 8),
              const Text('创建班级',
                  style: TextStyle(
                      fontWeight: FontWeight.w700,
                      fontSize: 16,
                      color: AppTheme.textPrimary)),
              const Spacer(),
              if (legacyClasses.isNotEmpty)
                TextButton.icon(
                  onPressed: _migratingClassNames
                      ? null
                      : () => _showMigrateClassNamesDialog(legacyClasses),
                  icon: _migratingClassNames
                      ? const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.drive_file_rename_outline, size: 16),
                  label: Text('统一为年份命名（${legacyClasses.length}）'),
                  style: TextButton.styleFrom(
                    foregroundColor: const Color(0xFFEA580C),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 4),
          const Text(
            '按「年份 + 班号」组合班级名，例如 2026级 + 01班 = 2026级01班。'
            '旧班级（初一/初二/初三）可以用右上角的按钮一次性改成年份命名。',
            style: TextStyle(fontSize: 12, color: AppTheme.textSecondary),
          ),
          const SizedBox(height: 16),
          Row(
            children: [
              Expanded(
                child: _buildDropdown<int>(
                  value: _newClassYear,
                  hint: '年份',
                  items: yearOptions,
                  itemLabel: (year) => '$year级',
                  onChanged: (year) {
                    if (year != null) setState(() => _newClassYear = year);
                  },
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: _buildDropdown<String>(
                  value: _newClassNumber,
                  hint: '班号',
                  items: ClassNaming.classNumberOptions(),
                  itemLabel: (number) => number,
                  onChanged: (number) {
                    if (number != null) {
                      setState(() => _newClassNumber = number);
                    }
                  },
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                flex: 2,
                child: Container(
                  height: 40,
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  alignment: Alignment.centerLeft,
                  decoration: BoxDecoration(
                    color: const Color(0xFFF0F7FF),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(
                        color: AppTheme.primaryBlue.withAlpha(77)),
                  ),
                  child: Text(
                    previewClassId.isEmpty ? '—' : previewClassId,
                    style: const TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w700,
                        color: AppTheme.primaryBlue),
                  ),
                ),
              ),
              const SizedBox(width: 12),
              SizedBox(
                height: 40,
                child: ElevatedButton.icon(
                  onPressed:
                      _creatingClass || previewClassId.isEmpty
                          ? null
                          : _createClass,
                  icon: _creatingClass
                      ? const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.add, size: 16),
                  label: const Text('创建'),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: AppTheme.primaryBlue,
                    foregroundColor: Colors.white,
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(8),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  String _previewClassId() {
    final number = int.tryParse(_newClassNumber.replaceAll('班', ''));
    if (number == null) return '';
    return ClassNaming.format(_newClassYear, number);
  }

  /// 还没改成「年份 + 级」命名的旧班级
  List<String> _legacyClassIds() {
    return _allClassIds
        .where((id) =>
            !ClassNaming.isYearStyle(id) &&
            ClassNaming.legacyGradeIndexOf(id) != null)
        .toList();
  }

  Future<void> _createClass() async {
    final classId = _previewClassId();
    if (classId.isEmpty || _creatingClass) return;
    setState(() => _creatingClass = true);
    try {
      final created = await _httpService.createClass(classId);
      if (!mounted) return;
      if (!created) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('班级「$classId」已存在'),
            backgroundColor: Colors.orange,
          ),
        );
        return;
      }
      await _loadClassData();
      if (!mounted) return;
      final grade = ClassNaming.gradeLabelOf(classId);
      setState(() {
        if (grade != null && _grades.contains(grade)) _selectedGrade = grade;
        _selectedClassId = classId;
        _editSelectedClassId = classId;
      });
      await _loadStudents();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('已创建 $classId，可以开始添加学生'),
          backgroundColor: const Color(0xFF10B981),
        ),
      );
    } finally {
      if (mounted) setState(() => _creatingClass = false);
    }
  }

  /// 把旧命名（初一/初二/初三）一次性改成「年份 + 级」
  void _showMigrateClassNamesDialog(List<String> legacyClasses) {
    final mapping = <String, String>{};
    for (final classId in legacyClasses) {
      final target = ClassNaming.yearStyleOf(classId);
      if (target != null) mapping[classId] = target;
    }
    if (mapping.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('没有需要改名班级')),
      );
      return;
    }

    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('统一为年份命名'),
        content: SizedBox(
          width: 420,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                '下面的班级会按当前学年改名，学生名单与历史成绩、错题、积分记录会一起迁到新班级：',
                style: TextStyle(fontSize: 13),
              ),
              const SizedBox(height: 12),
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 260),
                child: SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      for (final entry in mapping.entries)
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 2),
                          child: Text(
                            '${entry.key}  →  ${entry.value}',
                            style: const TextStyle(fontSize: 13),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 12),
              const Text(
                '改名后如果首页或学生端还记着旧班级名，会自动回退到第一个可用班级，'
                '重新选一次即可。',
                style:
                    TextStyle(fontSize: 12, color: AppTheme.textSecondary),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          ElevatedButton(
            onPressed: () {
              Navigator.pop(ctx);
              _migrateClassNames(mapping);
            },
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFFEA580C),
              foregroundColor: Colors.white,
            ),
            child: Text('确认改名（${mapping.length} 个）'),
          ),
        ],
      ),
    );
  }

  Future<void> _migrateClassNames(Map<String, String> mapping) async {
    setState(() => _migratingClassNames = true);
    final failed = <String>[];
    var renamed = 0;
    try {
      for (final entry in mapping.entries) {
        final ok = await _httpService.renameClass(entry.key, entry.value);
        if (ok) {
          renamed++;
        } else {
          failed.add('${entry.key} → ${entry.value}');
        }
      }
      await _loadClassData();
      if (!mounted) return;
      final message = failed.isEmpty
          ? '已改名 $renamed 个班级'
          : '已改名 $renamed 个，失败 ${failed.length} 个：${failed.join('、')}'
              '（目标班级可能已有学生）';
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(message),
          backgroundColor:
              failed.isEmpty ? const Color(0xFF10B981) : Colors.orange,
        ),
      );
    } finally {
      if (mounted) setState(() => _migratingClassNames = false);
    }
  }

  Widget _buildClassListCard() {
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
              const Icon(Icons.class_, size: 20, color: Color(0xFFEA580C)),
              const SizedBox(width: 8),
              const Text('班级列表',
                  style: TextStyle(
                      fontWeight: FontWeight.w700,
                      fontSize: 16,
                      color: AppTheme.textPrimary)),
              const Spacer(),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                decoration: BoxDecoration(
                  color: const Color(0xFFEA580C).withAlpha(26),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Text('共 ${_allClassIds.length} 个班级',
                    style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: Color(0xFFEA580C))),
              ),
              const SizedBox(width: 8),
              IconButton(
                onPressed: () {
                  setState(() {});
                  _loadClassData();
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                        content: Text('已刷新'), backgroundColor: Colors.green),
                  );
                },
                icon: const Icon(Icons.refresh, size: 20),
                tooltip: '刷新',
              ),
            ],
          ),
          const SizedBox(height: 16),
          if (_allClassIds.isEmpty)
            Container(
              padding: const EdgeInsets.all(32),
              decoration: BoxDecoration(
                color: const Color(0xFFF8FAFC),
                borderRadius: BorderRadius.circular(12),
              ),
              child: const Center(
                child: Text('暂无班级数据',
                    style: TextStyle(color: AppTheme.textSecondary)),
              ),
            )
          else
            LayoutBuilder(
              builder: (context, constraints) {
                final crossAxisCount =
                    (constraints.maxWidth / 190).floor().clamp(1, 5);
                return GridView.builder(
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: crossAxisCount,
                    crossAxisSpacing: 12,
                    mainAxisSpacing: 12,
                    mainAxisExtent: 104,
                  ),
                  itemCount: _allClassIds.length,
                  itemBuilder: (context, index) {
                    return _buildClassCard(_allClassIds[index]);
                  },
                );
              },
            ),
        ],
      ),
    );
  }

  Widget _buildClassCard(String classId) {
    final students = _httpService.loadClassStudents(classId);

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: const Color(0xFFF8FAFC),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: const Color(0xFFE2E8F0)),
      ),
      child: Stack(
        children: [
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: AppTheme.primaryBlue.withAlpha(26),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(classId,
                    style: const TextStyle(
                        fontWeight: FontWeight.w700,
                        fontSize: 14,
                        color: AppTheme.primaryBlue)),
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  const Icon(Icons.people,
                      size: 16, color: AppTheme.textSecondary),
                  const SizedBox(width: 4),
                  Text('${students.length} 名学生',
                      style: const TextStyle(
                          fontSize: 13, color: AppTheme.textSecondary)),
                ],
              ),
            ],
          ),
          // 【v053】删除班级：先打包备份再清除，备份结果不在界面展示
          Positioned(
            top: 0,
            right: 0,
            child: IconButton(
              onPressed: _deletingClassId == classId
                  ? null
                  : () => _confirmDeleteClass(classId, students.length),
              icon: _deletingClassId == classId
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.delete_outline, size: 18),
              color: const Color(0xFFDC2626),
              tooltip: '删除班级',
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
              visualDensity: VisualDensity.compact,
            ),
          ),
        ],
      ),
    );
  }

  // ==================== 共用组件 ====================

  // 年级/班级选择器
  Widget _buildClassSelector() {
    return Row(
      children: [
        Expanded(
          child: _buildDropdown<String>(
            value: _selectedGrade,
            hint: '选择年级',
            items: _grades,
            itemLabel: (g) => g,
            onChanged: (grade) {
              setState(() {
                _selectedGrade = grade;
                _updateClassList();
              });
            },
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: _buildDropdown<String>(
            value: _selectedClassId,
            hint: '选择班级',
            items: _getClassIdsForGrade(),
            itemLabel: (id) => id,
            onChanged: (classId) {
              setState(() {
                _selectedClassId = classId;
                _loadStudents();
              });
            },
          ),
        ),
        const SizedBox(width: 12),
        IconButton(
          onPressed: () async {
            // 【热更新】重新从磁盘读取当前班级学生数据（缓存强制失效），
            // 从数据库重新读取名单后点刷新即可看到最新数据
            if (_selectedClassId != null) {
              await _httpService.refreshClassFromDisk(_selectedClassId!);
            }
            if (!mounted) return;
            setState(() {
              _loadClassData();
              _loadStudents();
            });
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(
                content: Text('已重新读取当前班级学生数据'),
                backgroundColor: Colors.green,
              ),
            );
          },
          icon: const Icon(Icons.refresh),
          tooltip: '刷新（重新读取当前班级数据）',
        ),
      ],
    );
  }

  // 编辑区
  Widget _buildEditPanel() {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: const Color(0xFFF0F7FF),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: AppTheme.primaryBlue.withAlpha(77)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Text('学生信息',
                  style: TextStyle(fontWeight: FontWeight.w700, fontSize: 14)),
              if (_editingStudent != null) ...[
                const SizedBox(width: 12),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                  decoration: BoxDecoration(
                    color: AppTheme.primaryBlue.withAlpha(26),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: const Text('编辑模式',
                      style: TextStyle(
                          fontSize: 11,
                          color: AppTheme.primaryBlue,
                          fontWeight: FontWeight.w600)),
                ),
              ],
            ],
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(child: _buildTextField(_editNameController, '姓名')),
              const SizedBox(width: 12),
              Expanded(child: _buildTextField(_editPasswordController, '密码')),
            ],
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(child: _buildTextField(_editComputerController, '电脑名称')),
              const SizedBox(width: 12),
              Expanded(child: _buildTextField(_editIpController, 'IP 地址')),
            ],
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(child: _buildTextField(_editPointsController, '积分')),
              const SizedBox(width: 12),
              Expanded(
                child: _buildDropdown<String>(
                  value: _editSelectedClassId,
                  hint: '选择班级',
                  items: _allClassIds,
                  itemLabel: (id) => id,
                  onChanged: (classId) {
                    setState(() {
                      _editSelectedClassId = classId;
                    });
                  },
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  // 按钮行（仅编辑模式：保存修改 / 删除学生 / 取消编辑）
  Widget _buildButtonRow() {
    if (_editingStudent == null) return const SizedBox.shrink();
    return LayoutBuilder(
      builder: (context, constraints) {
        final isNarrow = constraints.maxWidth < 500;
        if (isNarrow) {
          return Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              SizedBox(
                width: constraints.maxWidth,
                child: ElevatedButton.icon(
                  onPressed: _saveEditStudent,
                  icon: const Icon(Icons.save),
                  label: const Text('保存修改'),
                  style: AppTheme.primaryButtonStyle,
                ),
              ),
              SizedBox(
                width: constraints.maxWidth,
                child: ElevatedButton.icon(
                  onPressed: _confirmDeleteEditingStudent,
                  icon: const Icon(Icons.delete_outline),
                  label: const Text('删除学生'),
                  style: AppTheme.dangerButtonStyle,
                ),
              ),
              SizedBox(
                width: constraints.maxWidth,
                child: OutlinedButton.icon(
                  onPressed: _clearEditPanel,
                  icon: const Icon(Icons.clear),
                  label: const Text('取消编辑'),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: AppTheme.textSecondary,
                    side: const BorderSide(color: AppTheme.borderMain),
                    padding: const EdgeInsets.symmetric(
                        horizontal: 16, vertical: 12),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                  ),
                ),
              ),
            ],
          );
        }
        return Row(
          children: [
            Expanded(
              child: ElevatedButton.icon(
                onPressed: _saveEditStudent,
                icon: const Icon(Icons.save),
                label: const Text('保存修改'),
                style: AppTheme.primaryButtonStyle,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: ElevatedButton.icon(
                onPressed: _confirmDeleteEditingStudent,
                icon: const Icon(Icons.delete_outline),
                label: const Text('删除学生'),
                style: AppTheme.dangerButtonStyle,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: OutlinedButton.icon(
                onPressed: _clearEditPanel,
                icon: const Icon(Icons.clear),
                label: const Text('取消编辑'),
                style: OutlinedButton.styleFrom(
                  foregroundColor: AppTheme.textSecondary,
                  side: const BorderSide(color: AppTheme.borderMain),
                  padding: const EdgeInsets.symmetric(
                      horizontal: 16, vertical: 12),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  // 学生表格
  Widget _buildStudentTable() {
    if (_selectedClassId == null) {
      return Container(
        padding: const EdgeInsets.all(24),
        decoration: BoxDecoration(
          color: const Color(0xFFF8FAFC),
          borderRadius: BorderRadius.circular(8),
        ),
        child: const Center(
          child:
              Text('请先选择班级', style: TextStyle(color: AppTheme.textSecondary)),
        ),
      );
    }

    if (_students.isEmpty) {
      return Container(
        padding: const EdgeInsets.all(24),
        decoration: BoxDecoration(
          color: const Color(0xFFF8FAFC),
          borderRadius: BorderRadius.circular(8),
        ),
        child: const Center(
          child:
              Text('该班级暂无学生', style: TextStyle(color: AppTheme.textSecondary)),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: ConstrainedBox(
            constraints: BoxConstraints(
              minWidth: MediaQuery.of(context).size.width - 64,
            ),
            child: DataTable(
              headingRowColor:
                  MaterialStateProperty.all(const Color(0xFFF8FAFC)),
              dataRowMinHeight: 48,
              dataRowMaxHeight: 56,
              columnSpacing: 24,
              horizontalMargin: 16,
              sortColumnIndex: _sortColumnIndex,
              sortAscending: _sortAscending,
              columns: [
                DataColumn(
                  label: const Text('姓名',
                      style:
                          TextStyle(fontWeight: FontWeight.w700, fontSize: 13)),
                  onSort: (index, _) => _sortStudents(
                      index, (student) => student['name']?.toString() ?? ''),
                ),
                DataColumn(
                  label: const Text('密码',
                      style:
                          TextStyle(fontWeight: FontWeight.w700, fontSize: 13)),
                  onSort: (index, _) => _sortStudents(index,
                      (student) => student['password']?.toString() ?? ''),
                ),
                DataColumn(
                  label: const Text('电脑名称',
                      style:
                          TextStyle(fontWeight: FontWeight.w700, fontSize: 13)),
                  onSort: (index, _) => _sortStudents(index,
                      (student) => student['computer_name']?.toString() ?? ''),
                ),
                DataColumn(
                  label: const Text('IP 地址',
                      style:
                          TextStyle(fontWeight: FontWeight.w700, fontSize: 13)),
                  onSort: (index, _) => _sortStudents(
                      index, (student) => student['ip']?.toString() ?? ''),
                ),
                DataColumn(
                  label: const Text('积分',
                      style:
                          TextStyle(fontWeight: FontWeight.w700, fontSize: 13)),
                  onSort: (index, _) => _sortStudents(
                      index, (student) => _studentPoints(student)),
                ),
                const DataColumn(
                    label: Text('班级',
                        style: TextStyle(
                            fontWeight: FontWeight.w700, fontSize: 13))),
                const DataColumn(
                    label: Text('操作',
                        style: TextStyle(
                            fontWeight: FontWeight.w700, fontSize: 13))),
              ],
              rows: _students.map((student) {
                final isEditing = _editingStudent != null &&
                    _editingStudent!['id'] == student['id'];
                return DataRow(
                    selected: isEditing,
                    onSelectChanged: (_) => _startEditStudent(student),
                    cells: [
                      DataCell(Text(student['name'] ?? '',
                          style: const TextStyle(fontSize: 13))),
                      DataCell(Text(student['password'] ?? '',
                          style: const TextStyle(fontSize: 13))),
                      DataCell(Text(student['computer_name'] ?? '',
                          style: const TextStyle(fontSize: 13))),
                      DataCell(Text(student['ip'] ?? '',
                          style: const TextStyle(fontSize: 13))),
                      DataCell(Text('${student['points'] ?? 0}',
                          style: const TextStyle(
                              fontSize: 13, fontWeight: FontWeight.w600))),
                      DataCell(Text(student['class_id'] ?? '',
                          style: const TextStyle(fontSize: 13))),
                      DataCell(Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          TextButton(
                            onPressed: () => _startEditStudent(student),
                            style: TextButton.styleFrom(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 8, vertical: 4),
                              minimumSize: Size.zero,
                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            ),
                            child: const Text('修改',
                                style: TextStyle(
                                    fontSize: 12, color: AppTheme.primaryBlue)),
                          ),
                          if (isEditing)
                            TextButton(
                              onPressed: () => _showDeleteConfirm(student),
                              style: TextButton.styleFrom(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 8, vertical: 4),
                                minimumSize: Size.zero,
                                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                              ),
                              child: const Text('删除',
                                  style: TextStyle(
                                      fontSize: 12, color: AppTheme.dangerRed)),
                            ),
                        ],
                      )),
                    ]);
              }).toList(),
            ),
          ),
        ),
      ],
    );
  }

  int _studentPoints(Map<String, dynamic> student) {
    final value = student['points'];
    return value is int ? value : int.tryParse(value?.toString() ?? '') ?? 0;
  }

  // ==================== 学生操作方法 ====================

  void _startEditStudent(Map<String, dynamic> student) {
    setState(() {
      _editingStudent = student;
      _editNameController.text = student['name'] ?? '';
      _editPasswordController.text = student['password'] ?? '';
      _editComputerController.text = student['computer_name'] ?? '';
      _editIpController.text = student['ip'] ?? '';
      _editPointsController.text = '${student['points'] ?? 0}';
      _editSelectedClassId = student['class_id'] ?? _selectedClassId;
    });

    // 异步用账本权威积分刷新输入框，避免把过期的显示值误当成目标值保存
    final studentId = student['id']?.toString() ?? '';
    if (studentId.isEmpty) return;
    _httpService
        .getStudentAuthoritativePoints(studentId, classId: _selectedClassId)
        .then((points) {
      if (!mounted || points == null) return;
      if (_editingStudent?['id']?.toString() != studentId) return;
      setState(() => _editPointsController.text = '$points');
    });
  }

  void _clearEditPanel() {
    setState(() {
      _editingStudent = null;
      _editNameController.clear();
      _editPasswordController.clear();
      _editComputerController.clear();
      _editIpController.clear();
      _editPointsController.clear();
      _editSelectedClassId = _selectedClassId;
    });
  }

  Future<void> _saveEditStudent() async {
    if (_editingStudent == null) return;

    final name = _editNameController.text.trim();
    final password = _editPasswordController.text.trim();
    final computerName = _editComputerController.text.trim();
    final ip = _editIpController.text.trim();
    final parsedPoints = int.tryParse(_editPointsController.text.trim()) ?? 0;
    final points = parsedPoints < 0 ? 0 : parsedPoints;
    final newClassId = _editSelectedClassId ?? _selectedClassId;

    if (name.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('姓名不能为空'), backgroundColor: Colors.red),
      );
      return;
    }

    if (newClassId == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('请选择班级'), backgroundColor: Colors.red),
      );
      return;
    }

    final oldClassId = _editingStudent!['class_id'] as String?;
    final studentId = _editingStudent!['id']?.toString() ?? '';

    // 以账本重算后的积分为基准，避免直接改 points 被后续成绩同步覆盖
    final oldAuthoritativePoints = await _httpService
            .getStudentAuthoritativePoints(studentId, classId: newClassId) ??
        _studentPoints(_editingStudent!);

    final updatedStudent = Map<String, dynamic>.from(_editingStudent!);
    updatedStudent['name'] = name;
    updatedStudent['password'] = password;
    updatedStudent['computer_name'] = computerName;
    updatedStudent['ip'] = ip;
    // 先保留账本当前值，积分变化在保存/跨班移动完成后通过「积分调整表」生效
    updatedStudent['points'] = oldAuthoritativePoints;
    updatedStudent['class_id'] = newClassId;

    // 跨班移动：单事务（旧班删除 + 新班写入）；同班保存走 UPSERT
    final isMovingClass = oldClassId != null && oldClassId != newClassId;
    final saved = isMovingClass
        ? await _httpService.moveStudentToClass(
            oldClassId: oldClassId,
            newClassId: newClassId,
            student: updatedStudent,
          )
        : await _httpService.saveStudentToClass(newClassId, updatedStudent);
    if (!saved) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
              content: Text('学生信息保存失败，请稍后重试'),
              backgroundColor: Colors.red),
        );
      }
      return;
    }
    // 写入已即时落库，这里仅同步缓存
    await _httpService.flushClassStudentsNow(newClassId);
    if (isMovingClass) {
      await _httpService.flushClassStudentsNow(oldClassId);
    }

    // 积分变化统一写入「积分调整表」并重算总积分。
    // 跨班移动时账本记录在新班级，必须在移动落盘后再计算调整量。
    if (isMovingClass || points != oldAuthoritativePoints) {
      final newAuthoritativePoints =
          await _httpService.getStudentAuthoritativePoints(studentId,
                  classId: newClassId) ??
              oldAuthoritativePoints;
      final pointsDelta = points - newAuthoritativePoints;
      if (pointsDelta != 0) {
        final result = await _httpService
            .updateStudentPoints(studentId, pointsDelta, classId: newClassId);
        if (result == null) {
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(
                content: Text('学生信息已保存，但积分调整失败，请重试'),
                backgroundColor: Colors.red,
              ),
            );
          }
        } else {
          await _httpService.flushClassStudentsNow(newClassId);
          AppLogger.log(
              '学生 $studentId 积分设置为 $points（调整量 $pointsDelta，结果 ${result['points']}）');
        }
      }
    }

    setState(() {
      _clearEditPanel();
      _loadStudents();
    });

    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('学生信息已更新'), backgroundColor: Colors.green),
      );
    }
  }

  void _showDeleteConfirm(Map<String, dynamic> student) {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('确认删除'),
        content: Text('确定删除学生 [${student['name']}]？此操作不可撤销。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          ElevatedButton(
            onPressed: () {
              Navigator.pop(ctx);
              _deleteStudent(student);
            },
            style: AppTheme.dangerButtonStyle,
            child: const Text('确定删除'),
          ),
        ],
      ),
    );
  }

  void _confirmDeleteEditingStudent() {
    final student = _editingStudent;
    if (student == null) return;
    _showDeleteConfirm(student);
  }


  Future<void> _deleteStudent(Map<String, dynamic> student) async {
    final classId = student['class_id'] as String? ?? _selectedClassId;
    if (classId == null) return;

    // 复制一份再修改，避免写库失败时缓存已被提前删除
    final students = _httpService
        .loadClassStudents(classId)
        .map((s) => Map<String, dynamic>.from(s))
        .where((s) => s['id'] != student['id'])
        .toList();

    final success = await _httpService.replaceClassStudents(classId, students);
    if (!success) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
              content: Text('学生删除后班级数据保存失败'), backgroundColor: Colors.red),
        );
      }
      return;
    }
    // 写入已即时落库，这里仅同步缓存
    await _httpService.flushClassStudentsNow(classId);

    if (_editingStudent != null && _editingStudent!['id'] == student['id']) {
      _clearEditPanel();
    }

    setState(() {
      _loadStudents();
    });

    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
            content: Text('已删除学生 ${student['name']}'),
            backgroundColor: Colors.green),
      );
    }
  }

  // ==================== 删除班级（v053） ====================

  /// 删除班级二次确认
  ///
  /// 文案要如实说明：会先备份、备份不展示、删除后无法从界面恢复。
  void _confirmDeleteClass(String classId, int studentCount) {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('确认删除班级'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('确定删除班级 [$classId]？'),
            const SizedBox(height: 8),
            Text(
              '该班级共 $studentCount 名学生，删除后学生名单、成绩、'
              '打字记录、积分与错题会一起清除，界面上无法恢复。',
              style: const TextStyle(fontSize: 13),
            ),
            const SizedBox(height: 8),
            const Text(
              '删除前会自动为该班级生成一份数据备份（保存在程序目录的 '
              'class_backup 文件夹，不在界面显示）。',
              style: TextStyle(fontSize: 13, color: Color(0xFF64748B)),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: AppTheme.dangerButtonStyle,
            child: const Text('备份并删除'),
          ),
        ],
      ),
    ).then((confirmed) {
      if (confirmed == true) _deleteClass(classId);
    });
  }

  Future<void> _deleteClass(String classId) async {
    if (_deletingClassId != null) return;
    setState(() => _deletingClassId = classId);
    try {
      final backupPath = await _httpService.deleteClassWithBackup(classId);
      if (!mounted) return;

      if (backupPath == null) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('删除失败：班级数据备份没能生成，已保留原有数据'),
            backgroundColor: Colors.red,
          ),
        );
        return;
      }

      setState(() {
        _allClassIds = _allClassIds.where((id) => id != classId).toList();
        if (_selectedClassId == classId) {
          _selectedClassId = null;
          _students = [];
        }
      });
      await _loadClassData();
      if (!mounted) return;
      setState(() {});
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('已删除班级 $classId（数据已备份）'),
          backgroundColor: const Color(0xFF10B981),
        ),
      );
    } finally {
      if (mounted) setState(() => _deletingClassId = null);
    }
  }

  // ==================== 通用组件 ====================
  Widget _buildDropdown<T>({
    required T? value,
    required String hint,
    required List<T> items,
    required String Function(T) itemLabel,
    required ValueChanged<T?> onChanged,
  }) {
    return Container(
      decoration: BoxDecoration(
        color: const Color(0xFFF8FAFC),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: const Color(0xFFE2E8F0)),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 12),
      child: DropdownButton<T>(
        value: value,
        hint: Text(hint,
            style:
                const TextStyle(fontSize: 13, color: AppTheme.textSecondary)),
        isExpanded: true,
        underline: const SizedBox(),
        icon: const Icon(Icons.arrow_drop_down, color: AppTheme.primaryBlue),
        menuMaxHeight: 250,
        items: items
            .map((item) => DropdownMenuItem<T>(
                  value: item,
                  child: Text(itemLabel(item),
                      style: const TextStyle(fontSize: 13)),
                ))
            .toList(),
        onChanged: onChanged,
      ),
    );
  }

  // ==================== Tab 3: 积分兑换 ====================

  void _loadPointsExchangeData() {
    final config = _httpService.pointsExchangeConfig;
    setState(() {
      _exchangeItems = List<Map<String, dynamic>>.from(
          (config['items'] as List<dynamic>? ?? [])
              .map((e) => Map<String, dynamic>.from(e as Map)));
      _exchangeRecords = List<Map<String, dynamic>>.from(
          (config['exchange_records'] as List<dynamic>? ?? [])
              .map((e) => Map<String, dynamic>.from(e as Map)));
    });
  }

  Widget _buildPointsExchangeTab() {
    return SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // 商品管理
          Container(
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
                    const Icon(Icons.card_giftcard,
                        size: 20, color: Color(0xFF8B5CF6)),
                    const SizedBox(width: 8),
                    const Text('兑换商品',
                        style: TextStyle(
                            fontWeight: FontWeight.w700,
                            fontSize: 16,
                            color: AppTheme.textPrimary)),
                    const Spacer(),
                    ElevatedButton.icon(
                      onPressed: () => _showEditItemDialog(null),
                      icon: const Icon(Icons.add, size: 18),
                      label: const Text('添加商品'),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: const Color(0xFF8B5CF6),
                        foregroundColor: Colors.white,
                        padding: const EdgeInsets.symmetric(
                            horizontal: 16, vertical: 8),
                        shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(8)),
                      ),
                    ),
                    const SizedBox(width: 8),
                    // 时间筛选按钮
                    ElevatedButton.icon(
                      onPressed: _showFilterDatePicker,
                      icon: const Icon(Icons.filter_list, size: 18),
                      label: Text(_filterDate != null
                          ? '${_filterDate!.year}/${_filterDate!.month}/${_filterDate!.day}'
                          : '筛选'),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: _filterDate != null
                            ? const Color(0xFF10B981)
                            : Colors.grey[600],
                        foregroundColor: Colors.white,
                        padding: const EdgeInsets.symmetric(
                            horizontal: 12, vertical: 8),
                        shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(8)),
                      ),
                    ),
                    const SizedBox(width: 8),
                    IconButton(
                      onPressed: () async {
                        await Future.delayed(const Duration(milliseconds: 300));
                        _loadPointsExchangeData();
                        if (mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(
                                content: Text('已刷新'),
                                backgroundColor: Colors.green),
                          );
                        }
                      },
                      icon: const Icon(Icons.refresh, size: 20),
                      tooltip: '刷新',
                    ),
                  ],
                ),
                const SizedBox(height: 16),
                if (_exchangeItems.isEmpty)
                  Container(
                    padding: const EdgeInsets.all(32),
                    decoration: BoxDecoration(
                        color: const Color(0xFFF8FAFC),
                        borderRadius: BorderRadius.circular(12)),
                    child: const Center(
                        child: Text('暂无兑换商品，点击"添加商品"创建',
                            style: TextStyle(color: AppTheme.textSecondary))),
                  )
                else
                  Wrap(
                      spacing: 12,
                      runSpacing: 12,
                      children: _exchangeItems
                          .map((item) => SizedBox(
                                width: 140,
                                child: _buildExchangeItemCard(item),
                              ))
                          .toList()),
              ],
            ),
          ),
          const SizedBox(height: 16),
          // 兑换记录
          Container(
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
                    const Icon(Icons.history,
                        size: 20, color: Color(0xFF10B981)),
                    const SizedBox(width: 8),
                    const Text('兑换记录',
                        style: TextStyle(
                            fontWeight: FontWeight.w700,
                            fontSize: 16,
                            color: AppTheme.textPrimary)),
                    const Spacer(),
                    // 显示筛选状态
                    if (_filterDate != null) ...[
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 8, vertical: 4),
                        decoration: BoxDecoration(
                          color: const Color(0xFF10B981).withAlpha(26),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                                '筛选: ${_filterDate!.year}/${_filterDate!.month}/${_filterDate!.day}',
                                style: const TextStyle(
                                    fontSize: 12,
                                    color: Color(0xFF10B981),
                                    fontWeight: FontWeight.w600)),
                            const SizedBox(width: 4),
                            GestureDetector(
                              onTap: _clearFilter,
                              child: const Icon(Icons.close,
                                  size: 14, color: Color(0xFF10B981)),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                    ],
                    Text('共 ${_getFilteredRecords().length} 条',
                        style: const TextStyle(
                            fontSize: 13, color: AppTheme.textSecondary)),
                  ],
                ),
                const SizedBox(height: 16),
                if (_getFilteredRecords().isEmpty)
                  Container(
                    padding: const EdgeInsets.all(24),
                    decoration: BoxDecoration(
                        color: const Color(0xFFF8FAFC),
                        borderRadius: BorderRadius.circular(12)),
                    child: Center(
                        child: Text(
                            _filterDate != null ? '该日期暂无兑换记录' : '暂无兑换记录',
                            style: const TextStyle(
                                color: AppTheme.textSecondary))),
                  )
                else
                  ..._getFilteredRecords()
                      .reversed
                      .take(20)
                      .map((record) => ListTile(
                            dense: true,
                            leading: const Icon(Icons.redeem,
                                size: 18, color: Color(0xFF8B5CF6)),
                            title: Text(
                                '${record['student_name'] ?? ''} 兑换了 ${record['item_name'] ?? ''}'),
                            subtitle: Text(
                                '消耗 ${record['points_cost'] ?? 0} 积分 · ${_formatTime(record['exchange_time'] ?? '')}'),
                          )),
              ],
            ),
          ),
        ],
      ),
    );
  }

  String _formatTime(String isoTime) {
    try {
      final dt = DateTime.parse(isoTime);
      return '${dt.month}/${dt.day} ${dt.hour}:${dt.minute.toString().padLeft(2, '0')}';
    } catch (_) {
      return isoTime;
    }
  }

  /// 显示日期选择器
  void _showFilterDatePicker() async {
    final picked = await showDatePicker(
      context: context,
      initialDate: _filterDate ?? DateTime.now(),
      firstDate: DateTime(2020),
      lastDate: DateTime.now().add(const Duration(days: 365)),
      locale: const Locale('zh', 'CN'),
      builder: (context, child) {
        return Theme(
          data: Theme.of(context).copyWith(
            colorScheme: const ColorScheme.light(
              primary: Color(0xFF8B5CF6),
              onPrimary: Colors.white,
              surface: Colors.white,
              onSurface: Color(0xFF1F2937),
            ),
          ),
          child: child!,
        );
      },
    );
    if (picked != null) {
      setState(() {
        _filterDate = picked;
      });
    }
  }

  /// 获取筛选后的兑换记录
  List<Map<String, dynamic>> _getFilteredRecords() {
    if (_filterDate == null) {
      return _exchangeRecords;
    }
    return _exchangeRecords.where((record) {
      final isoTime = record['exchange_time'] as String? ?? '';
      if (isoTime.isEmpty) return false;
      try {
        final dt = DateTime.parse(isoTime);
        return dt.year == _filterDate!.year &&
            dt.month == _filterDate!.month &&
            dt.day == _filterDate!.day;
      } catch (_) {
        return false;
      }
    }).toList();
  }

  /// 清除筛选
  void _clearFilter() {
    setState(() {
      _filterDate = null;
    });
  }

  Widget _buildExchangeItemCard(Map<String, dynamic> item) {
    final enabled = item['enabled'] as bool? ?? true;
    final stock = item['stock'] as int? ?? -1;
    final pointsCost = item['points_cost'] as int? ?? 0;
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: enabled ? Colors.white : const Color(0xFFFEE2E2),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
            color: enabled ? const Color(0xFFE2E8F0) : const Color(0xFFFECACA)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          // 名称
          Text(item['name'] ?? '',
              style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 14),
              textAlign: TextAlign.center,
              maxLines: 1,
              overflow: TextOverflow.ellipsis),
          // 积分
          const SizedBox(height: 6),
          Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
              decoration: BoxDecoration(
                  color: const Color(0xFF8B5CF6).withAlpha(26),
                  borderRadius: BorderRadius.circular(8)),
              child: Text('$pointsCost 积分',
                  style: const TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: Color(0xFF8B5CF6)))),
          // 库存
          const SizedBox(height: 4),
          if (stock != -1)
            Text('库存: $stock',
                style: const TextStyle(
                    fontSize: 11, color: AppTheme.textSecondary))
          else
            const Text('库存: 不限',
                style: TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
          if (!enabled)
            Container(
                margin: const EdgeInsets.only(top: 4),
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                    color: Colors.orange.withAlpha(26),
                    borderRadius: BorderRadius.circular(6)),
                child: const Text('已下架',
                    style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: Colors.orange))),
          // 操作按钮
          const SizedBox(height: 8),
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              IconButton(
                  onPressed: () => _showEditItemDialog(item),
                  icon: const Icon(Icons.edit_outlined,
                      size: 18, color: AppTheme.primaryBlue),
                  tooltip: '编辑',
                  padding: EdgeInsets.zero,
                  constraints:
                      const BoxConstraints(minWidth: 32, minHeight: 32)),
              IconButton(
                  onPressed: () => _toggleItemEnabled(item),
                  icon: Icon(
                      enabled
                          ? Icons.visibility_off_outlined
                          : Icons.visibility_outlined,
                      size: 18,
                      color: enabled ? Colors.orange : Colors.green),
                  tooltip: enabled ? '下架' : '上架',
                  padding: EdgeInsets.zero,
                  constraints:
                      const BoxConstraints(minWidth: 32, minHeight: 32)),
              IconButton(
                  onPressed: () => _deleteExchangeItem(item),
                  icon: const Icon(Icons.delete_outline,
                      size: 18, color: AppTheme.dangerRed),
                  tooltip: '删除',
                  padding: EdgeInsets.zero,
                  constraints:
                      const BoxConstraints(minWidth: 32, minHeight: 32)),
            ],
          ),
        ],
      ),
    );
  }

  void _showEditItemDialog(Map<String, dynamic>? item) {
    _itemNameController.text = item?['name'] ?? '';
    _itemPointsController.text = '${item?['points_cost'] ?? 10}';
    _itemStockController.text = '${item?['stock'] ?? -1}';
    showDialog(
        context: context,
        builder: (ctx) => AlertDialog(
              title: Text(item != null ? '编辑商品' : '添加商品'),
              content: SizedBox(
                  width: 400,
                  child: Column(mainAxisSize: MainAxisSize.min, children: [
                    TextField(
                        controller: _itemNameController,
                        decoration: const InputDecoration(labelText: '商品名称 *')),
                    const SizedBox(height: 12),
                    TextField(
                        controller: _itemPointsController,
                        decoration: const InputDecoration(labelText: '所需积分'),
                        keyboardType: TextInputType.number),
                    const SizedBox(height: 12),
                    TextField(
                        controller: _itemStockController,
                        decoration:
                            const InputDecoration(labelText: '库存 (-1为不限)'),
                        keyboardType: TextInputType.number),
                  ])),
              actions: [
                TextButton(
                    onPressed: () => Navigator.pop(ctx),
                    child: const Text('取消')),
                ElevatedButton(
                  onPressed: () {
                    Navigator.pop(ctx);
                    _saveExchangeItem(item);
                  },
                  style: ElevatedButton.styleFrom(
                      backgroundColor: const Color(0xFF8B5CF6),
                      foregroundColor: Colors.white),
                  child: const Text('保存'),
                ),
              ],
            ));
  }

  void _saveExchangeItem(Map<String, dynamic>? original) {
    final name = _itemNameController.text.trim();
    if (name.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('商品名称不能为空'), backgroundColor: Colors.red),
      );
      return;
    }
    final pointsCost = int.tryParse(_itemPointsController.text.trim()) ?? 10;
    final stock = int.tryParse(_itemStockController.text.trim()) ?? -1;
    final newItem = {
      'id': original?['id'] ?? DateTime.now().millisecondsSinceEpoch,
      'name': name,
      'points_cost': pointsCost,
      'stock': stock,
      'enabled': original?['enabled'] ?? true,
    };

    setState(() {
      if (original != null) {
        final idx = _exchangeItems.indexWhere((i) => i['id'] == original['id']);
        if (idx != -1) _exchangeItems[idx] = newItem;
      } else {
        _exchangeItems.add(newItem);
      }
    });
    _savePointsExchangeConfig();

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
          content: Text(original != null ? '商品已更新' : '商品已添加'),
          backgroundColor: Colors.green),
    );
  }

  void _toggleItemEnabled(Map<String, dynamic> item) {
    setState(() {
      item['enabled'] = !(item['enabled'] as bool? ?? true);
    });
    _savePointsExchangeConfig();
  }

  void _deleteExchangeItem(Map<String, dynamic> item) {
    showDialog(
        context: context,
        builder: (ctx) => AlertDialog(
              title: const Text('确认删除'),
              content: Text('确定删除商品 [${item['name']}]？'),
              actions: [
                TextButton(
                    onPressed: () => Navigator.pop(ctx),
                    child: const Text('取消')),
                ElevatedButton(
                  onPressed: () {
                    Navigator.pop(ctx);
                    setState(() {
                      _exchangeItems.removeWhere((i) => i['id'] == item['id']);
                    });
                    _savePointsExchangeConfig();
                  },
                  style: AppTheme.dangerButtonStyle,
                  child: const Text('删除'),
                ),
              ],
            ));
  }

  Future<void> _savePointsExchangeConfig() async {
    final config = {
      'items': _exchangeItems,
      'exchange_records': _exchangeRecords,
    };
    // 写入 SQLite（内部会刷新 pointsExchangeConfig 快照）
    try {
      await _httpService.replaceExchangeConfig(config);
    } catch (e) {
      AppLogger.log('保存积分兑换配置失败: $e');
    }
    _loadPointsExchangeData();
  }

  Widget _buildTextField(TextEditingController controller, String label) {
    return TextField(
      controller: controller,
      decoration: InputDecoration(
        labelText: label,
        border: const OutlineInputBorder(
          borderRadius: BorderRadius.zero,
        ),
        enabledBorder: const OutlineInputBorder(
          borderRadius: BorderRadius.zero,
          borderSide: BorderSide(color: Color(0xFFE2E8F0)),
        ),
        focusedBorder: const OutlineInputBorder(
          borderRadius: BorderRadius.zero,
          borderSide: BorderSide(color: AppTheme.primaryBlue, width: 2),
        ),
        contentPadding:
            const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
      ),
      style: const TextStyle(fontSize: 13),
    );
  }
}
