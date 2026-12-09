import 'package:flutter/widgets.dart';

/// 动画时长控制：支持「减少动态效果」全局开关。
///
/// 实现方式：把动画时长封装为 [A7Motion]，由它根据
/// `AppState.reduceMotion` 决定实际时长——开启「减少动态效果」时
/// 所有时长降为 [Duration.zero]，动画立即跳到终态。
///
/// 同时配合 `MediaQuery.disableAnimations`，让 Material 框架自身的
/// 隐式动画（路由过渡、开关、涟漪等）也一并关闭。
extension A7Motion on BuildContext {
  /// 当前是否处于「减少动态效果」模式。
  bool get reduceMotion => a7ReduceMotion;

  /// 动画时长：[duration] 在减少动态效果时降为 0。
  Duration motion(Duration duration) =>
      a7ReduceMotion ? Duration.zero : duration;
}

/// 动画开关的全局状态。
///
/// 由 `AppState` 在构建时同步（见 `A7App.build`）。
/// 用全局变量而非 InheritedWidget 是因为动画时长需要在
/// `build` 方法中直接读取，传递 InheritedWidget 会显著增加复杂度。
class A7MotionConfig {
  const A7MotionConfig._();

  /// 是否开启减少动态效果。
  static bool reduceMotion = false;

  /// 设置全局开关。
  static void setReduceMotion(bool v) {
    reduceMotion = v;
  }
}

/// 便捷读取：动画时长工具需要知道当前状态。
bool get a7ReduceMotion => A7MotionConfig.reduceMotion;
