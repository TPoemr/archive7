import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/theme/theme_extension.dart';
import '../icons/a7_icons.dart';

/// 自绘窗口控制（Linux 桌面端无边框模式）。
///
/// 背景：应用自带完整顶栏，若再叠加系统装饰会出现两条标题栏。
/// 这里关闭系统装饰（见 `linux/my_application.cc`），改由 Flutter 绘制
/// 最小化 / 最大化 / 关闭按钮，并通过 `a7/window` 通道驱动 GTK。
///
/// 其他平台（Windows / 鸿蒙 / Web）保持系统原生标题栏，不显示这些控件。
class WindowChrome {
  const WindowChrome._();

  static const MethodChannel _channel = MethodChannel('a7/window');

  /// 当前平台是否使用自绘窗口控件。
  static bool get supported =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.linux;

  static Future<void> minimize() => _invoke('minimize');

  static Future<void> toggleMaximize() => _invoke('toggleMaximize');

  static Future<void> close() => _invoke('close');

  /// 开始拖动窗口（鼠标按下时调用）。
  ///
  /// 原生侧记录按下时的指针与窗口位置，之后由 [moveTo] 按增量移动。
  static Future<void> beginMove() => _invoke('beginMove');

  /// 拖动过程中：按当前指针位置移动窗口。
  static Future<void> moveTo() => _invoke('moveTo');

  /// 结束拖动。
  static Future<void> endMove() => _invoke('endMove');

  /// 从指定边缘开始缩放窗口。
  ///
  /// [edge] 取值：north / south / east / west / northWest / northEast /
  /// southWest / southEast。
  static Future<void> beginResize(String edge) =>
      _channel.invokeMethod<void>('beginResize', edge);

  /// 缩放过程中：按当前指针位置调整窗口尺寸。
  static Future<void> resizeTo() => _invoke('resizeTo');

  /// 结束缩放。
  static Future<void> endResize() => _invoke('endResize');

  static Future<bool> isMaximized() async {
    try {
      return await _channel.invokeMethod<bool>('isMaximized') ?? false;
    } catch (_) {
      return false;
    }
  }

  /// 更新窗口标题（任务栏 / 窗口管理器显示用）。
  static Future<void> setTitle(String title) =>
      _channel.invokeMethod<void>('setTitle', title);

  static Future<void> _invoke(String method) async {
    if (!supported) return;
    try {
      await _channel.invokeMethod<void>(method);
    } catch (_) {
      // 通道不可用（如非 Linux 构建）时静默降级，不影响主流程
    }
  }
}

/// 可拖动窗口的区域。
///
/// 用 [Listener] 在鼠标按下瞬间通知 GTK 启动拖动——GTK 要求拖动从
/// 按键按下开始，若等 Flutter 识别出滑动手势再启动，窗口会先跳动一下。
class WindowDragArea extends StatelessWidget {
  final Widget child;
  final bool showMoveCursor;

  const WindowDragArea({
    super.key,
    this.child = const SizedBox.shrink(),
    this.showMoveCursor = true,
  });

  @override
  Widget build(BuildContext context) {
    if (!WindowChrome.supported) return child;
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (e) {
        if (e.kind == PointerDeviceKind.mouse &&
            e.buttons == kPrimaryMouseButton) {
          WindowChrome.beginMove();
        }
      },
      onPointerMove: (e) {
        if (e.buttons == kPrimaryMouseButton) WindowChrome.moveTo();
      },
      onPointerUp: (_) => WindowChrome.endMove(),
      onPointerCancel: (_) => WindowChrome.endMove(),
      child: showMoveCursor
          ? MouseRegion(cursor: SystemMouseCursors.move, child: child)
          : child,
    );
  }
}

/// 自绘的窗口按钮组（最小化 / 最大化 / 关闭）。
class A7WindowButtons extends StatefulWidget {
  const A7WindowButtons({super.key});

  @override
  State<A7WindowButtons> createState() => _A7WindowButtonsState();
}

class _A7WindowButtonsState extends State<A7WindowButtons> {
  bool _maximized = false;

  @override
  void initState() {
    super.initState();
    if (!WindowChrome.supported) return;
    // 首帧之后再查询：首帧期间平台通道尚未就绪，调用可能拿不到回包。
    //
    // 最大化状态按需查询（点击最大化后刷新），不做周期性轮询——
    // 既省开销，也避免平台通道消息与界面重建互相干扰。
    Future<void>.delayed(const Duration(milliseconds: 400), _refresh);
  }

  Future<void> _refresh() async {
    final v = await WindowChrome.isMaximized();
    if (!mounted || v == _maximized) return;
    setState(() => _maximized = v);
  }

