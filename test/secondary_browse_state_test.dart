import 'dart:async';

import 'package:archive7/core/state/models.dart';
import 'package:archive7/core/state/secondary_browse_state.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  test('副栏刷新保持路径选择，切换目录清空', () async {
    final state = SecondaryBrowseState(
      initialDirectory: '/tmp/a',
      scanDirectory: (_) async => [_file('/tmp/a/one.txt')],
    );
    addTearDown(state.dispose);
    await state.scan('/tmp/a');
    state.select('/tmp/a/one.txt');

    await state.scan('/tmp/a');
    expect(state.selectedPaths, {'/tmp/a/one.txt'});
    expect(state.focusedFile?.fullPath, '/tmp/a/one.txt');

    await state.scan('/tmp/b');
    expect(state.selectedPaths, isEmpty);
    expect(state.focusedFile, isNull);
  });

  test('旧目录扫描不能覆盖新目录', () async {
    final first = Completer<List<ArchiveFile>>();
    final second = Completer<List<ArchiveFile>>();
    final state = SecondaryBrowseState(
      initialDirectory: '/tmp/a',
      scanDirectory: (directory) => p.equals(directory, '/tmp/a')
          ? first.future
          : p.equals(directory, '/tmp/b')
              ? second.future
              : throw ArgumentError.value(directory),
    );
    addTearDown(state.dispose);

    final stale = state.scan('/tmp/a');
    final current = state.scan('/tmp/b');
    first.complete([_file('/tmp/a/old.txt')]);
    await stale;
    expect(state.files, isEmpty);

    second.complete([_file('/tmp/b/new.txt')]);
    await current;
    expect(state.files.single.fullPath, '/tmp/b/new.txt');
  });
}

ArchiveFile _file(String path) => ArchiveFile(
      name: p.basename(path),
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
