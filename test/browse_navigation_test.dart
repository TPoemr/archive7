import 'dart:async';
import 'dart:io';

import 'package:archive7/core/state/app_state.dart';
import 'package:archive7/core/state/preferences_service.dart';
import 'package:archive7/core/state/models.dart';
import 'package:archive7/engine/process_archive_engine.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  group('文件浏览目录导航', () {
    late Directory tmp;

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('a7_browse_nav_');
    });

    tearDown(() async {
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });

    test('初始目录是绝对路径，上一级会真实切换并刷新', () async {
      final st = AppState(prefs: PreferencesService.memory());
      addTearDown(st.dispose);
      final child = Directory('${tmp.path}/a/b')..createSync(recursive: true);
      File('${child.path}/inside.txt').writeAsStringSync('inside');

      await st.scanRealDirectory(child.path);
      expect(p.equals(st.currentDir, child.path), isTrue);
      expect(st.canNavigateUp, isTrue);
      expect(st.files.any((f) => f.fullName == 'inside.txt'), isTrue);

      final moved = await st.navigateToParentDirectory();
      expect(moved, isTrue);
      expect(st.currentDir, p.join(tmp.path, 'a'));
      expect(Directory(st.currentDir).isAbsolute, isTrue);
      expect(
          st.files.any((f) => f.name == 'b' && f.kind == 'directory'), isTrue);
    });

    test('相对或空的旧目录值会规范到真实绝对目录', () {
      final home = AppState.normalizeDirectoryPath('.');
      expect(Directory(home).isAbsolute, isTrue);
      expect(AppState.normalizeDirectoryPath(''), home);
      expect(AppState.normalizeDirectoryPath('~'), home);
    });
  });

  test('压缩完成后自动切到产物目录并选中新归档', () async {
    final engine = ProcessArchiveEngine();
    if (!await engine.isAvailable()) return;

    final tmp = await Directory.systemTemp.createTemp('a7_compress_visible_');
    addTearDown(() async {
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });
    final sourceDir = Directory('${tmp.path}/source')..createSync();
    final source = File('${sourceDir.path}/payload.txt')
      ..writeAsStringSync('new archive payload');
    final outputDir = Directory('${tmp.path}/output')..createSync();
    final output = '${outputDir.path}/fresh.zip';

    final st = AppState(prefs: PreferencesService.memory());
    addTearDown(st.dispose);
    await st.scanRealDirectory(tmp.path);

    final task = st.addTask(
      name: 'fresh.zip',
      sub: '正在压缩',
      color: Colors.blue,
      total: 1,
      op: 'compress',
      source: source.path,
      output: output,
      format: 'zip',
      sources: [source.path],
      inputBytes: await source.length(),
    );
    final done = Completer<void>();
    st.runTask(task, onDone: (_) {
      if (!done.isCompleted) done.complete();
    });
    await done.future.timeout(const Duration(seconds: 15));

    expect(task.state, TaskState.done, reason: task.why);
    expect(p.normalize(st.currentDir), p.normalize(outputDir.path));
    expect(st.files.any((f) => p.equals(f.fullPath, output)), isTrue);
    expect(p.equals(st.focusedArchiveFile!.fullPath, output), isTrue);
    expect(st.selected.contains(st.indexOfPath(output)), isTrue);
  });
}