  @override
  Widget build(BuildContext context) {
    if (!WindowChrome.supported) return const SizedBox.shrink();
    final a7 = context.a7;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        _btn(context, a7,
            icon: A7Icons.minus, tooltip: '最小化', onTap: WindowChrome.minimize),
        _btn(
          context,
          a7,
          icon: _maximized ? null : A7Icons.maximize,
          customIcon: _maximized ? const _RestoreGlyph() : null,
          tooltip: _maximized ? '还原' : '最大化',
          onTap: () async {
            await WindowChrome.toggleMaximize();
            // 立即刷新一次，避免等待下一个轮询周期
            Future.delayed(const Duration(milliseconds: 120), _refresh);
          },
        ),
        _btn(context, a7,
            icon: A7Icons.x,
            tooltip: '关闭',
            onTap: WindowChrome.close,
            danger: true),
      ],
    );
  }

  Widget _btn(
    BuildContext context,
    A7Theme a7, {
    required String? icon,
    Widget? customIcon,
    required String tooltip,
    required VoidCallback onTap,
    bool danger = false,
  }) {
    return Tooltip(
      message: tooltip,
      waitDuration: const Duration(milliseconds: 500),
      child: A7WindowButton(
        icon: icon,
        customIcon: customIcon,
        danger: danger,
        onTap: onTap,
      ),
    );
  }
}

/// 单个窗口按钮（带 hover / 危险色反馈）。
class A7WindowButton extends StatefulWidget {
  final String? icon;
  final Widget? customIcon;
  final VoidCallback onTap;
  final bool danger;

  const A7WindowButton({
    super.key,
    required this.icon,
    this.customIcon,
    required this.onTap,
    this.danger = false,
  });

  @override
  State<A7WindowButton> createState() => _A7WindowButtonState();
}

class _A7WindowButtonState extends State<A7WindowButton> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    const dangerBg = Color(0xFFE24B4A);
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: Container(
          width: 40,
          height: 30,
          alignment: Alignment.center,
          color: _hover
              ? (widget.danger ? dangerBg : a7.soft)
              : Colors.transparent,
          child: widget.customIcon ??
              A7Icon(
                widget.icon ?? '',
                size: 13,
                color: widget.danger && _hover
                    ? Colors.white
                    : (widget.danger ? a7.t3 : a7.t2),
              ),
        ),
      ),
    );
  }
}

/// 「还原」图标：两个错位方框（最大化后的还原状态）。
class _RestoreGlyph extends StatelessWidget {
  const _RestoreGlyph();

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    return SizedBox(
      width: 13,
      height: 13,
      child: CustomPaint(painter: _RestorePainter(a7.t2)),
    );
  }
}

class _RestorePainter extends CustomPainter {
  final Color color;
  const _RestorePainter(this.color);

  @override
  void paint(Canvas canvas, Size size) {
    final p = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.1;
    // 后层方框
    canvas.drawRect(Rect.fromLTWH(0, 0, size.width - 3, size.height - 3), p);
    // 前层方框
    canvas.drawRect(
      Rect.fromLTWH(3, 3, size.width - 3, size.height - 3),
      p,
    );
  }

  @override
  bool shouldRepaint(_RestorePainter old) => old.color != color;
}

/// 窗口边缘缩放热区。
///
/// 无边框窗口在 GNOME 下没有鼠标边缘缩放，这里补一条透明热区，
/// 按下即让 GTK 接管缩放拖动。用法：在 Stack 里用 [Positioned] 指定边与厚度。
class WindowResizeHandle extends StatelessWidget {
  final String edge;

  const WindowResizeHandle({super.key, required this.edge});

  @override
  Widget build(BuildContext context) {
    if (!WindowChrome.supported) return const SizedBox.shrink();
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (e) {
        if (e.kind == PointerDeviceKind.mouse &&
            e.buttons == kPrimaryMouseButton) {
          WindowChrome.beginResize(edge);
        }
      },
      onPointerMove: (e) {
        if (e.buttons == kPrimaryMouseButton) WindowChrome.resizeTo();
      },
      onPointerUp: (_) => WindowChrome.endResize(),
      onPointerCancel: (_) => WindowChrome.endResize(),
      child: const SizedBox.expand(),
    );
  }
}

/// 窗口边缘缩放热区集合（8 条边）。
class WindowResizeHandles extends StatelessWidget {
  const WindowResizeHandles({super.key});

  @override
  Widget build(BuildContext context) {
    if (!WindowChrome.supported) return const SizedBox.shrink();
    const t = 6.0;
    const c = 10.0;
    return const Stack(
      children: [
        Positioned(
            top: 0,
            left: 0,
            right: 0,
            height: t,
            child: WindowResizeHandle(edge: 'north')),
        Positioned(
            bottom: 0,
            left: 0,
            right: 0,
            height: t,
            child: WindowResizeHandle(edge: 'south')),
        Positioned(
            left: 0,
            top: 0,
            bottom: 0,
            width: t,
            child: WindowResizeHandle(edge: 'west')),
        Positioned(
            right: 0,
            top: 0,
            bottom: 0,
            width: t,
            child: WindowResizeHandle(edge: 'east')),
        Positioned(
            left: 0,
            top: 0,
            width: c,
            height: c,
            child: WindowResizeHandle(edge: 'northWest')),
        Positioned(
            right: 0,
            top: 0,
            width: c,
            height: c,
            child: WindowResizeHandle(edge: 'northEast')),
        Positioned(
            left: 0,
            bottom: 0,
            width: c,
            height: c,
            child: WindowResizeHandle(edge: 'southWest')),
        Positioned(
            right: 0,
            bottom: 0,
            width: c,
            height: c,
            child: WindowResizeHandle(edge: 'southEast')),
      ],
    );
  }
}
