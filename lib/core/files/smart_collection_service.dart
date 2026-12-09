import 'dart:io';

import 'package:path/path.dart' as p;

import '../state/models.dart';
import '../state/file_view_model.dart';
import '../sync/sync_center_state.dart';
import '../trash/scanner_io.dart';
import 'file_conflict_service.dart';

class SmartCollectionService {
  const SmartCollectionService._();

  static Future<Set<String>> scan(
    List<ArchiveFile> files,
    FileSmartFilter filter, {
    List<SyncFolder> syncFolders = const [],
    List<SyncConflict> syncConflicts = const [],
    Duration recentWindow = const Duration(days: 7),
  }) async {
    switch (filter) {
      case FileSmartFilter.all:
      case FileSmartFilter.large:
      case FileSmartFilter.syncFolders:
      case FileSmartFilter.archives:
        return files.map((file) => p.normalize(file.fullPath)).toSet();
      case FileSmartFilter.recent:
        return _recent(files, recentWindow);
      case FileSmartFilter.duplicates:
        return _duplicates(files);
      case FileSmartFilter.conflicts:
        return FileConflictService.scan(
          visiblePaths: files.map((file) => file.fullPath).toList(),
          syncFolders: syncFolders,
          syncConflicts: syncConflicts,
        ).map((context) => context.currentPath).toSet();
    }
  }

  static Future<Set<String>> _recent(
    List<ArchiveFile> files,
    Duration window,
  ) async {
    final cutoff = DateTime.now().subtract(window);
    final out = <String>{};
    for (final file in files) {
      if (file.fullPath.isEmpty || file.kind == 'directory') continue;
      try {
        final stat = await File(file.fullPath).stat();
        if (!stat.modified.isBefore(cutoff)) {
          out.add(p.normalize(file.fullPath));
        }
      } catch (_) {}
    }
    return out;
  }

  static Future<Set<String>> _duplicates(List<ArchiveFile> files) async {
    final bySize = <int, List<ArchiveFile>>{};
    for (final file in files) {
      if (file.kind == 'directory' ||
          file.sizeBytes <= 0 ||
          file.fullPath.isEmpty) {
        continue;
      }
      bySize.putIfAbsent(file.sizeBytes, () => []).add(file);
    }

    final duplicates = <String>{};
    for (final bucket in bySize.values) {
      if (bucket.length < 2) continue;
      final byPrefix = <String, List<ArchiveFile>>{};
      for (final file in bucket) {
        final hash = await ScannerIO.hashOf(file.fullPath);
        if (hash == null) continue;
        byPrefix.putIfAbsent(hash, () => []).add(file);
      }
      for (final candidates in byPrefix.values) {
        if (candidates.length < 2) continue;
        final byFullHash = <String, List<ArchiveFile>>{};
        for (final file in candidates) {
          final hash = await ScannerIO.fullHashOf(file.fullPath);
          if (hash == null) continue;
          byFullHash.putIfAbsent(hash, () => []).add(file);
        }
        for (final group in byFullHash.values) {
          if (group.length < 2) continue;
          duplicates.addAll(group.map((file) => p.normalize(file.fullPath)));
        }
      }
    }
    return duplicates;
  }
}
