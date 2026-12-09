import 'package:flutter/material.dart';

class WizardStep {
  final String title;
  final String sub;

  /// 步骤主体构建器。
  final Widget Function(
          BuildContext context, WizardValues values, SetStateCallback onChanged)
      body;

  /// 下一步按钮文案；null 表示该步骤为结果页（显示「完成」）。
  final String? next;

  /// 是否为结果步骤。
  final bool result;

  /// 是否为进度步骤（执行中）。
  final bool progress;

  /// 是否为确认步骤（执行前二次确认）。
  final bool confirm;

  /// 该步骤只是「功能未开放」的说明页。
  ///
  /// 关闭时不能提示「XX 完成」——否则等于伪造了一次成功。
  final bool unavailable;

  /// 运行期判定当前环境是否处于降级态（如 Web 端无文件系统）。
  ///
  /// 与 [unavailable] 同样只影响收尾提示与按钮文案。
  final bool Function(WizardValues values)? unavailableWhen;

  /// 点「下一步 / 保存」时先把表单值落地（真正写状态）。
  ///
  /// 用于偏好设置这类「步骤本身就是提交动作」的向导——
  /// 之前这类向导只在结果页显示「已保存」，实际什么都没写。
  final void Function(BuildContext context, WizardValues values)? onAdvance;

  /// 进入下一步前校验；false 时宿主阻止前进并显示 [blockedHint]。
  final bool Function(WizardValues values)? canAdvance;
  final String Function(WizardValues values)? blockedHint;

  /// 确认步骤的自定义执行入口；为空时使用现有归档任务执行器。
  final Future<void> Function(BuildContext context, WizardValues values)?
      onConfirm;

  const WizardStep({
    required this.title,
    required this.sub,
    required this.body,
    this.next,
    this.result = false,
    this.progress = false,
    this.confirm = false,
    this.unavailable = false,
    this.unavailableWhen,
    this.onAdvance,
    this.canAdvance,
    this.blockedHint,
    this.onConfirm,
  });
}

/// 向导状态回调（用于触发重绘）。
typedef SetStateCallback = VoidCallback;

/// 向导字段值容器：对应原型的 `wz.vals`。
class WizardValues {
  final Map<String, String> _values;
  final Map<String, int> _segments;
  final Map<String, List<bool>> _checks;
  final Map<String, double> _ranges;

  /// 多路径字段（如「归档文件（可多选）」）。
  final Map<String, List<String>> _paths;

  WizardValues()
      : _values = {},
        _segments = {},
        _checks = {},
        _ranges = {},
        _paths = {};

  String? get(String id) => _values[id];
  int? segment(String id) => _segments[id];
  List<bool> checks(String id) => _checks[id] ?? const [];
  double? range(String id) => _ranges[id];

  /// 多路径字段的取值列表。
  List<String> paths(String id) => _paths[id] ?? const [];

  /// 多路径字段的首项（单路径场景的快捷读取）。
  String? path(String id) {
    final l = _paths[id];
    return (l == null || l.isEmpty) ? null : l.first;
  }

  void setValue(String id, String v) => _values[id] = v;

  /// 读取多选值；首次访问时用声明里的默认值初始化。
  ///
  /// 之前直接把 `_checks[id]` 当成「全 false」，导致规格里写的
  /// `('保留目录结构', ..., true)` 完全不生效，用户一进入就是未勾选。
  List<bool> checksWithDefaults(String id, List<bool> defaults) {
    final list = _checks[id];
    if (list == null) {
      _checks[id] = List<bool>.of(defaults);
      return _checks[id]!;
    }
    // 补齐长度（后续版本新增条目时也不越界）
    while (list.length < defaults.length) {
      list.add(defaults[list.length]);
    }
    return list;
  }

  /// 读取某个多选项，缺失时返回 [fallback]。
  bool checkOr(String id, int index, bool fallback) {
    final list = _checks[id];
    if (list == null || index >= list.length) return fallback;
    return list[index];
  }

  /// 设置多路径字段。
  void setPaths(String id, List<String> v) => _paths[id] = v;
  void setSegment(String id, int i) => _segments[id] = i;
  void setCheck(String id, int i, bool v) {
    final list = _checks.putIfAbsent(id, () => <bool>[]);
    while (list.length <= i) {
      list.add(false);
    }
    list[i] = v;
  }

  void setRange(String id, double v) => _ranges[id] = v;

  void reset() {
    _values.clear();
    _segments.clear();
    _checks.clear();
    _ranges.clear();
    _paths.clear();
  }

  /// 便捷读取：分段的文案。
  String segmentText(String id, List<String> options) {
    final i = _segments[id] ?? 0;
    return options[i];
  }
}

/// 向导规格：对应原型 `wizardFor(name)` 的返回对象。
class WizardSpec {
  final String name;
  final int cplx; // 1=单步 2=向导 3=完整
  final String sub;
  final List<WizardStep> steps;

  const WizardSpec({
    required this.name,
    required this.cplx,
    required this.sub,
    required this.steps,
  });

  String get cplxLabel => const ['单步', '向导', '完整'][cplx - 1];
}
