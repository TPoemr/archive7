import 'dart:io';

import 'package:archive7/core/state/app_state.dart';
import 'package:archive7/core/state/preferences_service.dart';
import 'package:archive7/core/theme/app_theme.dart';
import 'package:archive7/core/theme/theme_extension.dart';
import 'package:archive7/ui/views/browse_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';

void main() {
  testWidgets('双栏目录选择隔离并支持跨栏复制', (tester) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final root = Directory.systemTemp.createTempSync('a7-dual-pane-');
    addTearDown(() => _deleteDirectory(root));
    final primary = Directory('${root.path}/primary')..createSync();
    final secondary = Directory('${root.path}/secondary')..createSync();
    File('${primary.path}/primary.txt').writeAsStringSync('primary');
    File('${secondary.path}/secondary.txt').writeAsStringSync('secondary');
    final state = AppState(
      prefs: PreferencesService.memory(),
      volumeLoader: () async => const [],
      archiveMountLoader: () => const [],
    );
    addTearDown(state.dispose);
    state.restoreFromPrefs();
    await tester.runAsync(() async {
      state.currentDir = primary.path;
      await state.scanRealDirectory(primary.path);
      await state.secondaryBrowse.scan(secondary.path);
    });
    await tester.pumpWidget(_wrap(state));
    await tester.pumpAndSettle();
    await tester.runAsync(() => state.scanRealDirectory(primary.path));
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('开启双栏'));
    await tester.pumpAndSettle();
    expect(find.text('主栏'), findsOneWidget);
    expect(find.text('副栏'), findsOneWidget);
    expect(find.text('primary.txt'), findsOneWidget);
    expect(find.text('secondary.txt'), findsOneWidget);

    await tester.tap(find.text('secondary.txt'));
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();
    expect(p.normalize(state.focusedArchiveFile!.fullPath),
        p.normalize(p.join(secondary.path, 'secondary.txt')));
    expect(state.selectedPaths, isEmpty);
    expect(state.secondaryBrowse.selectedPaths,
        {p.normalize(p.join(secondary.path, 'secondary.txt'))});

    final copyButton = find.ancestor(
      of: find.byTooltip('复制到主栏'),
      matching: find.byType(IconButton),
    );
    final icon = tester.widget<IconButton>(copyButton);
    expect(icon.onPressed, isNotNull);
    await tester.runAsync(() async {
      icon.onPressed!();
      for (var i = 0; i < 200; i++) {
        if (File('${primary.path}/secondary.txt').existsSync()) return;
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });
    await tester.pumpAndSettle();
    expect(
        File('${primary.path}/secondary.txt').readAsStringSync(), 'secondary');
    expect(find.textContaining('传输队列'), findsOneWidget);

    await tester.tap(find.text('primary.txt'));
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();
    final reverseButton = find.ancestor(
      of: find.byTooltip('复制到副栏'),
      matching: find.byType(IconButton),
    );
    final reverse = tester.widget<IconButton>(reverseButton);
    await tester.runAsync(() async {
      reverse.onPressed!();
      for (var i = 0; i < 200; i++) {
        if (File('${secondary.path}/primary.txt').existsSync()) return;
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });
    await tester.pumpAndSettle();
    expect(File('${secondary.path}/primary.txt').readAsStringSync(), 'primary');
    expect(tester.takeException(), isNull);
  });
}

Widget _wrap(AppState state) => ChangeNotifierProvider<AppState>.value(
      value: state,
      child: MaterialApp(
        theme: A7ThemeBuilder.build(A7Theme.dark, isDark: true),
        home: const Scaffold(body: A7BrowseView()),
      ),
    );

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
