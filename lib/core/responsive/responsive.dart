import 'package:flutter/material.dart';

enum DeviceForm { desktop, tablet, phone }

extension DeviceFormX on DeviceForm {
  bool get isDesktop => this == DeviceForm.desktop;
  bool get isTablet => this == DeviceForm.tablet;
  bool get isPhone => this == DeviceForm.phone;

  /// 原型断点：desktop ≥ 1100，tablet 700–1099，phone < 700。
  static DeviceForm fromWidth(double w) {
    if (w >= 1100) return DeviceForm.desktop;
    if (w >= 700) return DeviceForm.tablet;
    return DeviceForm.phone;
  }
}

/// 响应式构建器：等价于原型的 `@container app` 容器查询。
class ResponsiveBuilder extends StatelessWidget {
  final Widget Function(BuildContext context, DeviceForm form) builder;

  const ResponsiveBuilder({
    super.key,
    required this.builder,
  });

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (context, constraints) {
      return builder(context, DeviceFormX.fromWidth(constraints.maxWidth));
    });
  }
}

/// 断点常量（与原型 CSS 保持一致）。
class Breakpoints {
  const Breakpoints._();
  static const double tablet = 700;
  static const double desktop = 1100;
}
