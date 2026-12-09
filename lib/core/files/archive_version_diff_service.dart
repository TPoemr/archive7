import '../../engine/archive_engine.dart';
import '../../engine/archive_service.dart';

enum ArchiveEntryChangeKind { added, removed, modified, uncertain }

class ArchiveEntryChange {
  const ArchiveEntryChange({
    required this.path,
    required this.kind,
    this.before,
    this.after,
  });

  final String path;
  final ArchiveEntryChangeKind kind;
  final ArchiveEntry? before;
  final ArchiveEntry? after;
}

class ArchiveContentDiff {
  const ArchiveContentDiff({
    required this.beforeCount,
    required this.afterCount,
    required this.beforeBytes,
    required this.afterBytes,
    required this.changes,
  });

  final int beforeCount;
  final int afterCount;
  final int beforeBytes;
  final int afterBytes;
  final List<ArchiveEntryChange> changes;

  int get addedCount => changes
      .where((change) => change.kind == ArchiveEntryChangeKind.added)
      .length;
  int get removedCount => changes
      .where((change) => change.kind == ArchiveEntryChangeKind.removed)
      .length;
  int get modifiedCount => changes
      .where((change) => change.kind == ArchiveEntryChangeKind.modified)
      .length;
  int get uncertainCount => changes
      .where((change) => change.kind == ArchiveEntryChangeKind.uncertain)
      .length;
}

class ArchiveVersionDiffService {
  const ArchiveVersionDiffService._();

  static Future<ArchiveContentDiff> compare({
    required String currentPath,
    required String previousPath,
    String? password,
  }) async {
    final service = ArchiveService();
    final current = await service.listInsideChecked(
      currentPath,
      password: password,
    );
    final previous = await service.listInsideChecked(
      previousPath,
      password: password,
    );
    if (current.failed || previous.failed) {
      throw StateError(
        '无法读取版本条目：${current.error ?? previous.error ?? '未知错误'}',
      );
    }

    final before = <String, ArchiveEntry>{
      for (final entry in previous.data)
        if (!entry.isDirectory) entry.path.replaceAll('\\', '/'): entry,
    };
    final after = <String, ArchiveEntry>{
      for (final entry in current.data)
        if (!entry.isDirectory) entry.path.replaceAll('\\', '/'): entry,
    };
    final allPaths = {...before.keys, ...after.keys}.toList()..sort();
    final changes = <ArchiveEntryChange>[];
    for (final path in allPaths) {
      final a = before[path];
      final b = after[path];
      if (a == null) {
        changes.add(ArchiveEntryChange(
          path: path,
          kind: ArchiveEntryChangeKind.added,
          after: b,
        ));
        continue;
      }
      if (b == null) {
        changes.add(ArchiveEntryChange(
          path: path,
          kind: ArchiveEntryChangeKind.removed,
          before: a,
        ));
        continue;
      }
      if (a.size != b.size) {
        changes.add(ArchiveEntryChange(
          path: path,
          kind: ArchiveEntryChangeKind.modified,
          before: a,
          after: b,
        ));
        continue;
      }
      final crcA = _crc(a.crc);
      final crcB = _crc(b.crc);
      if (crcA != null && crcB != null) {
        if (crcA != crcB) {
          changes.add(ArchiveEntryChange(
            path: path,
            kind: ArchiveEntryChangeKind.modified,
            before: a,
            after: b,
          ));
        }
      } else {
        // 大小相同且至少一方没有 CRC：不能诚实地宣称内容一致或已修改。
        changes.add(ArchiveEntryChange(
          path: path,
          kind: ArchiveEntryChangeKind.uncertain,
          before: a,
          after: b,
        ));
      }
    }
    return ArchiveContentDiff(
      beforeCount: before.length,
      afterCount: after.length,
      beforeBytes: before.values.fold<int>(0, (sum, entry) => sum + entry.size),
      afterBytes: after.values.fold<int>(0, (sum, entry) => sum + entry.size),
      changes: List.unmodifiable(changes),
    );
  }

  static String? _crc(String? value) {
    final normalized = value?.trim().toUpperCase();
    if (normalized == null || normalized.isEmpty || normalized == '—') {
      return null;
    }
    return normalized.padLeft(8, '0');
  }
}
