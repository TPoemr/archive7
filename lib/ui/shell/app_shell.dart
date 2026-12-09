import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../core/responsive/responsive.dart';
import '../../core/router.dart';
import '../../core/state/app_state.dart';
import '../../core/theme/motion.dart';
import '../../core/theme/theme_extension.dart';
import '../../core/theme/tokens.dart';
import '../views/browse_view.dart';
import '../views/enterprise_archive_view.dart';
import '../icons/a7_icons.dart';
import '../widgets/file_picker_dialog.dart';
import '../widgets/quick_entry_bar.dart';
import '../widgets/shortcuts_dialog.dart';
import '../views/home_view.dart';
import '../views/insights_view.dart';
import '../views/organization_view.dart';
import '../views/settings_view.dart';
import '../views/sync_center_view.dart';
import '../views/tasks_view.dart';
import '../views/tools_view.dart';
import '../widgets/command_palette.dart';
import '../widgets/inspector.dart';
import '../widgets/lightbox.dart';
import '../widgets/notice_panel.dart';
import '../widgets/toast.dart';
import '../wizard/wizard_host.dart';
import 'nav_rail.dart';
import 'top_bar.dart';
import 'window_chrome.dart';

class A7AppShell extends StatelessWidget {
  const A7AppShell({super.key});

  /// 用系统文件选择器打开一个归档（⌘O）。
  ///
  /// 使用应用内选择器，避免弹出独立顶层窗口（见 `wizard_field.dart` 注释）。
  Future<void> _openFile(BuildContext context) async {
    final st = context.read<AppState>();
    final picked = await A7FilePickerDialog.show(
      context,
      title: '打开归档',
      extensions: const [
        'zip',
        '7z',
        'rar',
        'tar',
        'gz',
        'bz2',
        'xz',
        'zst',
        'iso',
        'cab',
        'lzh',
        'arj',
        'cpio',
        'rpm',
        'deb',
        'wim',
        'z',
        'lzma',
      ],
    );
    if (picked.isEmpty) return;
    final p = picked.first;
    if (p.path.isEmpty) return;
    await st.openArchiveAt(p.path);
  }

  /// 打开快捷键面板（⌘/）。
  void _openShortcuts(BuildContext context) {
    showDialog<void>(
      context: context,
      builder: (ctx) => const A7ShortcutsDialog(),
    );
  }

  void _openPalette(BuildContext context) {
    showDialog<void>(
      context: context,
      barrierColor: const Color(0x80000000),
      builder: (_) => const A7CommandPalette(),
    );
  }

  void _openHelp(BuildContext context) {
    context.read<AppState>().openWizard('帮助与关于');
  }

