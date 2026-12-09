import 'package:archive7/core/state/app_state.dart';
import 'package:archive7/core/state/models.dart';
import 'package:archive7/core/state/preferences_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('排序与刷新后选择和焦点保持同一路径', () {
    final state = AppState(prefs: PreferencesService.memory());
    addTearDown(state.dispose);
    final a = _file('/tmp/a.txt');
    final b = _file('/tmp/b.txt');
    final c = _file('/tmp/c.txt');
    state.setFiles([a, b, c]);
    state.focusFile(1);
    state.toggleSelect(1);

    state.setFiles(
        [_file('/tmp/c.txt'), _file('/tmp/a.txt'), _file('/tmp/b.txt')]);

    expect(state.selected, {2});
    expect(state.focusedFile, 2);
    expect(state.focusedArchiveFile?.fullPath, '/tmp/b.txt');
    expect(state.selectedPaths, {'/tmp/b.txt'});
  });

  test('选择按路径持久化并在重启后恢复', () async {
    final prefs = PreferencesService.memory();
    final first = AppState(prefs: prefs);
    first.setFiles([_file('/tmp/a.txt'), _file('/tmp/b.txt')]);
    first.selectFileAt(1);
    prefs.flushNow();
    first.dispose();

    final restored = AppState(prefs: prefs);
    addTearDown(restored.dispose);
    restored.restoreFromPrefs();
    restored.setFiles([_file('/tmp/b.txt'), _file('/tmp/a.txt')]);

    expect(restored.selected, {0});
    expect(restored.selectedPaths, {'/tmp/b.txt'});
  });

  test('文件消失后不会把选择转移到别的索引', () {
    final state = AppState(prefs: PreferencesService.memory());
    addTearDown(state.dispose);
    state.setFiles([_file('/tmp/a.txt'), _file('/tmp/b.txt')]);
    state.selectFileAt(1);
    state.focusFile(1);

    state.setFiles([_file('/tmp/a.txt')]);

    expect(state.selected, isEmpty);
    expect(state.selectedCount, 0);
    expect(state.focusedArchiveFile, isNull);
  });
}

ArchiveFile _file(String path) => ArchiveFile(
      name: path.split('/').last,
      ext: 'txt',
      size: '1 B',
      packed: '—',
      ratio: 0,
      type: '文本',
      date: '',
      crc: '',
      kind: 'code',
      path: '.',
      color: const Color(0xFF5B6CFF),
      fullPath: path,
    );
