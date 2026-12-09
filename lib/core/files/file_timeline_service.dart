import 'dart:io';

import 'package:path/path.dart' as p;

import '../sync/sync_center_state.dart';
import 'archive_version_service.dart';
import 'file_conflict_service.dart';
import 'file_undo_history.dart';

enum FileTimelineKind { current, archiveVersion, syncVersion, conflict, undo }

class FileTimelineEntry {
  const FileTimelineEntry({
    required this.path,
    required this.modified,
    required this.kind,
    required this.title,
    this.detail = '',
  });

  final String path;
  final DateTime modified;
  final FileTimelineKind kind;
  final String title;
  final String detail;

  bool get canRestore => kind != FileTimelineKind.current;
}

class FileTimelineService {
  const FileTimelineService._();

  static Future<List<FileTimelineEntry>> build(
    String currentPath, {
    List<SyncFolder> syncFolders = const [],
    FileUndoHistory? undoHistory,
  }) async {
    final normalized = p.normalize(currentPath);
    final entries = <FileTimelineEntry>[];
    final current = File(normalized);
    if (await current.exists()) {
      final stat = await current.stat();
      entries.add(FileTimelineEntry(
        path: normalized,
        modified: stat.modified,
        kind: FileTimelineKind.current,
        title: '当前版本',
        detail: '${stat.size} 字节',
      ));
    }

    for (final version in await ArchiveVersionService.list(normalized)) {
      entries.add(FileTimelineEntry(
        path: version.path,
        modified: version.modified,
        kind: FileTimelineKind.archiveVersion,
        title:
            version.operation.isEmpty ? '归档版本' : '归档版本 · ${version.operation}',
        detail: [
          '${version.bytes} 字节',
          if (version.note.isNotEmpty) version.note,
          if (version.groupId.isNotEmpty) '事务 ${version.groupId}',
        ].join(' · '),
      ));
    }

    entries.addAll(await _syncVersions(normalized, syncFolders));

    for (final copy in FileConflictService.copiesFor(normalized)) {
      entries.add(FileTimelineEntry(
        path: copy.path,
        modified: copy.modified,
        kind: FileTimelineKind.conflict,
        title: '冲突副本',
        detail: '${copy.bytes} 字节 · ${p.basename(copy.path)}',
      ));
    }

    if (undoHistory != null) {
      for (final undo in undoHistory.entriesForPath(normalized)) {
        final snapshot = undoHistory.beforeSnapshotPath(undo, normalized);
        if (snapshot == null || !await File(snapshot).exists()) continue;
        final stat = await File(snapshot).stat();
        entries.add(FileTimelineEntry(
          path: snapshot,
          modified: undo.createdAt ?? stat.modified,
          kind: FileTimelineKind.undo,
          title: undo.label,
          detail: '撤销历史 · 操作前快照',
        ));
      }
    }

    entries.sort((a, b) => b.modified.compareTo(a.modified));
    return List.unmodifiable(entries);
  }

  static Future<List<FileTimelineEntry>> _syncVersions(
    String currentPath,
    List<SyncFolder> syncFolders,
  ) async {
    final out = <FileTimelineEntry>[];
    final name = p.basename(currentPath);
    for (final folder in syncFolders) {
      final root = p.normalize(folder.localPath);
      if (!p.isWithin(root, currentPath)) continue;
      final relative = p.relative(currentPath, from: root);
      final versionRoot = Directory(p.join(root, '.stversions'));
      if (!await versionRoot.exists()) continue;
      final candidate = p.join(versionRoot.path, relative);
      final files = <File>[];
      if (await File(candidate).exists()) files.add(File(candidate));
      if (await Directory(candidate).exists()) {
        await for (final entity
            in Directory(candidate).list(followLinks: false, recursive: true)) {
          if (entity is File) files.add(entity);
        }
      }
      for (final file in files) {
        if (p.basename(file.path) != name &&
            !p.basename(file.path).startsWith(name)) {
          continue;
        }
        final stat = await file.stat();
        out.add(FileTimelineEntry(
          path: file.path,
          modified: stat.modified,
          kind: FileTimelineKind.syncVersion,
          title: 'Syncthing 版本',
          detail: '${stat.size} 字节 · ${p.basename(file.path)}',
        ));
      }
    }
    return out;
  }

  static Future<String> restore(String currentPath, String versionPath) async {
    final backup = await ArchiveVersionService.backup(
      currentPath,
      note: '时间线恢复前自动备份',
      operation: 'timeline-restore',
    );
    await File(versionPath).copy(currentPath);
    return backup;
  }
}
