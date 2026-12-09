import 'dart:io';

import 'package:archive7/core/router.dart';
import 'package:archive7/core/state/app_paths.dart';
import 'package:archive7/core/state/app_state.dart';
import 'package:archive7/core/state/preferences_service.dart';
import 'package:archive7/core/theme/app_theme.dart';
import 'package:archive7/core/theme/theme_extension.dart';
import 'package:archive7/ui/shell/app_shell.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

void main() {
  testWidgets('专业归档向导完成接收、预检、AIP 入库与结果展示', (tester) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final root = Directory.systemTemp.createTempSync('a7-archive-wizard-');
    addTearDown(() => root.deleteSync(recursive: true));
    AppPaths.overrideDataDir = root.path;
    addTearDown(() => AppPaths.overrideDataDir = null);
    final source = Directory('${root.path}/source')..createSync();
    File('${source.path}/合同.txt').writeAsStringSync('企业合同原件');
    final state = AppState(
      prefs: PreferencesService.memory(),
      volumeLoader: () async => const [],
      archiveMountLoader: () => const [],
    );
    addTearDown(state.dispose);
    state.restoreFromPrefs();
    await tester.runAsync(() async {
      await state.initializeArchivePlatform();
      await state.preflightArchive([source.path]);
    });
    await tester.pumpWidget(_wrap(state));
    state.openWizard('专业归档', initialPaths: [source.path]);
    await tester.pumpAndSettle();

    expect(find.text('接收材料'), findsWidgets);
    await tester.tap(find.text('下一步'));
    await tester.pumpAndSettle();
    expect(find.text('鉴定与分类'), findsWidgets);
    await tester.tap(find.text('下一步'));
    await tester.pumpAndSettle();
    expect(find.text('整理与编号'), findsWidgets);
    await tester.tap(find.text('下一步'));
    await tester.pumpAndSettle();
    expect(find.text('元数据与权限'), findsWidgets);
    await tester.enterText(find.widgetWithText(TextField, '必填'), '测试合同');
    await tester.tap(find.text('下一步'));
    await tester.pump();
    expect(find.text('预检确认'), findsWidgets);
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 200)));
    for (var i = 0; i < 50; i++) {
      await tester.pump(const Duration(milliseconds: 20));
      if (find.textContaining('个文件').evaluate().isNotEmpty) break;
    }
    expect(find.textContaining('个文件'), findsOneWidget);
    final degradedAck = find.text('确认降级风险');
    if (degradedAck.evaluate().isNotEmpty) {
      await tester.tap(degradedAck);
      await tester.pump();
    }

    await tester.runAsync(() async {
      await tester.tap(find.text('开始入库'));
      for (var i = 0; i < 300; i++) {
        if (state.tasks.any((task) => task.state.name == 'done')) return;
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });
    await tester.pumpAndSettle();
    expect(find.text('专业归档完成'), findsWidgets);
    await tester.tap(find.text('完成'));
    await tester.pumpAndSettle();
    state.navigate(ViewKey.enterpriseArchive);
    await tester.pumpAndSettle();
    expect(find.text('测试合同'), findsWidgets);
    await tester.pump(const Duration(seconds: 3));
    expect(tester.takeException(), isNull);
  });
}

Widget _wrap(AppState state) => ChangeNotifierProvider<AppState>.value(
      value: state,
      child: MaterialApp(
        theme: A7ThemeBuilder.build(A7Theme.dark, isDark: true),
        home: const A7AppShell(),
      ),
    );
