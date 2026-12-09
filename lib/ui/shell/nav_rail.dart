import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/router.dart';
import '../../core/state/app_state.dart';
import '../../core/theme/theme_extension.dart';
import '../../core/theme/tokens.dart';
import '../icons/a7_icons.dart';

class A7NavRail extends StatelessWidget {
  const A7NavRail({super.key});

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    final st = context.watch<AppState>();

    return Container(
      width: A7Metrics.railW,
      decoration: BoxDecoration(
        color: a7.rail,
        border: Border(right: BorderSide(color: a7.line)),
      ),
      child: Column(
        children: [
          // 原型 .rail：padding 11px 0，gap 4px，仅含 6 个导航项
          const SizedBox(height: 11),
          for (final n in kNav)
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: _railBtn(context, n, st.currentView == n.key, st),
            ),
        ],
      ),
    );
  }

  Widget _railBtn(BuildContext context, NavItem n, bool active, AppState st) {
    final a7 = context.a7;
    final hasBadge = n.badge && st.runningTasks > 0;

    final content = Container(
      width: 40,
      height: 40,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: active ? a7.soft : Colors.transparent,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          A7Icon(n.icon, size: 19, color: active ? a7.brand : a7.t3),
          if (hasBadge)
            Positioned(
              right: -3,
              top: -2,
              child: Container(
                width: 7,
                height: 7,
                decoration: const BoxDecoration(
                  color: Color(0xFFfb7185),
                  shape: BoxShape.circle,
                ),
              ),
            ),
        ],
      ),
    );

    return Tooltip(
      message: n.title,
      preferBelow: false,
      child: InkWell(
        onTap: () => st.navigate(n.key),
        borderRadius: BorderRadius.circular(10),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 2),
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              content,
              // 原型 .rail-btn.active::before —— 左侧品牌色指示条
              if (active)
                Positioned(
                  left: -8,
                  top: 10,
                  bottom: 10,
                  child: Container(
                    width: 3,
                    decoration: BoxDecoration(
                      borderRadius: const BorderRadius.horizontal(
                        right: Radius.circular(3),
                      ),
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [a7.brand, a7.brand2],
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 原型 `.tabbar`：移动端底部标签栏（60px）。
class A7BottomTabs extends StatelessWidget {
  const A7BottomTabs({super.key});

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    final st = context.watch<AppState>();

    return Container(
      height: A7Metrics.tabbarH,
      decoration: BoxDecoration(
        color: a7.panel,
        border: Border(top: BorderSide(color: a7.line)),
      ),
      child: SafeArea(
        top: false,
        child: Row(
          children: [
            for (final n in kNav)
              Expanded(
                child: InkWell(
                  onTap: () => st.navigate(n.key),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Stack(
                        clipBehavior: Clip.none,
                        children: [
                          A7Icon(
                            n.icon,
                            size: 18,
                            color: st.currentView == n.key ? a7.brand : a7.t3,
                          ),
                          if (n.badge && st.runningTasks > 0)
                            Positioned(
                              right: -3,
                              top: -2,
                              child: Container(
                                width: 6,
                                height: 6,
                                decoration: const BoxDecoration(
                                  color: Color(0xFFfb7185),
                                  shape: BoxShape.circle,
                                ),
                              ),
                            ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      Text(
                        n.short,
                        style: TextStyle(
                          fontSize: 10,
                          fontWeight: st.currentView == n.key
                              ? FontWeight.w700
                              : FontWeight.w500,
                          color: st.currentView == n.key ? a7.brand : a7.t3,
                          fontFamily: 'Inter',
                        ),
                      ),
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
