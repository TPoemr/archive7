import 'dart:async';
import 'dart:io';

import 'package:archive7/core/files/directory_metrics_service.dart';
import 'package:archive7/core/state/app_state.dart';
import 'package:archive7/core/state/models.dart';
import 'package:archive7/core/state/preferences_service.dart';
import 'package:archive7/core/theme/theme_extension.dart';
import 'package:archive7/ui/widgets/inspector.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

class _ControlledFolderState extends AppState {
  _ControlledFolderState() : super(prefs: PreferencesService.memory());

  final requests = <String, Completer<FolderPreviewMetrics>>{};

  @override
  Future<FolderPreviewMetrics> inspectFolder(
    String path, {
    bool force = false,
  }) =>
      requests
          .putIfAbsent(
            path,
            () => Completer<FolderPreviewMetrics>(),
          )
          .future;
}

void main() {
  testWidgets('文件夹预览显示真实大小、子项和快捷操作', (tester) async {
    late Directory tmp;
    await tester.runAsync(() async {
      tmp = await Directory.systemTemp.createTemp('a7_folder_preview_');
      File('${tmp.path}/large.bin').writeAsBytesSync(List.filled(2048, 1));
      final nested = Directory('${tmp.path}/nested')..createSync();
      File('${nested.path}/inside.txt').writeAsStringSync('inside');
      await DirectoryMetricsService.inspectFolder(tmp.path, force: true);
    });
    addTearDown(() {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });

    final file = ArchiveFile(
      name: tmp.path.split('/').last,
      ext: '',
      size: '—',
      packed: '—',
      ratio: 0,
      type: '文件夹',
      date: '',
      crc: '—',
      kind: 'directory',
      path: tmp.parent.path,
      color: const Color(0xFF60A5FA),
      fullPath: tmp.path,
    );
    final st = AppState(prefs: PreferencesService.memory());
    addTearDown(st.dispose);
    st.setFiles([file]);
    st.focusFile(0);

    await tester.pumpWidget(
      ChangeNotifierProvider<AppState>.value(
        value: st,
        child: MaterialApp(
          theme: ThemeData(
            extensions: const [A7Theme.dark],
            useMaterial3: true,
          ),
          home: Scaffold(
            body: SizedBox(
                width: 420, height: 800, child: A7Inspector(file: file)),
          ),
        ),
      ),
    );
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 250)),
    );
    await tester.pump();

    expect(find.text(file.name), findsWidgets);
    expect(find.text('打开文件夹'), findsOneWidget);
    expect(find.text('压缩此文件夹'), findsOneWidget);
    expect(find.text('系统打开'), findsOneWidget);
    expect(find.textContaining('2 个文件'), findsOneWidget);
  });

  testWidgets('文件夹预览丢弃旧路径异步结果', (tester) async {
    final st = _ControlledFolderState();
    addTearDown(st.dispose);
    const first = ArchiveFile(
      name: 'first-folder',
      ext: '',
      size: '—',
      packed: '—',
      ratio: 0,
      type: '文件夹',
      date: '',
      crc: '—',
      kind: 'directory',
      path: '/tmp',
      color: Color(0xFF60A5FA),
      fullPath: '/tmp/first-folder',
    );
    const second = ArchiveFile(
      name: 'second-folder',
      ext: '',
      size: '—',
      packed: '—',
      ratio: 0,
      type: '文件夹',
      date: '',
      crc: '—',
      kind: 'directory',
      path: '/tmp',
      color: Color(0xFF60A5FA),
      fullPath: '/tmp/second-folder',
    );

    Widget host(ArchiveFile file) => ChangeNotifierProvider<AppState>.value(
          value: st,
          child: MaterialApp(
            theme: ThemeData(
              extensions: const [A7Theme.dark],
              useMaterial3: true,
            ),
            home: Scaffold(
              body: SizedBox(
                width: 420,
                height: 800,
                child: A7Inspector(file: file),
              ),
            ),
          ),
        );

    FolderPreviewMetrics metrics(String path, String child) =>
        FolderPreviewMetrics(
          path: path,
          name: path.split('/').last,
          bytes: 1024,
          fileCount: 1,
          folderCount: 0,
          modified: null,
          children: [
            FolderChildMetric(
              name: child,
              path: '$path/$child',
              bytes: 1024,
              isDirectory: false,
            ),
          ],
          inaccessibleCount: 0,
          updatedAt: DateTime(2026),
        );

    await tester.pumpWidget(host(first));
    await tester.pump();
    expect(st.requests, contains(first.fullPath));
    await tester.pumpWidget(host(second));
    await tester.pump();
    expect(st.requests, contains(second.fullPath));

    st.requests[second.fullPath]!.complete(
      metrics(second.fullPath, 'new-child.txt'),
    );
    await tester.pump();
    expect(find.text('new-child.txt'), findsOneWidget);

    st.requests[first.fullPath]!.complete(
      metrics(first.fullPath, 'old-child.txt'),
    );
    await tester.pump();
    expect(find.text('new-child.txt'), findsOneWidget);
    expect(find.text('old-child.txt'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });
}
