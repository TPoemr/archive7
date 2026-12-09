import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../state/app_paths.dart';

class ArchiveVersion {
  final String path;
  final DateTime modified;
  final int bytes;
  final String note;

  /// 是否集中仓库存储（false 为旧版散落备份）。
  final bool central;
  final String operation;
  final String groupId;
  final String parentPath;

  const ArchiveVersion({
    required this.path,
    required this.modified,
    required this.bytes,
    this.note = '',
    this.central = false,
    this.operation = '',
    this.groupId = '',
    this.parentPath = '',
  });
}

/// 归档版本集中仓库 + 保留策略。
///
/// 新备份统一存入数据目录 `version-repo/`（索引 index.json），
/// 旧版散落在归档旁的 `.a7backup-*` 仍可读、可恢复、可手动删除，
/// 但自动 prune 只作用于集中仓库（不碰用户目录里的旧文件）。
class ArchiveVersionService {
  const ArchiveVersionService._();

  static String get _repoDir => '${AppPaths.ensureDataDir()}/version-repo';
  static String get _indexPath => '$_repoDir/index.json';

  static String _keyOf(String archivePath) => sha256
      .convert(utf8.encode(p.normalize(archivePath)))
      .toString()
      .substring(0, 16);

  static Future<List<Map<String, dynamic>>> _index() async {
    try {
      final f = File(_indexPath);
      if (!await f.exists()) return [];
      final j = jsonDecode(await f.readAsString());
      if (j is! List) return [];
      return j.whereType<Map<String, dynamic>>().toList();
    } catch (_) {
      return [];
    }
  }

  static Future<void> _saveIndex(List<Map<String, dynamic>> idx) async {
    await Directory(_repoDir).create(recursive: true);
    await File(_indexPath).writeAsString(jsonEncode(idx));
  }

  /// 创建集中备份，返回存储路径。
  static Future<String> backup(
    String archivePath, {
    String note = '',
    String operation = 'edit',
    String? groupId,
    String? parentPath,
  }) async {
    await Directory(_repoDir).create(recursive: true);
    final normalizedArchivePath = p.normalize(archivePath);
    final idx = await _index();
    final archiveEntries = idx
        .where((entry) =>
            p.normalize('${entry['archivePath']}') == normalizedArchivePath)
        .toList()
      ..sort((a, b) =>
          (b['createdAt'] as num? ?? 0).compareTo(a['createdAt'] as num? ?? 0));
    final resolvedGroup =
        groupId ?? DateTime.now().microsecondsSinceEpoch.toString();
    final resolvedParent = parentPath ??
        (archiveEntries.isEmpty ? '' : '${archiveEntries.first['path'] ?? ''}');
    final stored =
        '$_repoDir/${_keyOf(normalizedArchivePath)}-${DateTime.now().microsecondsSinceEpoch}.bak';
    await File(normalizedArchivePath).copy(stored);
    final st = await File(stored).stat();
    idx.add({
      'archivePath': normalizedArchivePath,
      'path': stored,
      'createdAt': st.modified.millisecondsSinceEpoch,
      'bytes': st.size,
      'note': note,
      'operation': operation,
      'groupId': resolvedGroup,
      'parentPath': resolvedParent,
    });
    await _saveIndex(idx);
    return stored;
  }

  /// 集中仓库 + 旧散落备份合并列表（新→旧）。
  static Future<List<ArchiveVersion>> list(String archivePath) async {
    final normalizedArchivePath = p.normalize(archivePath);
    final out = <ArchiveVersion>[];
    for (final e in await _index()) {
      if (p.normalize('${e['archivePath']}') != normalizedArchivePath) continue;
      final path = '${e['path']}';
      final f = File(path);
      if (!await f.exists()) continue;
      final st = await f.stat();
      out.add(ArchiveVersion(
        path: path,
        modified: st.modified,
        bytes: st.size,
        note: '${e['note'] ?? ''}',
        central: true,
        operation: '${e['operation'] ?? ''}',
        groupId: '${e['groupId'] ?? ''}',
        parentPath: '${e['parentPath'] ?? ''}',
      ));
    }
    final directory = File(normalizedArchivePath).parent;
    final prefix = '${p.basename(normalizedArchivePath)}.a7backup-';
    try {
      await for (final entity in directory.list(followLinks: false)) {
        if (entity is! File) continue;
        final name = p.basename(entity.path);
        if (!name.startsWith(prefix)) continue;
        final st = await entity.stat();
        out.add(ArchiveVersion(
          path: entity.path,
          modified: st.modified,
          bytes: st.size,
          note: await noteFor(entity.path),
        ));
      }
    } catch (_) {}
    out.sort((a, b) => b.modified.compareTo(a.modified));
    return out;
  }

