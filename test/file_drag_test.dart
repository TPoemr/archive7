import 'package:archive7/core/state/app_state.dart';
import 'package:archive7/core/state/models.dart';
import 'package:archive7/core/state/preferences_service.dart';
import 'package:archive7/core/theme/app_theme.dart';
import 'package:archive7/core/theme/theme_extension.dart';
import 'package:archive7/ui/widgets/file_table.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

void main() {
  testWidgets('列表模式可把文件拖到目录行触发移动', (tester) async {
    await tester.binding.setSurfaceSize(const Size(900, 600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final st = AppState(prefs: PreferencesService.memory());
    addTearDown(st.dispose);
    final files = [
      const ArchiveFile(
        name: 'report',
        ext: 'txt',
        size: '1 KB',
        packed: '—',
        ratio: 0,
        type: 'TXT',
        date: '',
        crc: '—',
        kind: 'code',
        path: '/tmp',
        color: Colors.blue,
        fullPath: '/tmp/report.txt',
      ),
      const ArchiveFile(
        name: 'destination',
        ext: '',
        size: '—',
        packed: '—',
        ratio: 0,
        type: '文件夹',
        date: '',
        crc: '—',
        kind: 'directory',
        path: '/tmp',
        color: Colors.amber,
        fullPath: '/tmp/destination',
      ),
    ];
    String? droppedSource;
    String? droppedDestination;
    await tester.pumpWidget(
      ChangeNotifierProvider<AppState>.value(
        value: st,
        child: MaterialApp(
          theme: A7ThemeBuilder.build(A7Theme.dark, isDark: true),
          home: Scaffold(
            body: A7FileTable(
              files: files,
              selected: const {0},
              gridMode: false,
              currentFile: 0,
              onSelect: (_) {},
              onMoveToDirectory: (sources, destination) {
                droppedSource = sources.single;
                droppedDestination = destination;
              },
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    final badges = find.byType(A7FileBadge);
    expect(badges, findsNWidgets(2));
    final from = tester.getCenter(badges.at(0));
    final to = tester.getCenter(badges.at(1));
    await tester.dragFrom(from, to - from);
    await tester.pumpAndSettle();
    expect(droppedSource, '/tmp/report.txt');
    expect(droppedDestination, '/tmp/destination');
  });
}
