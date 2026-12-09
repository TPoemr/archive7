import 'dart:convert';
import 'dart:io';

import '../sync_backend.dart';

enum SeafileEntryKind { directory, file }

class SeafileEntry {
  const SeafileEntry({
    required this.path,
    required this.kind,
    this.size = 0,
    this.hash,
    this.version,
    this.modified,
  });

  final String path;
  final SeafileEntryKind kind;
  final int size;
  final String? hash;
  final String? version;
  final int? modified;

  bool get isFile => kind == SeafileEntryKind.file;

  Map<String, dynamic> toJson() => {
        'path': path,
        'kind': kind.name,
        'size': size,
        if (hash != null) 'hash': hash,
        if (version != null) 'version': version,
        if (modified != null) 'modified': modified,
      };

  factory SeafileEntry.fromJson(Map<String, dynamic> json) => SeafileEntry(
        path: '${json['path'] ?? ''}',
        kind: json['kind'] == 'directory'
            ? SeafileEntryKind.directory
            : SeafileEntryKind.file,
        size: (json['size'] as num?)?.toInt() ?? 0,
        hash: json['hash']?.toString(),
        version: json['version']?.toString(),
        modified: (json['modified'] as num?)?.toInt(),
      );
}

typedef SeafileManifest = Map<String, SeafileEntry>;

bool sameSeafileFile(SeafileEntry? left, SeafileEntry? right) =>
    left != null &&
    right != null &&
    left.isFile &&
    right.isFile &&
    left.hash != null &&
    left.hash == right.hash;

class SeafileConflictRecord {
  const SeafileConflictRecord({required this.path, required this.detectedAt});

  final String path;
  final DateTime detectedAt;

  Map<String, dynamic> toJson() => {
        'path': path,
        'detectedAt': detectedAt.toUtc().toIso8601String(),
      };

  factory SeafileConflictRecord.fromJson(Map<String, dynamic> json) =>
      SeafileConflictRecord(
        path: '${json['path'] ?? ''}',
        detectedAt:
            DateTime.tryParse('${json['detectedAt'] ?? ''}') ?? DateTime.now(),
      );
}

class SeafileSnapshot {
  SeafileSnapshot({
    Map<String, SeafileEntry>? local,
    Map<String, SeafileEntry>? remote,
    Set<String>? blocked,
    Map<String, SeafileConflictRecord>? conflicts,
  })  : local = local ?? {},
        remote = remote ?? {},
        blocked = blocked ?? {},
        conflicts = conflicts ?? {};

  final Map<String, SeafileEntry> local;
  final Map<String, SeafileEntry> remote;
  final Set<String> blocked;
  final Map<String, SeafileConflictRecord> conflicts;

  Map<String, dynamic> toJson() => {
        'schemaVersion': 1,
        'local': local.values.map((entry) => entry.toJson()).toList(),
        'remote': remote.values.map((entry) => entry.toJson()).toList(),
        'blocked': blocked.toList(),
        'conflicts': conflicts.values.map((item) => item.toJson()).toList(),
      };

  factory SeafileSnapshot.fromJson(Map<String, dynamic> json) {
    Map<String, SeafileEntry> entries(String key) {
      final result = <String, SeafileEntry>{};
      for (final value in (json[key] as List? ?? const []).whereType<Map>()) {
        final entry = SeafileEntry.fromJson(Map<String, dynamic>.from(value));
        if (isSafeRelativeSyncPath(entry.path)) result[entry.path] = entry;
      }
      return result;
    }

    final blocked = <String>{
      for (final value in (json['blocked'] as List? ?? const []))
        if (isSafeRelativeSyncPath('$value')) '$value',
    };
    final conflicts = <String, SeafileConflictRecord>{};
    for (final value
        in (json['conflicts'] as List? ?? const []).whereType<Map>()) {
      final record =
          SeafileConflictRecord.fromJson(Map<String, dynamic>.from(value));
      if (isSafeRelativeSyncPath(record.path)) conflicts[record.path] = record;
    }
    final local = entries('local');
    final remote = entries('remote');
    local.removeWhere((key, value) => !isSafeRelativeSyncPath(key));
    remote.removeWhere((key, value) => !isSafeRelativeSyncPath(key));
    return SeafileSnapshot(
      local: local,
      remote: remote,
      blocked: blocked,
      conflicts: conflicts,
    );
  }
}

