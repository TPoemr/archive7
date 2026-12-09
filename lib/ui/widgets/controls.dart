import 'package:flutter/material.dart';

import '../../core/theme/motion.dart';
import '../../core/theme/theme_extension.dart';
import '../../core/theme/tokens.dart';
import '../icons/a7_icons.dart';

class A7PrimaryButton extends StatelessWidget {
  final String label;
  final String? icon;
  final VoidCallback? onTap;
  final bool dense;
  final bool expanded;

  const A7PrimaryButton({
    super.key,
    required this.label,
    this.icon,
    this.onTap,
    this.dense = false,
    this.expanded = false,
  });

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    final btn = Material(
      color: a7.brand,
      borderRadius: A7Radius.sB,
      child: InkWell(
        borderRadius: A7Radius.sB,
        onTap: onTap,
        child: Padding(
          padding: EdgeInsets.symmetric(
            horizontal: dense ? 10 : 14,
            vertical: dense ? 6 : 8,
          ),
          child: Row(
            mainAxisSize: expanded ? MainAxisSize.max : MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              if (icon != null) ...[
                A7Icon(icon!, size: dense ? 13 : 15, color: Colors.white),
                SizedBox(width: dense ? 5 : 7),
              ],
              Flexible(
                child: Text(
                  label,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: dense ? 11.5 : 12.5,
                    fontWeight: FontWeight.w600,
                    fontFamily: 'Inter',
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    return expanded ? SizedBox(width: double.infinity, child: btn) : btn;
  }
}

/// 原型 `.tbtn`：工具栏次级按钮（可含图标 + 文字）。
class A7ToolButton extends StatelessWidget {
  final String label;
  final String? icon;
  final VoidCallback? onTap;
  final bool active;
  final bool iconOnly;
  final bool enabled;

  const A7ToolButton({
    super.key,
    required this.label,
    this.icon,
    this.onTap,
    this.active = false,
    this.iconOnly = false,
    this.enabled = true,
  });

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    final fg = !enabled ? a7.t4 : (active ? a7.brand : a7.t2);
    return Material(
      color: active ? a7.soft : Colors.transparent,
      borderRadius: A7Radius.sB,
      child: InkWell(
        borderRadius: A7Radius.sB,
        onTap: enabled ? onTap : null,
        child: Container(
          height: 28,
          padding: EdgeInsets.symmetric(horizontal: iconOnly ? 8 : 10),
          decoration: BoxDecoration(
            borderRadius: A7Radius.sB,
            border: Border.all(
                color: !enabled
                    ? a7.line2
                    : (active ? a7.brand.withValues(alpha: 0.35) : a7.line)),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (icon != null) ...[
                A7Icon(icon!, size: 14, color: fg),
                if (!iconOnly) const SizedBox(width: 6),
              ],
              if (!iconOnly)
                Text(
                  label,
                  style: TextStyle(
                    color: fg,
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    fontFamily: 'Inter',
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 原型 `.iconbtn`：顶栏图标按钮。
class A7IconButton extends StatelessWidget {
  final String icon;
  final VoidCallback? onTap;
  final Color? color;
  final double size;
  final String? tooltip;
  final Widget? badge;

  const A7IconButton({
    super.key,
    required this.icon,
    this.onTap,
    this.color,
    this.size = 32,
    this.tooltip,
    this.badge,
  });

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    final btn = Material(
      color: Colors.transparent,
      borderRadius: A7Radius.sB,
      child: InkWell(
        borderRadius: A7Radius.sB,
        onTap: onTap,
        child: SizedBox(
          width: size,
          height: size,
          child: Stack(
            alignment: Alignment.center,
            children: [
              A7Icon(icon, size: 16, color: color ?? a7.t2),
              if (badge != null) Positioned(right: 3, top: 3, child: badge!),
            ],
          ),
        ),
      ),
    );
    if (tooltip == null) return btn;
    return Tooltip(message: tooltip!, child: btn);
  }
}

/// 原型 `.seg`：分段选择器。
class A7Segmented extends StatelessWidget {
  final List<String> options;
  final int selected;
  final ValueChanged<int> onChanged;
  final bool wide;

  const A7Segmented({
    super.key,
    required this.options,
    required this.selected,
    required this.onChanged,
    this.wide = false,
  });

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    return Container(
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: a7.panel2,
        borderRadius: A7Radius.sB,
        border: Border.all(color: a7.line),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: List.generate(options.length, (i) {
          final on = i == selected;
          return GestureDetector(
            onTap: () => onChanged(i),
            child: AnimatedContainer(
              duration: context.motion(const Duration(milliseconds: 140)),
              curve: Curves.easeOut,
              padding: EdgeInsets.symmetric(
                horizontal: wide ? 12 : 10,
                vertical: 6,
              ),
              decoration: BoxDecoration(
                color: on ? a7.brand : Colors.transparent,
                borderRadius: A7Radius.xsB,
              ),
              child: Text(
                options[i],
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                  fontFamily: 'Inter',
                  color: on ? Colors.white : a7.t2,
                ),
              ),
            ),
          );
        }),
      ),
    );
  }
}

/// 原型 `.toggle`：开关。
class A7Toggle extends StatelessWidget {
  final bool value;
  final ValueChanged<bool> onChanged;

  /// 是否可用；为 false 时置灰且不响应点击。
  final bool enabled;

  const A7Toggle({
    super.key,
    required this.value,
    required this.onChanged,
    this.enabled = true,
  });

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    return GestureDetector(
      onTap: enabled ? () => onChanged(!value) : null,
      child: AnimatedContainer(
        duration: context.motion(const Duration(milliseconds: 160)),
        curve: Curves.easeOut,
        width: 36,
        height: 20,
        padding: const EdgeInsets.all(2),
        decoration: BoxDecoration(
          color: value ? a7.brand : a7.panel3,
          borderRadius: A7Radius.pill,
          border: Border.all(
            color: value ? a7.brand : (enabled ? a7.line : a7.line2),
          ),
        ),
        child: AnimatedAlign(
          duration: const Duration(milliseconds: 160),
          curve: Curves.easeOut,
          alignment: value ? Alignment.centerRight : Alignment.centerLeft,
          child: Container(
            width: 14,
            height: 14,
            decoration: BoxDecoration(
              color: value ? Colors.white : a7.t3,
              shape: BoxShape.circle,
            ),
          ),
        ),
      ),
    );
  }
}

/// 原型 `.panel` / `.panel-h`：内容面板与面板标题。
class A7Panel extends StatelessWidget {
  final Widget child;
  final EdgeInsetsGeometry padding;
  final VoidCallback? onTap;

  const A7Panel({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(15),
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    final p = Container(
      padding: padding,
      decoration: BoxDecoration(
        color: a7.panel,
        borderRadius: A7Radius.lB,
        border: Border.all(color: a7.line),
      ),
      child: child,
    );
    if (onTap == null) return p;
    return Material(
      color: Colors.transparent,
      child: InkWell(borderRadius: A7Radius.lB, onTap: onTap, child: p),
    );
  }
}

/// 原型 `.panel-h`：面板标题行。
class A7PanelHeader extends StatelessWidget {
  final String title;
  final String? icon;
  final Widget? trailing;

  const A7PanelHeader({
    super.key,
    required this.title,
    this.icon,
    this.trailing,
  });

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    return Row(
      children: [
        if (icon != null) ...[
          A7Icon(icon!, size: 15, color: a7.t3),
          const SizedBox(width: 7),
        ],
        Text(
          title,
          style: TextStyle(
            fontSize: 13.5,
            fontWeight: FontWeight.w700,
            fontFamily: 'Inter',
            color: a7.t1,
          ),
        ),
        const Spacer(),
        if (trailing != null) trailing!,
      ],
    );
  }
}

/// 原型 `.note`：提示条。
class A7Note extends StatelessWidget {
  final String text;
  final Color? tone;
  final String icon;

  const A7Note({
    super.key,
    required this.text,
    this.tone,
    this.icon = 'info',
  });

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    final c = tone ?? a7.brand;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
      decoration: BoxDecoration(
        color: c.withValues(alpha: 0.09),
        borderRadius: A7Radius.sB,
        border: Border.all(color: c.withValues(alpha: 0.25)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          A7Icon(icon, size: 14, color: c),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              style: TextStyle(
                fontSize: 11.5,
                height: 1.55,
                fontFamily: 'Inter',
                color: a7.t2,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 原型 `.section-h`：区块标题。
class A7SectionHeader extends StatelessWidget {
  final String title;
  final String? icon;
  final Widget? action;

  const A7SectionHeader({
    super.key,
    required this.title,
    this.icon,
    this.action,
  });

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    return Row(
      children: [
        if (icon != null) ...[
          A7Icon(icon!, size: 14, color: a7.t3),
          const SizedBox(width: 7),
        ],
        Text(
          title,
          style: TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w700,
            fontFamily: 'Inter',
            color: a7.t1,
          ),
        ),
        const Spacer(),
        if (action != null) action!,
      ],
    );
  }
}
