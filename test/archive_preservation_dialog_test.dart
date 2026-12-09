import 'dart:io';

import 'package:archive7/core/archive/archive_models.dart';
import 'package:archive7/core/state/app_paths.dart';
import 'package:archive7/core/state/app_state.dart';
import 'package:archive7/core/state/preferences_service.dart';
import 'package:archive7/core/theme/app_theme.dart';
import 'package:archive7/core/theme/theme_extension.dart';
import 'package:archive7/ui/views/archive_preservation_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

void main() {
  testWidgets('长期保存面板展示检测、验档副本和备份恢复', (tester) async {
    tester.view.physicalSize = const Size(1400, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final root = Directory.systemTemp.createTempSync('a7-preservation-ui-');
    addTearDown(() => root.deleteSync(recursive: true));
    AppPaths.overrideDataDir = root.path;
    addTearDown(() => AppPaths.overrideDataDir = null);
    final source = Directory('${root.path}/source')..createSync();
    File('${source.path}/a.txt').writeAsStringSync('preservation ui');
    final state = AppState(
      prefs: PreferencesService.memory(),
      volumeLoader: () async => const [],
      archiveMountLoader: () => const [],
    );
    addTearDown(state.dispose);
    state.restoreFromPrefs();
    late ArchiveIngestResult result;
    await tester.runAsync(() async {
      await state.initializeArchivePlatform();
      result = await state.archivePlatform.ingest(ArchiveIngestRequest(
        repositoryId: 'repository-local',
        accessionTitle: '长期保存 UI',
        source: source.path,
        category: '测试',
        fondsCode: 'F0001',
        seriesCode: 'S001',
        title: '长期保存 UI',
        description: '',
        creator: '测试',
        date: '2026',
        keywords: '',
        accessLevel: AccessLevel.internal,
        actor: 'admin',
        acknowledgeDegraded: true,
      ));
    });
    await tester.pumpWidget(_wrap(state, result.units.last.id));
    await tester.pumpAndSettle();
    expect(find.text('检测与表示'), findsOneWidget);
    expect(find.text('验档与副本'), findsOneWidget);
    expect(find.text('备份恢复'), findsOneWidget);
    expect(find.text('生成／重试表示'), findsOneWidget);

    await tester.tap(find.text('验档与副本'));
    await tester.pumpAndSettle();
    expect(find.text('立即全库验档'), findsOneWidget);
    expect(find.text('添加第二副本'), findsOneWidget);

    await tester.tap(find.text('备份恢复'));
    await tester.pumpAndSettle();
    expect(find.text('创建一致性备份'), findsOneWidget);
    expect(find.text('校验并恢复'), findsOneWidget);
  });

  testWidgets('读者在长期保存面板不能执行维护操作', (tester) async {
    tester.view.physicalSize = const Size(1400, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final root = Directory.systemTemp.createTempSync('a7-preservation-ro-ui-');
    addTearDown(() => root.deleteSync(recursive: true));
    AppPaths.overrideDataDir = root.path;
    addTearDown(() => AppPaths.overrideDataDir = null);
    final source = Directory('${root.path}/source')..createSync();
    File('${source.path}/a.txt').writeAsStringSync('reader');
    final state = AppState(
      prefs: PreferencesService.memory(),
      volumeLoader: () async => const [],
      archiveMountLoader: () => const [],
    );
    addTearDown(state.dispose);
    state.restoreFromPrefs();
    late ArchiveIngestResult result;
    await tester.runAsync(() async {
      await state.initializeArchivePlatform();
      result = await state.archivePlatform.ingest(ArchiveIngestRequest(
        repositoryId: 'repository-local',
        accessionTitle: '读者 UI',
        source: source.path,
        category: '测试',
        fondsCode: 'F0001',
        seriesCode: 'S001',
        title: '读者 UI',
        description: '',
        creator: '测试',
        date: '2026',
        keywords: '',
        accessLevel: AccessLevel.internal,
        actor: 'admin',
        acknowledgeDegraded: true,
      ));
      await state.archivePlatform.setRole(ArchiveRole.reader);
    });
    await tester.pumpWidget(_wrap(state, result.units.last.id));
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)));
    await tester.pumpAndSettle();
    expect(find.text('生成／重试表示'), findsOneWidget);
    final generate = tester.widget<FilledButton>(
        find.byWidgetPredicate((widget) => widget is FilledButton));
    expect(generate.onPressed, isNull);
    await tester.tap(find.text('验档与副本'));
    await tester.pumpAndSettle();
    final fixity = tester.widget<FilledButton>(
        find.byWidgetPredicate((widget) => widget is FilledButton));
    expect(fixity.onPressed, isNull);
  });
}

Widget _wrap(AppState state, String unitId) =>
    ChangeNotifierProvider<AppState>.value(
      value: state,
      child: MaterialApp(
        theme: A7ThemeBuilder.build(A7Theme.dark, isDark: true),
        home: Scaffold(body: ArchivePreservationDialog(unitId: unitId)),
      ),
    );
