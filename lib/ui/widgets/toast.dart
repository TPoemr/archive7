import 'package:flutter/material.dart';

import '../../core/theme/motion.dart';
import '../../core/theme/theme_extension.dart';
import '../icons/a7_icons.dart';

class A7Toast extends StatelessWidget {
  final String message;
  final String? actionLabel;
  final VoidCallback? onAction;
  final bool visible;

  const A7Toast({
    super.key,
    required this.message,
    this.actionLabel,
    this.onAction,
    this.visible = true,
  });

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    return AnimatedSlide(
      offset: visible ? Offset.zero : const Offset(0, 1.4),
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOutCubic,
      child: AnimatedOpacity(
        opacity: visible ? 1 : 0,
        duration: context.motion(const Duration(milliseconds: 220)),
        child: Container(
          margin: const EdgeInsets.only(bottom: 28),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          decoration: BoxDecoration(
            color: a7.elev,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: a7.line),
            boxShadow: a7.shadow2,
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              A7Icon(A7Icons.check, size: 14, color: a7.green),
              const SizedBox(width: 9),
              Text(
                message,
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w500,
                  color: a7.t1,
                  fontFamily: 'Inter',
                ),
              ),
              if (actionLabel != null) ...[
                const SizedBox(width: 12),
                GestureDetector(
                  onTap: onAction,
                  child: Text(
                    actionLabel!,
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w700,
                      color: a7.brand,
                      fontFamily: 'Inter',
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