  /// 仓库台账：按归档聚合的条数与体积（清理 UI 用）。
  static Future<Map<String, ({int count, int bytes})>> stats() async {
    final out = <String, ({int count, int bytes})>{};
    for (final e in await _index()) {
      final f = File('${e['path']}');
      if (!await f.exists()) continue;
      final key = '${e['archivePath']}';
      final cur = out[key] ?? (count: 0, bytes: 0);
      out[key] = (
        count: cur.count + 1,
        bytes: cur.bytes + (e['bytes'] as num? ?? 0).toInt()
      );
    }
    return out;
  }

  static Future<int> totalBytes() async {
    var total = 0;
    for (final e in await _index()) {
      if (await File('${e['path']}').exists()) {
        total += (e['bytes'] as num? ?? 0).toInt();
      }
    }
    return total;
  }

  /// 删除单个版本（集中或散落均可，UI 须二次确认）。
  static Future<void> deleteVersion(String versionPath) async {
    try {
      final f = File(versionPath);
      if (await f.exists()) await f.delete();
    } catch (_) {}
    final idx = await _index();
    idx.removeWhere((e) => e['path'] == versionPath);
    await _saveIndex(idx);
    // 散落备份的备注文件一并清理。
    try {
      final note = File('$versionPath.note');
      if (await note.exists()) await note.delete();
    } catch (_) {}
  }

  /// 按保留策略清理集中仓库：每归档 keepLastN + 全局 maxAgeDays +
  /// 全局 maxTotalMb（超限时从最旧开始删）。返回删除条数。
  static Future<int> prune({
    required int keepLastN,
    required int maxAgeDays,
    required int maxTotalMb,
  }) async {
    final idx = await _index();
    final now = DateTime.now();
    final keep = <Map<String, dynamic>>[];
    final byArchive = <String, List<Map<String, dynamic>>>{};
    for (final e in idx) {
      byArchive.putIfAbsent('${e['archivePath']}', () => []).add(e);
    }
    final dropped = <Map<String, dynamic>>[];
    for (final entry in byArchive.entries) {
      final list = entry.value
        ..sort((a, b) => (b['createdAt'] as num? ?? 0)
            .compareTo(a['createdAt'] as num? ?? 0));
      for (var i = 0; i < list.length; i++) {
        final e = list[i];
        final age = now
            .difference(DateTime.fromMillisecondsSinceEpoch(
                (e['createdAt'] as num? ?? 0).toInt()))
            .inDays;
        if (i >= keepLastN || age > maxAgeDays) {
          dropped.add(e);
        } else {
          keep.add(e);
        }
      }
    }
    // 全局体积上限：保留集中最旧的先删。
    keep.sort((a, b) =>
        (a['createdAt'] as num? ?? 0).compareTo(b['createdAt'] as num? ?? 0));
    var total =
        keep.fold<int>(0, (s, e) => s + (e['bytes'] as num? ?? 0).toInt());
    final limit = maxTotalMb * 1024 * 1024;
    while (total > limit && keep.isNotEmpty) {
      final oldest = keep.removeAt(0);
      total -= (oldest['bytes'] as num? ?? 0).toInt();
      dropped.add(oldest);
    }
    for (final e in dropped) {
      try {
        final f = File('${e['path']}');
        if (await f.exists()) await f.delete();
      } catch (_) {}
    }
    if (dropped.isNotEmpty) await _saveIndex(keep);
    return dropped.length;
  }

  static Future<String> noteFor(String versionPath) async {
    try {
      final f = File('$versionPath.note');
      if (await f.exists()) return (await f.readAsString()).trim();
    } catch (_) {}
    return '';
  }

  static Future<void> annotate(String versionPath, String note) async {
    await File('$versionPath.note').writeAsString(note);
    final idx = await _index();
    for (final e in idx) {
      if (e['path'] == versionPath) e['note'] = note;
    }
    await _saveIndex(idx);
  }

  /// 恢复指定版本：先把当前归档备份进仓库，再覆盖。
  static Future<String> restore(String archivePath, String versionPath) async {
    final backupPath = await backup(
      archivePath,
      note: '恢复前自动备份',
      operation: 'restore',
    );
    await File(versionPath).copy(archivePath);
    return backupPath;
  }

  static Future<String?> rollbackLatest(String archivePath) async {
    final versions = await list(archivePath);
    if (versions.isEmpty) return null;
    await restore(archivePath, versions.first.path);
    return versions.first.path;
  }
}
