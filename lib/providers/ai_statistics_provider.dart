import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;

import '../models/ai_statistics_model.dart';
import '../utils/app_logger.dart';

/// AI 使用统计 Provider（教师端「统计 → AI 助手」Tab）
///
/// 班级与日期筛选复用统计页顶部的共享筛选（与课堂小测 / 中文打字 /
/// 英文打字同一套控件），本 Provider 只负责按给定条件请求统计接口。
class AiStatisticsProvider extends ChangeNotifier {
  static const String _baseUrl = 'http://localhost:20020/api';

  AiStats _stats = AiStats.empty;
  bool _isLoading = false;
  String? _error;

  String? _lastClassId;
  DateTimeRange? _lastDateRange;

  AiStats get stats => _stats;
  bool get isLoading => _isLoading;
  String? get error => _error;

  /// 按班级 / 日期范围加载统计
  ///
  /// [classId] 为空表示全部班级；[dateRange] 为空表示「全部日期」
  /// （与统计页日期筛选的语义一致）。
  Future<void> load({String? classId, DateTimeRange? dateRange}) async {
    _lastClassId = classId;
    _lastDateRange = dateRange;
    _isLoading = true;
    _error = null;
    notifyListeners();

    try {
      final params = <String, String>{};
      if (classId != null && classId.isNotEmpty) {
        params['class_id'] = classId;
      }
      if (dateRange == null) {
        // 「全部日期」：与统计页日期筛选语义一致
        params['days'] = '0';
      } else {
        // 后端使用左闭右开区间，结束日期 +1 天
        final start = DateTime(dateRange.start.year, dateRange.start.month,
            dateRange.start.day);
        final end = DateTime(dateRange.end.year, dateRange.end.month,
                dateRange.end.day)
            .add(const Duration(days: 1));
        params['start'] = start.toIso8601String();
        params['end'] = end.toIso8601String();
      }

      final uri = Uri.parse('$_baseUrl/ai/stats')
          .replace(queryParameters: params);

      final response =
          await http.get(uri).timeout(const Duration(seconds: 10));
      if (response.statusCode != 200) {
        _error = '服务器返回错误: ${response.statusCode}';
      } else {
        final data = json.decode(response.body);
        if (data is Map && data['success'] == true) {
          _stats = AiStats.fromJson(Map<String, dynamic>.from(data));
        } else {
          _error = (data is Map ? data['error']?.toString() : null) ?? '加载失败';
        }
      }
    } catch (e) {
      _error = '连接服务器失败: $e';
      AppLogger.log('加载 AI 统计失败: $e');
    }

    _isLoading = false;
    notifyListeners();
  }

  /// 按最近一次筛选条件刷新
  Future<void> refresh() =>
      load(classId: _lastClassId, dateRange: _lastDateRange);
}