/// Contains only non-secret reconciliation state. It is deliberately excluded
/// from both manifests and never stored in application preferences.
class SeafileSnapshotStore {
  SeafileSnapshotStore({
    required this.root,
    required this.repoId,
    required this.remotePath,
  });

  final String root;
  final String repoId;
  final String remotePath;

  static const fileName = '.qzip-seafile-sync.json';

  File get file => File(_join(root, fileName));

  Future<SeafileSnapshot> read() async {
    if (!await file.exists()) return SeafileSnapshot();
    if (await Link(file.path).exists()) {
      throw const SyncException(
        SyncFailureCode.invalidPath,
        '同步快照不能是符号链接',
      );
    }
    try {
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map<String, dynamic>) return SeafileSnapshot();
      if (decoded['repoId'] != repoId || decoded['remotePath'] != remotePath) {
        return SeafileSnapshot();
      }
      return SeafileSnapshot.fromJson(decoded);
    } on FormatException {
      // A damaged reconciliation file must never turn into a mass deletion.
      return SeafileSnapshot();
    }
  }

  Future<void> write(SeafileSnapshot snapshot) async {
    final target = file;
    final temporary = File('${target.path}.part');
    try {
      if (await Link(temporary.path).exists()) {
        throw const SyncException(
          SyncFailureCode.invalidPath,
          '同步快照临时文件不能是符号链接',
        );
      }
      final payload = <String, dynamic>{
        ...snapshot.toJson(),
        'repoId': repoId,
        'remotePath': remotePath,
      };
      await temporary.writeAsString(
        const JsonEncoder.withIndent('  ').convert(payload),
        flush: true,
      );
      if (await Link(target.path).exists()) {
        throw const SyncException(
          SyncFailureCode.invalidPath,
          '同步快照不能是符号链接',
        );
      }
      await temporary.rename(target.path);
    } finally {
      if (await temporary.exists()) await temporary.delete();
    }
  }
}

String _join(String left, String right) =>
    '${left.endsWith(Platform.pathSeparator) ? left : '$left${Platform.pathSeparator}'}$right';

bool isSafeRelativeSyncPath(String path) {
  if (path.isEmpty || path.startsWith('/') || path.startsWith('\\')) {
    return false;
  }
  if (path.contains('\\') || path.contains('\u0000')) return false;
  final parts = path.split('/');
  return parts.isNotEmpty &&
      parts.every((part) => part.isNotEmpty && part != '.' && part != '..');
}

String normalizeRemotePath(String raw) {
  final value = raw.trim().replaceAll('\\', '/');
  if (value.contains('\u0000')) {
    throw const SyncException(SyncFailureCode.invalidPath, '远端路径包含空字符');
  }
  final parts = <String>[];
  for (final part in value.split('/')) {
    if (part.isEmpty || part == '.') continue;
    if (part == '..') {
      throw const SyncException(SyncFailureCode.invalidPath, '远端路径禁止目录穿越');
    }
    parts.add(part);
  }
  return parts.join('/');
}

String parentRemotePath(String path) {
  final normalized = normalizeRemotePath(path);
  final index = normalized.lastIndexOf('/');
  return index < 0 ? '' : normalized.substring(0, index);
}

String baseRemotePath(String path) {
  final normalized = normalizeRemotePath(path);
  return normalized.substring(normalized.lastIndexOf('/') + 1);
}

bool isInternalSyncName(String name) =>
    name == SeafileSnapshotStore.fileName ||
    name == '${SeafileSnapshotStore.fileName}.part' ||
    name.contains('.sync-conflict-') ||
    name.endsWith('.part');
