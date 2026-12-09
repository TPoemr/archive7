import 'dart:io';

import 'package:path/path.dart' as p;

import '../../core/files/archive_version_service.dart';
import '../../core/files/file_conflict_service.dart';
import 'sync_backend.dart';
import 'sync_center_state.dart';

class SyncConflictResolver {
  const SyncConflictResolver._();

  static Future<bool> resolve(
    String folderRoot,
    SyncConflict conflict,
    ConflictResolutionPolicy policy,
  ) async {
    if (policy == ConflictResolutionPolicy.keepBoth) return true;
    if (policy == ConflictResolutionPolicy.manual) return false;

    final root = p.normalize(folderRoot);
    bool safeRelative(String value) =>
        value.isNotEmpty &&
        !p.isAbsolute(value) &&
        !value.contains('\\u0000') &&
        !value.split('/').any((part) => part == '..' || part == '.');
    if (!safeRelative(conflict.path) ||
        (conflict.conflictPath.isNotEmpty &&
            !safeRelative(conflict.conflictPath))) {
      throw const SyncException(SyncFailureCode.invalidPath, '冲突路径不安全');
    }
    final original = p.normalize(p.join(root, conflict.path));
    if (!p.isWithin(root, original)) {
      throw const SyncException(SyncFailureCode.invalidPath, '冲突路径不安全');
    }
    if (!await File(original).exists() || await Link(original).exists()) {
      throw const SyncException(SyncFailureCode.notFound, '冲突原文件不存在');
    }

    final copies = FileConflictService.copiesFor(original);
    final File copy;
    if (conflict.conflictPath.isNotEmpty) {
      final candidate = p.normalize(p.join(root, conflict.conflictPath));
      if (!p.isWithin(root, candidate) || !await File(candidate).exists()) {
        throw const SyncException(SyncFailureCode.notFound, '冲突副本不存在');
      }
      copy = File(candidate);
    } else if (copies.isNotEmpty) {
      copy = File(copies.first.path);
    } else {
      throw const SyncException(SyncFailureCode.notFound, '冲突副本不存在');
    }
    if (await Link(copy.path).exists()) {
      throw const SyncException(SyncFailureCode.invalidPath, '冲突副本不能是符号链接');
    }

    final chooseRemote = policy == ConflictResolutionPolicy.keepRemote ||
        (policy == ConflictResolutionPolicy.newest &&
            (conflict.remoteModified != null && conflict.localModified != null
                ? conflict.remoteModified!.isAfter(conflict.localModified!)
                : (await copy.stat())
                    .modified
                    .isAfter((await File(original).stat()).modified)));

    if (chooseRemote) {
      await ArchiveVersionService.backup(
        original,
        note: '冲突裁决前自动备份',
        operation: 'conflict-resolution',
      );
      await copy.copy(original);
    }
    await FileConflictService.archiveCopy(copy.path);
    return true;
  }
}
