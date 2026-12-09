import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import '../state/app_paths.dart';

/// 可失效重建的本地全文索引。
///
/// 只缓存普通未加密归档；加密归档的内容不落盘，避免为了“记得快”
/// 而把用户以为受保护的内容以明文存到应用数据目录。
class ArchiveTextIndex {
  ArchiveTextIndex({String? root})
      : root = root ?? '${AppPaths.ensureDataDir()}/search-index';

  final String root;
  static const int schemaVersion = 1;

  String pathFor(String archivePath) {
    final key = sha256.convert(utf8.encode(archivePath)).toString();
    return '$root/$key.json';
  }

  Future<Map<String, String>?> load(
    String archivePath,
    FileStat stat,
  ) async {
    try {
      final file = File(pathFor(archivePath));
      if (!await file.exists()) return null;
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map) return null;
      if (decoded['schema'] != schemaVersion ||
          decoded['archivePath'] != archivePath ||
          decoded['size'] != stat.size ||
          decoded['modified'] != stat.modified.millisecondsSinceEpoch) {
        return null;
      }
      final entries = decoded['entries'];
      if (entries is! Map) return null;
      return entries.map(
        (key, value) => MapEntry(key.toString(), value.toString()),
      );
    } catch (_) {
      return null;
    }
  }

  Future<void> save(
    String archivePath,
    FileStat stat,
    Map<String, String> entries,
  ) async {
    try {
      await Directory(root).create(recursive: true);
      final target = File(pathFor(archivePath));
      final temp = File('${target.path}.tmp');
      await temp.writeAsString(jsonEncode({
        'schema': schemaVersion,
        'archivePath': archivePath,
        'size': stat.size,
        'modified': stat.modified.millisecondsSinceEpoch,
        'entries': entries,
      }));
      await temp.rename(target.path);
    } catch (_) {
      // 索引失败不影响本次真实搜索结果。
    }
  }

  Future<void> clear(String archivePath) async {
    try {
      final file = File(pathFor(archivePath));
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  /// 该归档是否已有与当前文件状态匹配的索引（增量判定的唯一依据）。
  ///
  /// 判定标准与 [load] 一致：体积与修改时间都未变才算“已是最新”。
  /// 文件不存在或无法 stat 时一律视为需要重建，绝不把“读不到”当成“无变化”。
  Future<bool> isFresh(String archivePath, FileStat stat) async {
    try {
      final file = File(pathFor(archivePath));
      if (!await file.exists()) return false;
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map) return false;
      return decoded['schema'] == schemaVersion &&
          decoded['archivePath'] == archivePath &&
          decoded['size'] == stat.size &&
          decoded['modified'] == stat.modified.millisecondsSinceEpoch;
    } catch (_) {
      return false;
    }
  }

  /// 只删除修改时间早于 [cutoff] 的索引，返回删除条数。
  Future<int> pruneOlderThan(DateTime cutoff) async {
    var removed = 0;
    final dir = Directory(root);
    if (!await dir.exists()) return removed;
    await for (final e in dir.list(followLinks: false)) {
      if (e is! File || !e.path.endsWith('.json')) continue;
      try {
        final st = await e.stat();
        if (st.modified.isBefore(cutoff)) {
          await e.delete();
          removed++;
        }
      } catch (_) {}
    }
    return removed;
  }

  /// 索引台账总占用字节数。
  Future<int> totalBytes() async {
    var total = 0;
    final dir = Directory(root);
    if (!await dir.exists()) return total;
    await for (final e in dir.list(followLinks: false)) {
      if (e is! File || !e.path.endsWith('.json')) continue;
      try {
        total += (await e.stat()).size;
      } catch (_) {}
    }
    return total;
  }

  /// 索引台账：每个已索引归档的路径/体积/条目数/索引年龄。
  Future<List<IndexStat>> stats() async {
    final out = <IndexStat>[];
    final dir = Directory(root);
    if (!await dir.exists()) return out;
    await for (final e in dir.list(followLinks: false)) {
      if (e is! File || !e.path.endsWith('.json')) continue;
      try {
        final j = jsonDecode(await e.readAsString());
        if (j is! Map) continue;
        final st = await e.stat();
        out.add(IndexStat(
          archivePath: '${j['archivePath']}',
          bytes: st.size,
          entryCount: (j['entries'] as Map?)?.length ?? 0,
          indexedAt: st.modified,
        ));
      } catch (_) {}
    }
    out.sort((a, b) => b.bytes.compareTo(a.bytes));
    return out;
  }

  Future<void> clearAll() async {
    try {
      final dir = Directory(root);
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (_) {}
  }

  static String entryKey(String path, int size, String? crc) =>
      '$path\u0000$size\u0000${crc ?? ''}';
}

/// 索引台账条目。
class IndexStat {
  const IndexStat({
    required this.archivePath,
    required this.bytes,
    required this.entryCount,
    required this.indexedAt,
  });

  final String archivePath;
  final int bytes;
  final int entryCount;
  final DateTime indexedAt;

  int get ageDays => DateTime.now().difference(indexedAt).inDays;
}
