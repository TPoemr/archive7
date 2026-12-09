import 'dart:io';

import 'package:path/path.dart' as p;

import '../sync/sync_center_state.dart';
import '../trash/scanner_io.dart' show ScannerIO;

class FileConflictCopy {
  const FileConflictCopy({
    required this.path,
    required this.modified,
    required this.bytes,
  });

  final String path;
  final DateTime modified;
  final int bytes;
}

class FileConflictContext {
  const FileConflictContext({
    required this.currentPath,
    this.copies = const [],
    this.syncConflict,
  });

  final String currentPath;
  final List<FileConflictCopy> copies;
  final SyncConflict? syncConflict;

  bool get hasCopies => copies.isNotEmpty;
}

class FileConflictService {
  const FileConflictService._();

  static const _conflictMarker = '.sync-conflict-';

  static bool isConflictCopy(String path) =>
      p.basename(path).contains(_conflictMarker);

  static String? originalPath(String conflictPath) {
    final name = p.basename(conflictPath);
    final marker = name.indexOf(_conflictMarker);
    if (marker <= 0) return null;
    final base = name.substring(0, marker);
    final suffix = name.substring(marker + _conflictMarker.length);
    final dot = suffix.lastIndexOf('.');
    final ext = dot > 0 ? suffix.substring(dot) : '';
    return p.join(p.dirname(conflictPath), '$base$ext');
  }

  static List<FileConflictCopy> copiesFor(String currentPath) {
    final file = File(currentPath);
    final directory = file.parent;
    if (!directory.existsSync()) return const [];
    final name = p.basename(currentPath);
    final dot = name.lastIndexOf('.');
    final base = dot > 0 ? name.substring(0, dot) : name;
    final ext = dot > 0 ? name.substring(dot) : '';
    final prefix = '$base.sync-conflict-';
    final copies = <FileConflictCopy>[];
    try {
      for (final entity in directory.listSync(followLinks: false)) {
        if (entity is! File) continue;
        final candidate = p.basename(entity.path);
        if (!candidate.startsWith(prefix)) continue;
        if (ext.isNotEmpty && !candidate.endsWith(ext)) continue;
        try {
          final stat = entity.statSync();
          copies.add(FileConflictCopy(
            path: entity.path,
            modified: stat.modified,
            bytes: stat.size,
          ));
        } catch (_) {
          continue;
        }
      }
    } catch (_) {
      return const [];
    }
    copies.sort((a, b) => b.modified.compareTo(a.modified));
    return List.unmodifiable(copies);
  }

  static List<FileConflictContext> scan({
    required List<String> visiblePaths,
    required List<SyncFolder> syncFolders,
    required List<SyncConflict> syncConflicts,
  }) {
    final visible = visiblePaths.map(p.normalize).toSet();
    final contexts = <String, FileConflictContext>{};

    void addCopy(String currentPath, FileConflictCopy copy) {
      final normalized = p.normalize(currentPath);
      final existing = contexts[normalized];
      contexts[normalized] = FileConflictContext(
        currentPath: normalized,
        copies: [
          ...?existing?.copies,
          if (!(existing?.copies.any((item) => item.path == copy.path) ??
              false))
            copy,
        ],
        syncConflict: existing?.syncConflict,
      );
    }

    for (final path in visible) {
      if (isConflictCopy(path)) {
        final original = originalPath(path);
        if (original == null) continue;
        try {
          final stat = File(path).statSync();
          addCopy(
              original,
              FileConflictCopy(
                path: path,
                modified: stat.modified,
                bytes: stat.size,
              ));
        } catch (_) {
          continue;
        }
      } else {
        for (final copy in copiesFor(path)) {
          addCopy(path, copy);
        }
      }
    }

    for (final conflict in syncConflicts) {
      SyncFolder? folder;
      for (final candidate in syncFolders) {
        if (candidate.id == conflict.folderId) {
          folder = candidate;
          break;
        }
      }
      if (folder == null) continue;
      final currentPath = p.normalize(p.join(folder.localPath, conflict.path));
      if (!visible.contains(currentPath)) continue;
      final existing = contexts[currentPath];
      contexts[currentPath] = FileConflictContext(
        currentPath: currentPath,
        copies: existing?.copies ?? const [],
        syncConflict: conflict,
      );
    }

    return contexts.values.toList()
      ..sort((a, b) => a.currentPath.compareTo(b.currentPath));
  }

  static Future<bool> archiveCopy(String copyPath) async {
    final source = File(copyPath);
    if (!await source.exists()) return false;
    final directory =
        Directory(p.join(source.parent.path, '.a7-conflict-archive'));
    await directory.create(recursive: true);
    final stamp = DateTime.now().microsecondsSinceEpoch;
    var target = p.join(directory.path, '$stamp-${p.basename(copyPath)}');
    var suffix = 1;
    while (await File(target).exists()) {
      target = p.join(directory.path, '$stamp-$suffix-${p.basename(copyPath)}');
      suffix++;
    }
    await source.rename(target);
    return true;
  }

  static Future<int> archiveAll(String currentPath) async {
    final copies = copiesFor(currentPath);
    var count = 0;
    for (final copy in copies) {
      if (await archiveCopy(copy.path)) count++;
    }
    return count;
  }

  static Future<bool> sameContent(String left, String right) async {
    if (!await File(left).exists() || !await File(right).exists()) return false;
    final leftSize = await File(left).length();
    final rightSize = await File(right).length();
    if (leftSize != rightSize) return false;
    final leftHash = await ScannerIO.fullHashOf(left);
    final rightHash = await ScannerIO.fullHashOf(right);
    return leftHash != null && leftHash == rightHash;
  }
}