  Widget _viewFor(ViewKey v) {
    switch (v) {
      case ViewKey.home:
        return const A7HomeView();
      case ViewKey.browse:
        return const A7BrowseView();
      case ViewKey.enterpriseArchive:
        return const A7EnterpriseArchiveView();
      case ViewKey.organization:
        return const A7OrganizationView();
      case ViewKey.tools:
        return const A7ToolsView();
      case ViewKey.tasks:
        return const A7TasksView();
      case ViewKey.insights:
        return const A7InsightsView();
      case ViewKey.sync:
        return const A7SyncCenterView();
      case ViewKey.settings:
        return const A7SettingsView();
    }
  }

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    return ResponsiveBuilder(
      builder: (context, form) {
        final isPhone = form.isPhone;
        final st = context.watch<AppState>();

        return Scaffold(
          backgroundColor: a7.bg,
          body: CallbackShortcuts(
            bindings: {
              const SingleActivator(LogicalKeyboardKey.keyK, meta: true): () =>
                  _openPalette(context),
              const SingleActivator(LogicalKeyboardKey.keyK, control: true):
                  () => _openPalette(context),
              const SingleActivator(LogicalKeyboardKey.keyN, meta: true): () =>
                  st.openWizard('新建压缩包'),
              const SingleActivator(LogicalKeyboardKey.keyN, control: true):
                  () => st.openWizard('新建压缩包'),
              const SingleActivator(LogicalKeyboardKey.escape): () =>
                  st.closeLightbox(),
              // 键盘导航（受设置开关控制）
              if (st.keyboardNav)
                const SingleActivator(LogicalKeyboardKey.keyJ, meta: true):
                    () => st.navigate(ViewKey.browse),
              if (st.keyboardNav)
                const SingleActivator(LogicalKeyboardKey.keyJ, control: true):
                    () => st.navigate(ViewKey.browse),
              if (st.keyboardNav)
                const SingleActivator(LogicalKeyboardKey.keyT, meta: true):
                    () => st.navigate(ViewKey.tools),
              if (st.keyboardNav)
                const SingleActivator(LogicalKeyboardKey.keyT, control: true):
                    () => st.navigate(ViewKey.tools),
              if (st.keyboardNav)
                const SingleActivator(LogicalKeyboardKey.keyI, meta: true):
                    () => st.navigate(ViewKey.insights),
              if (st.keyboardNav)
                const SingleActivator(LogicalKeyboardKey.keyI, control: true):
                    () => st.navigate(ViewKey.insights),
              if (st.keyboardNav)
                const SingleActivator(LogicalKeyboardKey.comma, meta: true):
                    () => st.navigate(ViewKey.settings),
              if (st.keyboardNav)
                const SingleActivator(LogicalKeyboardKey.comma, control: true):
                    () => st.navigate(ViewKey.settings),
              if (st.keyboardNav)
                const SingleActivator(LogicalKeyboardKey.slash, meta: true):
                    () => _openShortcuts(context),
              if (st.keyboardNav)
                const SingleActivator(LogicalKeyboardKey.slash, control: true):
                    () => _openShortcuts(context),
              if (st.keyboardNav)
                const SingleActivator(LogicalKeyboardKey.keyS, meta: true):
                    () => st.toggleTheme(),
              if (st.keyboardNav)
                const SingleActivator(LogicalKeyboardKey.keyS, control: true):
                    () => st.toggleTheme(),
              if (st.keyboardNav)
                const SingleActivator(LogicalKeyboardKey.keyE, meta: true):
                    () => st.openWizard('解压缩包'),
              if (st.keyboardNav)
                const SingleActivator(LogicalKeyboardKey.keyE, control: true):
                    () => st.openWizard('解压缩包'),
              if (st.keyboardNav)
                const SingleActivator(LogicalKeyboardKey.keyO, meta: true):
                    () => _openFile(context),
              if (st.keyboardNav)
                const SingleActivator(LogicalKeyboardKey.keyO, control: true):
                    () => _openFile(context),
              if (st.keyboardNav)
                const SingleActivator(LogicalKeyboardKey.keyF, meta: true):
                    () => st.toggleGridMode(),
              if (st.keyboardNav)
                const SingleActivator(LogicalKeyboardKey.keyF, control: true):
                    () => st.toggleGridMode(),
            },
            child: Focus(
              autofocus: true,
              child: Stack(
                children: [
                  SafeArea(
                    child: Column(
                      children: [
                        A7TopBar(
                          onOpenPalette: () => _openPalette(context),
                          onOpenHelp: () => _openHelp(context),
                        ),
                        Expanded(
                          child: Row(
                            children: [
                              if (!isPhone) const A7NavRail(),
                              Expanded(
                                child: Row(
                                  children: [
                                    Expanded(
                                      child: AnimatedSwitcher(
                                        duration: context.motion(
                                          const Duration(milliseconds: 260),
                                        ),
                                        switchInCurve: Curves.easeOutCubic,
                                        transitionBuilder: (child, anim) =>
                                            FadeTransition(
                                          opacity: anim,
                                          child: SlideTransition(
                                            position: Tween<Offset>(
                                              begin: const Offset(0, 0.02),
                                              end: Offset.zero,
                                            ).animate(anim),
                                            child: child,
                                          ),
                                        ),
                                        child: KeyedSubtree(
                                          key: ValueKey(st.currentView),
                                          child: _viewFor(st.currentView),
                                        ),
                                      ),
                                    ),
                                    if (form.isDesktop &&
                                        st.inspectorEffectiveOpen)
                                      SizedBox(
                                        width: A7Metrics.inspectorW,
                                        child: A7Inspector(
                                          key: ValueKey(
                                            st.focusedArchiveFile!.fullPath,
                                          ),
                                          file: st.focusedArchiveFile,
                                        ),
                                      )
                                    else if (form.isDesktop)
                                      SizedBox(
                                        width: 32,
                                        child: Container(
                                          decoration: BoxDecoration(
                                            color: context.a7.panel,
                                            border: Border(
                                              left: BorderSide(
                                                color: context.a7.line,
                                              ),
                                            ),
                                          ),
                                          child: Tooltip(
                                            message: st.inspectorHasContent
                                                ? '展开文件预览'
                                                : '先在文件浏览中选择一个文件',
                                            child: InkWell(
                                              onTap: () {
                                                if (!st.inspectorHasContent) {
                                                  st.navigate(ViewKey.browse);
                                                  st.showToast('请先选择一个文件再展开预览');
                                                  return;
                                                }
                                                st.openInspector();
                                              },
                                              child: Center(
                                                child: A7Icon(
                                                  A7Icons.eye,
                                                  size: 15,
                                                  color: context.a7.t3,
                                                ),
                                              ),
                                            ),
                                          ),
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                        if (isPhone) const A7BottomTabs(),
                      ],
                    ),
                  ),

                  // 通知面板（顶栏右侧浮层）
                  if (st.noticeOpen)
                    const Positioned(
                      top: A7Metrics.topbarH + 6,
                      right: 12,
                      child: A7NoticePanel(),
                    ),

                  // 灯箱
                  if (st.lightboxOpen)
                    A7Lightbox(key: ValueKey(st.lightboxPath)),

                  // 悬浮快速入口（可拖动，位置持久化）
                  A7QuickEntryBar(
                    initiallyCollapsed: st.quickEntryOffset != Offset.zero,
                    initialOffset: st.quickEntryOffset,
                  ),

                  // 向导宿主（三形态）
                  const Positioned.fill(child: A7WizardHost()),

                  // Toast
                  Positioned(
                    bottom: 0,
                    left: 0,
                    right: 0,
                    child: Center(
                      child: A7Toast(
                        message: st.toastMessage ?? '',
                        visible: st.toastMessage != null,
                      ),
                    ),
                  ),

                  // 窗口边缘缩放热区（Linux 无边框模式补齐系统能力）
                  const Positioned.fill(child: WindowResizeHandles()),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}
