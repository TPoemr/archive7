import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../../files/file_conflict_service.dart';
import '../sync_center_state.dart';
import 'syncthing_path_guard.dart';

class SyncthingConflictScanner {
  SyncthingConflictScanner({required this.pathGuard, this.onError});

  final SyncthingFolderPathGuard pathGuard;
  final void Function(String path, Object error)? onError;
  static final _conflictName = RegExp(
    r'\.sync-conflict-\d{8}-\d{6}-[^.]+(?:\..+)?$',
  );

  List<SyncConflict> scan(String folderId, String configuredPath) {
    final rootPath = pathGuard.validateExistingFolderPath(configuredPath);
    final root = Directory(rootPath);
    final conflicts = <SyncConflict>[];
    final visited = <String>{};
    _visit(root, rootPath, folderId, visited, conflicts);
    conflicts.sort((a, b) => a.path.compareTo(b.path));
    return List<SyncConflict>.unmodifiable(conflicts);
  }

  void _visit(
    Directory directory,
    String rootPath,
    String folderId,
    Set<String> visited,
    List<SyncConflict> conflicts,
  ) {
    final canonical = p.canonicalize(directory.resolveSymbolicLinksSync());
    if (!visited.add(canonical)) return;
    List<FileSystemEntity> entries;
    try {
      entries = directory.listSync(followLinks: false);
    } catch (error) {
      onError?.call(directory.path, error);
      return;
    }
    for (final entity in entries) {
      final name = p.basename(entity.path);
      if (name == '.stfolder') continue;
      final type = FileSystemEntity.typeSync(entity.path, followLinks: false);
      if (type == FileSystemEntityType.link) continue;
      final relative = p.relative(entity.path, from: rootPath);
      // list(followLinks:false) does not traverse links. Still check the
      // canonical descendant before stat/recursion as defense in depth.
      try {
        final resolved = entity.resolveSymbolicLinksSync();
        if (!p.isWithin(rootPath, resolved) && !p.equals(rootPath, resolved)) {
          onError?.call(
              entity.path, const FileSystemException('path escaped folder'));
          continue;
        }
        if (_conflictName.hasMatch(name)) {
          final original = FileConflictService.originalPath(entity.path);
          if (original == null) continue;
          final stat = entity.statSync();
          final modified = stat.modified;
          final originalStat = File(original).statSync();
          final identity = utf8.encode(
              '$folderId\u0000$relative\u0000${modified.microsecondsSinceEpoch}');
          conflicts.add(SyncConflict(
            id: sha256.convert(identity).toString(),
            folderId: folderId,
            path: p.relative(original, from: rootPath),
            conflictPath: relative,
            detectedAt: modified,
            localModified: originalStat.modified,
            remoteModified: modified,
          ));
        }
        if (type == FileSystemEntityType.directory) {
          _visit(
              Directory(entity.path), rootPath, folderId, visited, conflicts);
        }
      } catch (error) {
        onError?.call(entity.path, error);
      }
    }
  }
}
