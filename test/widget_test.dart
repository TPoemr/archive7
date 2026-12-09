import 'dart:io';

import 'package:archive7/app.dart';
import 'package:archive7/core/router.dart';
import 'package:archive7/core/state/app_state.dart';
import 'package:archive7/core/state/app_paths.dart';
import 'package:archive7/core/state/models.dart';
import 'package:archive7/core/state/preferences_service.dart';
import 'package:archive7/core/theme/app_theme.dart';
import 'package:archive7/core/theme/theme_extension.dart';
import 'package:archive7/ui/shell/app_shell.dart';
import 'package:archive7/ui/widgets/quick_entry_bar.dart';
import 'package:archive7/ui/widgets/file_table.dart';
import 'package:archive7/ui/widgets/inspector.dart';
import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

void main() {
  testWidgets('应用启动后渲染外壳并展示导航', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(const Archive7App());
    await tester.pump(const Duration(milliseconds: 400));

    // 顶栏品牌标识与主 CTA
    // 注：品牌名用 RichText 渲染（ARCHIVE + 强调色 7），按 RichText 文本匹配。
    expect(
      find.byWidgetPredicate((w) => w is RichText),
      findsWidgets,
      reason: '顶栏应包含品牌 RichText',
    );
    expect(find.text('新建压缩包'), findsWidgets);

    // 桌面端导航栏 7 项（唯一导航源）。
    // 注：桌面 rail 以 Tooltip 承载标题（与原型一致），故按 Tooltip 断言。
    for (final label in [
      '工作台',
      '文件浏览',
      '工具箱',
      '任务中心',
      '数据画像',
      '同步中心',
      '设置',
    ]) {
      expect(
        find.byWidgetPredicate((w) => w is Tooltip && w.message == label),
        findsOneWidget,
        reason: '导航缺少 $label',
      );
    }
  });

  testWidgets('文件浏览使用位置侧栏与简洁文件表格', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(const Archive7App());
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.text('主文件夹'), findsOneWidget);
    expect(find.text('最近'), findsOneWidget);
    expect(find.text('收藏'), findsOneWidget);
    expect(find.text('网络位置'), findsNothing);
    expect(find.text('远程同步'), findsOneWidget);
    expect(find.text('管理同步'), findsOneWidget);
    expect(find.text('回收站'), findsWidgets);
    expect(find.text('用户目录'), findsOneWidget);
    expect(find.text('文档'), findsNothing);
    expect(find.text('本地磁盘'), findsWidgets);
    expect(find.text('目录占用'), findsNothing);
    expect(find.text('大小'), findsOneWidget);
    expect(find.text('修改日期'), findsOneWidget);
    expect(find.byType(A7FileTable), findsOneWidget);
    expect(find.byType(DropTarget), findsOneWidget,
        reason: '文件浏览区必须使用原生桌面拖放接收器');

    await tester.tap(find.text('用户目录'));
    await tester.pumpAndSettle();
    expect(find.text('文档'), findsOneWidget);
    expect(find.text('下载'), findsWidgets);

    final omni = find.widgetWithText(TextField, '搜索文件，或输入 > 命令');
    await tester.enterText(omni, '>大文件');
    await tester.pumpAndSettle();
    expect(find.text('大文件'), findsOneWidget);

    await tester.tap(find.byTooltip('智能筛选命令'));
    await tester.pumpAndSettle();
    expect(find.text('最近修改'), findsOneWidget);
    expect(find.text('重复候选'), findsOneWidget);
    expect(find.text('冲突文件'), findsOneWidget);
  });

  testWidgets('文件护照显示来源状态与快捷操作', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final root = Directory.systemTemp.createTempSync('a7-passport-');
    final previousOverride = AppPaths.overrideDataDir;
    AppPaths.overrideDataDir = root.path;
    addTearDown(() async {
      AppPaths.overrideDataDir = previousOverride;
      await _deleteDirectory(root);
    });
    final current = File('${root.path}/设计稿.fig')..writeAsStringSync('current');
    File('${root.path}/设计稿.sync-conflict-20261125-120000-device.fig')
        .writeAsStringSync('conflict');
    final state = AppState(prefs: PreferencesService.memory());
    addTearDown(state.dispose);
    state.setFiles([
      ArchiveFile(
        name: '设计稿',
        ext: 'fig',
        size: '18.4 MB',
        packed: '—',
        ratio: 0,
        type: 'FIG',
        date: '今天 09:42',
        crc: '',
        kind: 'file',
        path: root.path,
        color: const Color(0xFF5B6CFF),
        sizeBytes: current.lengthSync(),
        sourceKind: FileSourceKind.sync,
        sourceLabel: 'A7 Android Test',
        availability: '已同步',
        fullPath: current.path,
      ),
    ]);
    state.focusFile(0);
    await tester.pumpWidget(ChangeNotifierProvider<AppState>.value(
      value: state,
      child: MaterialApp(
        theme: A7ThemeBuilder.build(A7Theme.dark, isDark: true),
        home: const Scaffold(
          body: SizedBox(width: 420, height: 800, child: A7Inspector()),
        ),
      ),
    ));
    await tester.pumpAndSettle();

    expect(find.text('文件护照'), findsOneWidget);
    expect(find.text('A7 Android Test'), findsWidgets);
    await tester.tap(find.text('详情'));
    await tester.pumpAndSettle();
    expect(find.text('刷新同步'), findsOneWidget);
    expect(find.text('复制路径'), findsOneWidget);
    expect(find.text('发现 1 个冲突副本'), findsOneWidget);
    expect(find.text('时间线'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    tester.binding.imageCache.clear();
    tester.binding.imageCache.clearLiveImages();
  });

  testWidgets('Linux Ctrl+S 快捷键可切换主题', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(const Archive7App());
    await tester.pump(const Duration(milliseconds: 400));

    final context = tester.element(find.byType(A7AppShell));
    final state = context.read<AppState>();
    state.navigate(ViewKey.home);
    await tester.pumpAndSettle();
    final before = state.isDark;

    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump(const Duration(milliseconds: 100));

    expect(state.isDark, isNot(before));
    await tester.pump(const Duration(milliseconds: 200));
  });

  testWidgets('悬浮入口恢复持久化偏移', (WidgetTester tester) async {
    final state = AppState(prefs: PreferencesService.memory());
    addTearDown(state.dispose);
    state.setQuickEntry(true);
    state.setQuickEntryOffset(const Offset(12, 34));

    await tester.pumpWidget(
      ChangeNotifierProvider<AppState>.value(
        value: state,
        child: MaterialApp(
          theme: A7ThemeBuilder.build(A7Theme.dark, isDark: true),
          home: const Scaffold(
            body: Stack(
              children: [
                A7QuickEntryBar(
                  initialOffset: Offset(12, 34),
                ),
              ],
            ),
          ),
        ),
      ),
    );

    final positioned = tester.widget<Positioned>(
      find.descendant(
        of: find.byType(A7QuickEntryBar),
        matching: find.byType(Positioned),
      ),
    );
    expect(positioned.right, 30);
    expect(positioned.bottom, 52);
    await tester.pump(const Duration(milliseconds: 200));
  });
}

Future<void> _deleteDirectory(Directory directory) async {
  for (var attempt = 0;; attempt++) {
    try {
      if (await directory.exists()) await directory.delete(recursive: true);
      return;
    } on FileSystemException catch (error) {
      if (!Platform.isWindows ||
          error.osError?.errorCode != 32 ||
          attempt >= 39) {
        rethrow;
      }
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
  }
}
