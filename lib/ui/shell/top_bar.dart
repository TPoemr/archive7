import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/router.dart';
import '../../core/state/app_state.dart';
import '../../core/theme/theme_extension.dart';
import '../../core/theme/tokens.dart';
import '../icons/a7_icons.dart';
import '../widgets/controls.dart';
import 'window_chrome.dart';

class A7TopBar extends StatelessWidget {
  final VoidCallback onOpenPalette;
  final VoidCallback onOpenHelp;

  const A7TopBar({
    super.key,
    required this.onOpenPalette,
    required this.onOpenHelp,
  });

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    final st = context.watch<AppState>();
    final isPhone = MediaQuery.of(context).size.width < 700;

    return Container(
      height: A7Metrics.topbarH,
      padding: EdgeInsets.symmetric(horizontal: isPhone ? 12 : 16),
      decoration: BoxDecoration(
        color: a7.panel,
        border: Border(bottom: BorderSide(color: a7.line)),
      ),
      child: Row(
        children: [
          // Logo（同时是窗口拖动区）
          WindowDragArea(
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 26,
                  height: 26,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(7),
                    gradient: LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: [a7.brand, a7.brand2],
                    ),
                  ),
                  child: const A7Icon(A7Icons.archive,
                      size: 15, color: Colors.white),
                ),
                if (!isPhone) ...[
                  const SizedBox(width: 9),
                  RichText(
                    text: TextSpan(
                      children: [
                        TextSpan(
                          text: 'ARCHIVE',
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w800,
                            letterSpacing: 0.6,
                            color: a7.t1,
                            fontFamily: 'Inter',
                          ),
                        ),
                        TextSpan(
                          text: '7',
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w800,
                            color: a7.brand,
                            fontFamily: 'Inter',
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(width: 14),

          // 前进/后退
          if (!isPhone) ...[
            _navBtn(context, A7Icons.left, st.canGoBack, st.navigateBack),
            const SizedBox(width: 3),
            _navBtn(
                context, A7Icons.right, st.canGoForward, st.navigateForward),
            const SizedBox(width: 12),
            // 面包屑；空白处可拖动窗口（拖动层在文字下层，避免抢走点击）
            Expanded(
              child: Stack(
                children: [
                  const Positioned.fill(child: WindowDragArea()),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: _crumb(context, st.currentView),
                  ),
                ],
              ),
            ),
          ] else
            const Spacer(),

          // 搜索入口（Ctrl/⌘ K）
          if (!isPhone) ...[
            GestureDetector(
              onTap: onOpenPalette,
              child: Container(
                height: 30,
                width: 260,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                decoration: BoxDecoration(
                  color: a7.panel2,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: a7.line),
                ),
                child: Row(
                  children: [
                    A7Icon(A7Icons.search, size: 13, color: a7.t4),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '搜索文件、工具与命令…',
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.5,
                          color: a7.t4,
                          fontFamily: 'Inter',
                        ),
                      ),
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 5, vertical: 2),
                      decoration: BoxDecoration(
                        color: a7.panel3,
                        borderRadius: BorderRadius.circular(4),
                        border: Border.all(color: a7.line),
                      ),
                      child: Text(
                        'Ctrl K',
                        style: TextStyle(
                          fontSize: 9.5,
                          color: a7.t3,
                          fontFamily: 'Inter',
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(width: 14),
          ],

          // 动作区
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (!isPhone) ...[
                _primaryBtn(context),
                const SizedBox(width: 10),
              ],
              A7IconButton(
                icon: A7Icons.bell,
                tooltip: '通知',
                onTap: st.toggleNoticePanel,
                badge: st.unreadCount > 0
                    ? Container(
                        width: 7,
                        height: 7,
                        decoration: const BoxDecoration(
                          color: Color(0xFFfb7185),
                          shape: BoxShape.circle,
                        ),
                      )
                    : null,
              ),
              const SizedBox(width: 2),
              A7IconButton(
                icon: A7Icons.help,
                tooltip: '帮助与关于',
                onTap: onOpenHelp,
              ),
              const SizedBox(width: 2),
              A7IconButton(
                icon: st.isDark ? A7Icons.moon : A7Icons.sun,
                tooltip: '切换主题',
                onTap: st.toggleTheme,
              ),
              // 窗口按钮（仅 Linux 无边框模式）
              const SizedBox(width: 6),
              const A7WindowButtons(),
            ],
          ),
          if (isPhone) ...[
            const SizedBox(width: 8),
            _primaryBtn(context, dense: true),
          ],
        ],
      ),
    );
  }

  Widget _primaryBtn(BuildContext context, {bool dense = false}) {
    final st = context.read<AppState>();
    return A7TopPrimaryButton(
        onTap: () => st.openWizard('新建压缩包'), dense: dense);
  }

  Widget _navBtn(
      BuildContext context, String icon, bool enabled, VoidCallback onTap) {
    final a7 = context.a7;
    return A7IconButton(
      icon: icon,
      size: 28,
      color: enabled ? a7.t2 : a7.t4,
      onTap: enabled ? onTap : null,
    );
  }

  Widget _crumb(BuildContext context, ViewKey v) {
    final a7 = context.a7;
    final st = context.watch<AppState>();
    final allParts = v == ViewKey.browse && st.isAggregateView
        ? [
            const A7BreadcrumbPart(label: '文件'),
            A7BreadcrumbPart(label: st.fileSpaceScopeLabel),
          ]
        : breadcrumbPartsFor(v, currentDir: st.currentDir);
    final parts = allParts.length <= 4
        ? allParts
        : [
            allParts.first,
            const A7BreadcrumbPart(label: '…'),
            ...allParts.sublist(allParts.length - 2),
          ];
    return Tooltip(
      message: v == ViewKey.browse
          ? (st.isAggregateView ? st.fileSpaceScopeLabel : st.currentDir)
          : crumbFor(v),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (var i = 0; i < parts.length; i++) ...[
            if (i > 0)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6),
                child: Text('/',
                    style: TextStyle(
                        fontSize: 12, color: a7.t4, fontFamily: 'Inter')),
              ),
            GestureDetector(
              onTap: i < parts.length - 1 && parts[i].path != null
                  ? () => unawaited(st.scanRealDirectory(parts[i].path!))
                  : null,
              child: Text(
                parts[i].label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight:
                      i == parts.length - 1 ? FontWeight.w600 : FontWeight.w500,
                  color: i == parts.length - 1 ? a7.t1 : a7.t3,
                  fontFamily: 'Inter',
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// 顶栏主 CTA（品牌渐变）。
class A7TopPrimaryButton extends StatelessWidget {
  final VoidCallback onTap;
  final bool dense;

  const A7TopPrimaryButton(
      {super.key, required this.onTap, this.dense = false});

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    return Material(
      borderRadius: BorderRadius.circular(8),
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: onTap,
        child: Container(
          height: dense ? 30 : 32,
          padding: EdgeInsets.symmetric(horizontal: dense ? 10 : 13),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(8),
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [a7.brand, a7.brand2],
            ),
          ),
          child: const Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              A7Icon(A7Icons.plus, size: 14, color: Colors.white),
              SizedBox(width: 6),
              Text(
                '新建压缩包',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 12,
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
