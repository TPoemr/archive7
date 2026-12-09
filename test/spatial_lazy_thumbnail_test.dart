import 'dart:io';

import 'package:archive7/core/files/file_thumbnail_service.dart';
import 'package:archive7/core/state/app_state.dart';
import 'package:archive7/core/state/models.dart';
import 'package:archive7/core/state/preferences_service.dart';
import 'package:archive7/core/theme/app_theme.dart';
import 'package:archive7/core/theme/theme_extension.dart';
import 'package:archive7/ui/views/browse_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

void main() {
  testWidgets('空间视图只构建可见区卡片和缩略图', (tester) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final root = Directory.systemTemp.createTempSync('a7-spatial-lazy-');
    addTearDown(() => root.deleteSync(recursive: true));
    for (var i = 0; i < 120; i++) {
      File('${root.path}/file-${i.toString().padLeft(2, '0')}.pdf')
          .writeAsStringSync('pdf');
    }
    final thumbnails = _CountingThumbnailService();
    final state = AppState(
      prefs: PreferencesService.memory(),
      volumeLoader: () async => const [],
      archiveMountLoader: () => const [],
    );
    addTearDown(state.dispose);
    state.restoreFromPrefs();
    await tester.pumpWidget(_wrap(
      state,
      A7BrowseView(thumbnailService: thumbnails),
    ));
    await tester.pumpAndSettle();
    await tester.runAsync(() => state.scanRealDirectory(root.path));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('切换文件视图'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('空间视图（实验）'));
    await tester.pumpAndSettle();

    expect(find.byType(CustomScrollView), findsOneWidget);
    final offscreen = state.files[90];
    final last = state.files.last;
    expect(find.text('文档 · 120'), findsOneWidget);
    expect(thumbnails.calls.length, lessThan(120));
    expect(thumbnails.calls[offscreen.fullPath], isNull);

    final spatialScrollable = find.descendant(
      of: find.byType(CustomScrollView),
      matching: find.byType(Scrollable),
    );
    final scrollable = tester.state<ScrollableState>(spatialScrollable);
    scrollable.position.jumpTo(scrollable.position.maxScrollExtent);
    await tester.pumpAndSettle();

    expect(find.text(last.fullName), findsOneWidget);
    expect(thumbnails.calls[last.fullPath], greaterThan(0));
    expect(tester.takeException(), isNull);
  });
}

Widget _wrap(AppState state, Widget child) =>
    ChangeNotifierProvider<AppState>.value(
      value: state,
      child: MaterialApp(
        theme: A7ThemeBuilder.build(A7Theme.dark, isDark: true),
        home: Scaffold(body: child),
      ),
    );

class _CountingThumbnailService extends FileThumbnailService {
  final Map<String, int> calls = {};

  @override
  Future<String?> resolve(ArchiveFile file) async {
    calls[file.fullPath] = (calls[file.fullPath] ?? 0) + 1;
    return null;
  }
}
