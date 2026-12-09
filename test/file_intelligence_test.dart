import 'dart:io';

import 'package:archive7/core/files/archive_version_service.dart';
import 'package:archive7/core/files/file_conflict_service.dart';
import 'package:archive7/core/files/file_timeline_service.dart';
import 'package:archive7/core/files/smart_collection_service.dart';
import 'package:archive7/core/state/app_paths.dart';
import 'package:archive7/core/state/file_view_model.dart';
import 'package:archive7/core/state/models.dart';
import 'package:archive7/core/sync/sync_center_state.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

ArchiveFile _file(String path, int size) => ArchiveFile(
      name: p.basenameWithoutExtension(path),
      ext: p.extension(path).replaceAll('.', ''),
      size: '$size',
      packed: '$size',
      ratio: 0,
      type: '文件',
      date: '',
      crc: '',
      kind: 'file',
      path: p.dirname(path),
      color: const Color(0xFF5B6CFF),
      sizeBytes: size,
      fullPath: path,
    );

void main() {
  test('重复候选只在全量 SHA-256 一致时成立', () async {
    final root = Directory.systemTemp.createTempSync('a7-duplicates-');
    addTearDown(() => _deleteDirectory(root));
    final left = File('${root.path}/left.bin')..writeAsBytesSync([1, 2, 3, 4]);
    final right = File('${root.path}/right.bin')
      ..writeAsBytesSync([1, 2, 3, 4]);
    final different = File('${root.path}/different.bin')
      ..writeAsBytesSync([1, 2, 3, 5]);

    final matches = await SmartCollectionService.scan(
      [_file(left.path, 4), _file(right.path, 4), _file(different.path, 4)],
      FileSmartFilter.duplicates,
    );

    expect(matches, {p.normalize(left.path), p.normalize(right.path)});
    expect(matches, isNot(contains(p.normalize(different.path))));
  });

  test('最近修改按真实文件时间筛选', () async {
    final root = Directory.systemTemp.createTempSync('a7-recent-');
    addTearDown(() => _deleteDirectory(root));
    final recent = File('${root.path}/recent.txt')..writeAsStringSync('new');
    final old = File('${root.path}/old.txt')..writeAsStringSync('old');
    await old
        .setLastModified(DateTime.now().subtract(const Duration(days: 30)));

    final matches = await SmartCollectionService.scan(
      [_file(recent.path, 3), _file(old.path, 3)],
      FileSmartFilter.recent,
    );

    expect(matches, {p.normalize(recent.path)});
  });

  test('冲突上下文识别副本并可安全归档', () async {
    final root = Directory.systemTemp.createTempSync('a7-conflict-');
    addTearDown(() => _deleteDirectory(root));
    final current = File('${root.path}/note.txt')..writeAsStringSync('local');
    final copy =
        File('${root.path}/note.sync-conflict-20261125-120000-device.txt')
          ..writeAsStringSync('remote');

    final contexts = FileConflictService.scan(
      visiblePaths: [current.path, copy.path],
      syncFolders: const [],
      syncConflicts: const [],
    );
    expect(contexts, hasLength(1));
    expect(contexts.single.currentPath, p.normalize(current.path));
    expect(contexts.single.copies.single.path, p.normalize(copy.path));

    expect(await FileConflictService.archiveCopy(copy.path), isTrue);
    expect(await copy.exists(), isFalse);
    final archived = Directory('${root.path}/.a7-conflict-archive');
    expect(await archived.exists(), isTrue);
    expect(await archived.list().length, 1);
  });

  test('时间线汇总归档版本与 Syncthing 版本并支持恢复', () async {
    final root = Directory.systemTemp.createTempSync('a7-timeline-');
    final previousOverride = AppPaths.overrideDataDir;
    AppPaths.overrideDataDir = root.path;
    addTearDown(() async {
      AppPaths.overrideDataDir = previousOverride;
      await _deleteDirectory(root);
    });

    final syncRoot = Directory('${root.path}/sync')..createSync();
    final current = File('${syncRoot.path}/note.txt')..writeAsStringSync('v1');
    final version = await ArchiveVersionService.backup(
      current.path,
      note: 'first version',
      operation: 'edit',
    );
    current.writeAsStringSync('v2');
    final syncVersionDir = Directory('${syncRoot.path}/.stversions')
      ..createSync();
    final syncVersion = File('${syncVersionDir.path}/note.txt')
      ..writeAsStringSync('sync-v1');

    final entries = await FileTimelineService.build(
      current.path,
      syncFolders: [
        SyncFolder(
          id: 'sync',
          name: '同步',
          localPath: syncRoot.path,
          remotePath: '/Sync',
        ),
      ],
    );

    expect(
        entries.any((entry) => entry.kind == FileTimelineKind.current), isTrue);
    expect(
        entries.any((entry) => entry.kind == FileTimelineKind.archiveVersion),
        isTrue);
    expect(entries.any((entry) => entry.kind == FileTimelineKind.syncVersion),
        isTrue);
    expect(entries.any((entry) => p.equals(entry.path, version)), isTrue);
    expect(
        entries.any((entry) => p.equals(entry.path, syncVersion.path)), isTrue);

    await FileTimelineService.restore(current.path, version);
    expect(await current.readAsString(), 'v1');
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
