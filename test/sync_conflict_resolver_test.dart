import 'dart:io';

import 'package:archive7/core/state/app_paths.dart';
import 'package:archive7/core/sync/sync_backend.dart';
import 'package:archive7/core/sync/sync_center_state.dart';
import 'package:archive7/core/sync/sync_conflict_resolver.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  test('冲突裁决支持本地、远端、较新和保留两者', () async {
    final root = Directory.systemTemp.createTempSync('a7-resolve-');
    final previousOverride = AppPaths.overrideDataDir;
    AppPaths.overrideDataDir = root.path;
    addTearDown(() {
      AppPaths.overrideDataDir = previousOverride;
      root.deleteSync(recursive: true);
    });

    Future<({File original, File copy, SyncConflict conflict})> fixture(
      String name, {
      required String local,
      required String remote,
      required DateTime localTime,
      required DateTime remoteTime,
    }) async {
      final directory = Directory(p.join(root.path, name))..createSync();
      final original = File(p.join(directory.path, '$name.txt'))
        ..writeAsStringSync(local);
      final copy = File(p.join(
        directory.path,
        '$name.sync-conflict-20261125-120000-PEER.txt',
      ))
        ..writeAsStringSync(remote);
      await original.setLastModified(localTime);
      await copy.setLastModified(remoteTime);
      return (
        original: original,
        copy: copy,
        conflict: SyncConflict(
          id: name,
          folderId: 'folder',
          path: '$name/$name.txt',
          conflictPath: '$name/${p.basename(copy.path)}',
          detectedAt: remoteTime,
          localModified: localTime,
          remoteModified: remoteTime,
        ),
      );
    }

    final keepLocal = await fixture('local',
        local: 'local',
        remote: 'remote',
        localTime: DateTime(2026, 1, 1),
        remoteTime: DateTime(2026, 1, 2));
    expect(
        await SyncConflictResolver.resolve(
            root.path, keepLocal.conflict, ConflictResolutionPolicy.keepLocal),
        isTrue);
    expect(await keepLocal.original.readAsString(), 'local');
    expect(await keepLocal.copy.exists(), isFalse);

    final keepRemote = await fixture('remote',
        local: 'local',
        remote: 'remote',
        localTime: DateTime(2026, 1, 1),
        remoteTime: DateTime(2026, 1, 2));
    expect(
        await SyncConflictResolver.resolve(root.path, keepRemote.conflict,
            ConflictResolutionPolicy.keepRemote),
        isTrue);
    expect(await keepRemote.original.readAsString(), 'remote');
    expect(await keepRemote.copy.exists(), isFalse);

    final newest = await fixture('newest',
        local: 'new',
        remote: 'old',
        localTime: DateTime(2026, 1, 3),
        remoteTime: DateTime(2026, 1, 2));
    expect(
        await SyncConflictResolver.resolve(
            root.path, newest.conflict, ConflictResolutionPolicy.newest),
        isTrue);
    expect(await newest.original.readAsString(), 'new');

    final both = await fixture('both',
        local: 'local',
        remote: 'remote',
        localTime: DateTime(2026, 1, 1),
        remoteTime: DateTime(2026, 1, 2));
    expect(
        await SyncConflictResolver.resolve(
            root.path, both.conflict, ConflictResolutionPolicy.keepBoth),
        isTrue);
    expect(await both.original.readAsString(), 'local');
    expect(await both.copy.readAsString(), 'remote');
  });

  test('冲突裁决拒绝目录穿越', () async {
    final root = Directory.systemTemp.createTempSync('a7-resolve-safe-');
    addTearDown(() => root.deleteSync(recursive: true));
    final conflict = SyncConflict(
      id: 'unsafe',
      folderId: 'folder',
      path: '../outside.txt',
      detectedAt: DateTime(2026, 1, 2),
    );
    await expectLater(
      SyncConflictResolver.resolve(
          root.path, conflict, ConflictResolutionPolicy.keepLocal),
      throwsA(isA<SyncException>()),
    );
  });
}
