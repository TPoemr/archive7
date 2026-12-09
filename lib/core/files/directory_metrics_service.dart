import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../../engine/archive_format_capabilities.dart';
import '../../engine/archive_service.dart';
import '../state/app_paths.dart';
import '../state/models.dart';

bool _isArchiveEntry(ArchiveFile entry) =>
    entry.kind == 'archive' ||
    ArchiveFormatCapabilities.isArchivePath(
      entry.fullPath.isNotEmpty ? entry.fullPath : entry.fullName,
    );

/// 当前目录统计。文件夹大小和归档收益均来自真实盘面/归档内容，
/// 不可验证的压缩收益保持为 null，不用 0 冒充。
class DirectoryMetrics {
  const DirectoryMetrics({
    required this.path,
    required this.directBytes,
    required this.totalBytes,
    required this.directFileCount,
    required this.directFolderCount,
    required this.recursiveFileCount,
    required this.recursiveFolderCount,
    required this.archiveCount,
    required this.archiveBytes,
    required this.verifiedArchiveCount,
    required this.savedBytes,
    required this.archiveSavingsComplete,
    required this.folderStatsComplete,
    required this.folderSizes,
    required this.archiveSizes,
    required this.verifiedSavings,
    required this.updatedAt,
    required this.entrySignature,
  });

  factory DirectoryMetrics.initial(
    String path,
    List<ArchiveFile> entries,
  ) {
    final directBytes = entries
        .where((entry) => entry.kind != 'directory')
        .fold<int>(0, (sum, entry) => sum + entry.sizeBytes);
    final directFileCount =
        entries.where((entry) => entry.kind != 'directory').length;
    final directFolderCount =
        entries.where((entry) => entry.kind == 'directory').length;
    final archives = entries.where(_isArchiveEntry).toList();
    return DirectoryMetrics(
      path: path,
      directBytes: directBytes,
      totalBytes: directBytes,
      directFileCount: directFileCount,
      directFolderCount: directFolderCount,
      recursiveFileCount: directFileCount,
      recursiveFolderCount: directFolderCount,
      archiveCount: archives.length,
      archiveBytes:
          archives.fold<int>(0, (sum, entry) => sum + entry.sizeBytes),
      verifiedArchiveCount: 0,
      savedBytes: null,
      archiveSavingsComplete: archives.isEmpty,
      folderStatsComplete: directFolderCount == 0,
      folderSizes: const [],
      archiveSizes: archives.map((entry) => entry.sizeBytes).toList(),
      verifiedSavings: const [],
      updatedAt: DateTime.now(),
      entrySignature: DirectoryMetricsService.entrySignature(entries),
    );
  }

  final String path;
  final int directBytes;
  final int totalBytes;
  final int directFileCount;
  final int directFolderCount;
  final int recursiveFileCount;
  final int recursiveFolderCount;
  final int archiveCount;
  final int archiveBytes;
  final int verifiedArchiveCount;

  /// 正数表示节省，负数表示归档后变大；没有已验证归档时为 null。
  final int? savedBytes;
  final bool archiveSavingsComplete;
  final bool folderStatsComplete;
  final List<int> folderSizes;
  final List<int> archiveSizes;
  final List<int> verifiedSavings;
  final DateTime updatedAt;
  final String entrySignature;

  Map<String, dynamic> toJson() => {
        'path': path,
        'directBytes': directBytes,
        'totalBytes': totalBytes,
        'directFileCount': directFileCount,
        'directFolderCount': directFolderCount,
        'recursiveFileCount': recursiveFileCount,
        'recursiveFolderCount': recursiveFolderCount,
        'archiveCount': archiveCount,
        'archiveBytes': archiveBytes,
        'verifiedArchiveCount': verifiedArchiveCount,
        'savedBytes': savedBytes,
        'archiveSavingsComplete': archiveSavingsComplete,
        'folderStatsComplete': folderStatsComplete,
        'folderSizes': folderSizes,
        'archiveSizes': archiveSizes,
        'verifiedSavings': verifiedSavings,
        'updatedAt': updatedAt.millisecondsSinceEpoch,
        'entrySignature': entrySignature,
      };

  factory DirectoryMetrics.fromJson(Map<String, dynamic> json) {
    List<int> ints(String key) => (json[key] as List? ?? const [])
        .whereType<num>()
        .map((e) => e.toInt())
        .toList();
    return DirectoryMetrics(
      path: '${json['path'] ?? ''}',
      directBytes: (json['directBytes'] as num? ?? 0).toInt(),
      totalBytes: (json['totalBytes'] as num? ?? 0).toInt(),
      directFileCount: (json['directFileCount'] as num? ?? 0).toInt(),
      directFolderCount: (json['directFolderCount'] as num? ?? 0).toInt(),
      recursiveFileCount: (json['recursiveFileCount'] as num? ?? 0).toInt(),
      recursiveFolderCount: (json['recursiveFolderCount'] as num? ?? 0).toInt(),
      archiveCount: (json['archiveCount'] as num? ?? 0).toInt(),
      archiveBytes: (json['archiveBytes'] as num? ?? 0).toInt(),
      verifiedArchiveCount: (json['verifiedArchiveCount'] as num? ?? 0).toInt(),
      savedBytes: (json['savedBytes'] as num?)?.toInt(),
      archiveSavingsComplete: json['archiveSavingsComplete'] == true,
      folderStatsComplete: json['folderStatsComplete'] == true,
      folderSizes: ints('folderSizes'),
      archiveSizes: ints('archiveSizes'),
      verifiedSavings: ints('verifiedSavings'),
      updatedAt: DateTime.fromMillisecondsSinceEpoch(
        (json['updatedAt'] as num? ?? 0).toInt(),
      ),
      entrySignature: '${json['entrySignature'] ?? ''}',
    );
  }
}

class FolderChildMetric {
  const FolderChildMetric({
    required this.name,
    required this.path,
    required this.bytes,
    required this.isDirectory,
  });

  final String name;
  final String path;
  final int bytes;
  final bool isDirectory;

  Map<String, dynamic> toJson() => {
        'name': name,
        'path': path,
        'bytes': bytes,
        'isDirectory': isDirectory,
      };

  factory FolderChildMetric.fromJson(Map<String, dynamic> json) =>
      FolderChildMetric(
        name: '${json['name'] ?? ''}',
        path: '${json['path'] ?? ''}',
        bytes: (json['bytes'] as num? ?? 0).toInt(),
        isDirectory: json['isDirectory'] == true,
      );
}

class FolderPreviewMetrics {
  const FolderPreviewMetrics({
    required this.path,
    required this.name,
    required this.bytes,
    required this.fileCount,
    required this.folderCount,
    required this.modified,
    required this.children,
    required this.inaccessibleCount,
    required this.updatedAt,
  });

  final String path;
  final String name;
  final int bytes;
  final int fileCount;
  final int folderCount;
  final DateTime? modified;
  final List<FolderChildMetric> children;
  final int inaccessibleCount;
  final DateTime updatedAt;

  Map<String, dynamic> toJson() => {
        'path': path,
        'name': name,
        'bytes': bytes,
        'fileCount': fileCount,
        'folderCount': folderCount,
        'modified': modified?.millisecondsSinceEpoch,
        'children': children.map((child) => child.toJson()).toList(),
        'inaccessibleCount': inaccessibleCount,
        'updatedAt': updatedAt.millisecondsSinceEpoch,
      };

  factory FolderPreviewMetrics.fromJson(Map<String, dynamic> json) {
    final modified = (json['modified'] as num?)?.toInt();
    return FolderPreviewMetrics(
      path: '${json['path'] ?? ''}',
      name: '${json['name'] ?? ''}',
      bytes: (json['bytes'] as num? ?? 0).toInt(),
      fileCount: (json['fileCount'] as num? ?? 0).toInt(),
      folderCount: (json['folderCount'] as num? ?? 0).toInt(),
      modified: modified == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(modified),
      children: (json['children'] as List? ?? const [])
          .whereType<Map>()
          .map((raw) => FolderChildMetric.fromJson(
                Map<String, dynamic>.from(raw),
              ))
          .toList(),
      inaccessibleCount: (json['inaccessibleCount'] as num? ?? 0).toInt(),
      updatedAt: DateTime.fromMillisecondsSinceEpoch(
        (json['updatedAt'] as num? ?? 0).toInt(),
      ),
    );
  }
}

class DirectoryScanProgress {
  const DirectoryScanProgress({
    required this.phase,
    required this.files,
    required this.folders,
    required this.bytes,
    this.currentPath = '',
  });

  final String phase;
  final int files;
  final int folders;
  final int bytes;
  final String currentPath;
}

class DirectoryMetricsService {
  const DirectoryMetricsService._();

  static final Map<String, DirectoryMetrics> _directoryCache = {};
  static final Map<String, FolderPreviewMetrics> _folderCache = {};
  static final Map<String, Future<FolderPreviewMetrics>> _folderInflight = {};
  static final Map<String, _ArchiveSavings?> _archiveCache = {};
  static Future<void>? _directoryCacheLoad;
  static Future<void>? _folderCacheLoad;
  static Future<void> _directoryWriteQueue = Future.value();
  static Future<void> _folderWriteQueue = Future.value();

  static String get _directoryCachePath =>
      '${AppPaths.ensureDataDir()}/metrics/directory-cache.json';
  static String get _folderCachePath =>
      '${AppPaths.ensureDataDir()}/metrics/folder-cache.json';
  static bool get _diskCacheEnabled =>
      Platform.environment['FLUTTER_TEST'] != 'true' ||
      AppPaths.overrideDataDir != null;

  static String entrySignature(List<ArchiveFile> entries) {
    final rows = entries
        .map((entry) => [
              entry.fullPath.isNotEmpty ? entry.fullPath : entry.fullName,
              entry.sizeBytes,
              entry.kind,
              // 子目录内部或 .local 缓存写盘会改变目录 mtime，但不应让父目录
              // 快照失效；目录增删由路径集合检测，文件变化由大小+时间检测。
              if (entry.kind != 'directory') entry.date,
            ].join('\u0001'))
        .toList()
      ..sort();
    var hash = 0x811C9DC5;
    for (final code in utf8.encode(rows.join('\u0002'))) {
      hash ^= code;
      hash = (hash * 0x01000193) & 0xFFFFFFFF;
    }
    return hash.toRadixString(16).padLeft(8, '0');
  }

  static Future<DirectoryMetrics?> cached(
    String directoryPath,
    List<ArchiveFile> entries,
  ) async {
    await (_directoryCacheLoad ??= _loadDirectoryCache());
    final cached = _directoryCache[p.normalize(directoryPath)];
    if (cached == null) return null;
    return cached.entrySignature == entrySignature(entries) ? cached : null;
  }

  static Future<void> _loadDirectoryCache() async {
    if (!_diskCacheEnabled) return;
    try {
      final file = File(_directoryCachePath);
      if (!await file.exists()) return;
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map) return;
      for (final entry in decoded.entries) {
        if (entry.key is! String || entry.value is! Map) continue;
        final metrics = DirectoryMetrics.fromJson(
          Map<String, dynamic>.from(entry.value as Map),
        );
        _directoryCache[entry.key as String] = metrics;
      }
    } catch (_) {}
  }

  static Future<void> _saveDirectoryCache() {
    if (!_diskCacheEnabled) return Future.value();
    _directoryWriteQueue = _directoryWriteQueue.then((_) async {
      final rows = _directoryCache.entries.toList()
        ..sort((a, b) => b.value.updatedAt.compareTo(a.value.updatedAt));
      final kept = rows.take(200);
      _directoryCache
        ..clear()
        ..addEntries(kept);
      final file = File(_directoryCachePath);
      await file.parent.create(recursive: true);
      final tmp = '${file.path}.tmp';
      await File(tmp).writeAsString(
        jsonEncode({
          for (final entry in _directoryCache.entries)
            entry.key: entry.value.toJson(),
        }),
        flush: true,
      );
      await File(tmp).rename(file.path);
    });
    return _directoryWriteQueue;
  }

  static Future<void> _ensureFolderCacheLoaded() async {
    if (!_diskCacheEnabled) return;
    await (_folderCacheLoad ??= () async {
      try {
        final file = File(_folderCachePath);
        if (!await file.exists()) return;
        final decoded = jsonDecode(await file.readAsString());
        if (decoded is! Map) return;
        for (final entry in decoded.entries) {
          if (entry.key is! String || entry.value is! Map) continue;
          _folderCache[entry.key as String] = FolderPreviewMetrics.fromJson(
            Map<String, dynamic>.from(entry.value as Map),
          );
        }
      } catch (_) {}
    }());
  }

  static Future<void> _saveFolderCache() {
    if (!_diskCacheEnabled) return Future.value();
    _folderWriteQueue = _folderWriteQueue.then((_) async {
      final rows = _folderCache.entries.toList()
        ..sort((a, b) => b.value.updatedAt.compareTo(a.value.updatedAt));
      final kept = rows.take(200);
      _folderCache
        ..clear()
        ..addEntries(kept);
      final file = File(_folderCachePath);
      await file.parent.create(recursive: true);
      final tmp = '${file.path}.tmp';
      await File(tmp).writeAsString(
        jsonEncode({
          for (final entry in _folderCache.entries)
            entry.key: entry.value.toJson(),
        }),
        flush: true,
      );
      await File(tmp).rename(file.path);
    });
    return _folderWriteQueue;
  }

  /// 测试或数据目录切换时清除内存镜像；磁盘快照保留。
  static void resetMemoryCache() {
    _directoryCache.clear();
    _folderCache.clear();
    _folderInflight.clear();
    _archiveCache.clear();
    _directoryCacheLoad = null;
    _folderCacheLoad = null;
  }

  static Future<DirectoryMetrics> scan(
    String directoryPath,
    List<ArchiveFile> entries, {
    void Function(DirectoryScanProgress progress)? onProgress,
  }) async {
    var totalBytes = 0;
    var recursiveFiles = 0;
    var recursiveFolders = 0;
    final folderSizes = <int>[];
    var folderStatsComplete = true;

    for (final entry in entries) {
      if (entry.kind != 'directory') {
        totalBytes += entry.sizeBytes;
        recursiveFiles++;
        continue;
      }
      if (entry.fullPath.isEmpty) {
        folderStatsComplete = false;
        continue;
      }
      final summary = await inspectFolder(
        entry.fullPath,
        force: true,
        onProgress: (progress) {
          onProgress?.call(DirectoryScanProgress(
            phase: '正在统计文件夹',
            files: recursiveFiles + progress.files,
            folders: recursiveFolders + progress.folders,
            bytes: totalBytes + progress.bytes,
            currentPath: progress.currentPath,
          ));
        },
      );
      totalBytes += summary.bytes;
      recursiveFiles += summary.fileCount;
      recursiveFolders += summary.folderCount + 1;
      folderSizes.add(summary.bytes);
      if (summary.inaccessibleCount > 0) folderStatsComplete = false;
    }
    folderSizes.sort((a, b) => b.compareTo(a));

    final archives = entries.where(_isArchiveEntry).toList();
    final archiveSizes = <int>[];
    final verifiedSavings = <int>[];
    var archiveBytes = 0;
    var verifiedArchiveCount = 0;
    var archiveSavingsComplete = true;
    final archiveService = ArchiveService();
    for (final archive in archives) {
      onProgress?.call(DirectoryScanProgress(
        phase: '正在验证归档收益',
        files: recursiveFiles,
        folders: recursiveFolders,
        bytes: totalBytes,
        currentPath: archive.fullPath,
      ));
      archiveBytes += archive.sizeBytes;
      archiveSizes.add(archive.sizeBytes);
      final saving = await _verifiedSavings(archiveService, archive);
      if (saving == null) {
        archiveSavingsComplete = false;
        continue;
      }
      verifiedArchiveCount++;
      verifiedSavings.add(saving);
    }
    verifiedSavings.sort((a, b) => b.compareTo(a));
    archiveSizes.sort((a, b) => b.compareTo(a));

    final directBytes = entries
        .where((entry) => entry.kind != 'directory')
        .fold<int>(0, (sum, entry) => sum + entry.sizeBytes);
    final metrics = DirectoryMetrics(
      path: directoryPath,
      directBytes: directBytes,
      totalBytes: totalBytes,
      directFileCount:
          entries.where((entry) => entry.kind != 'directory').length,
      directFolderCount:
          entries.where((entry) => entry.kind == 'directory').length,
      recursiveFileCount: recursiveFiles,
      recursiveFolderCount: recursiveFolders,
      archiveCount: archives.length,
      archiveBytes: archiveBytes,
      verifiedArchiveCount: verifiedArchiveCount,
      savedBytes: verifiedArchiveCount == 0
          ? null
          : verifiedSavings.fold<int>(0, (a, b) => a + b),
      archiveSavingsComplete: archiveSavingsComplete,
      folderStatsComplete: folderStatsComplete,
      folderSizes: folderSizes,
      archiveSizes: archiveSizes,
      verifiedSavings: verifiedSavings,
      updatedAt: DateTime.now(),
      entrySignature: entrySignature(entries),
    );
    _directoryCache[p.normalize(directoryPath)] = metrics;
    await _saveDirectoryCache();
    return metrics;
  }

  static Future<FolderPreviewMetrics> inspectFolder(
    String folderPath, {
    bool force = false,
    void Function(DirectoryScanProgress progress)? onProgress,
  }) async {
    await _ensureFolderCacheLoaded();
    final normalized = p.normalize(File(folderPath).absolute.path);
    if (!force) {
      final cached = _folderCache[normalized];
      if (cached != null) return cached;
    }
    final running = _folderInflight[normalized];
    if (running != null) return running;
    final future = _buildFolderPreview(
      normalized,
      onProgress: onProgress,
    );
    _folderInflight[normalized] = future;
    try {
      final result = await future;
      await _saveFolderCache();
      return result;
    } finally {
      // 仅从追踪表中清理，不需要等待该 Future 的结果。
      _folderInflight.remove(normalized)?.ignore();
    }
  }

  static void invalidate(String path) {
    final normalized = p.normalize(File(path).absolute.path);
    _folderCache.remove(normalized);
  }

  static Future<FolderPreviewMetrics> _buildFolderPreview(
    String folderPath, {
    void Function(DirectoryScanProgress progress)? onProgress,
  }) async {
    final root = Directory(folderPath);
    var bytes = 0;
    var files = 0;
    var folders = 0;
    var inaccessible = 0;
    final children = <FolderChildMetric>[];
    DateTime? modified;
    var processedSinceReport = 0;
    void report() {
      onProgress?.call(DirectoryScanProgress(
        phase: '正在统计文件夹',
        files: files,
        folders: folders,
        bytes: bytes,
        currentPath: folderPath,
      ));
      processedSinceReport = 0;
    }

    try {
      modified = (await root.stat()).modified;
      await for (final entity in root.list(followLinks: false)) {
        final name = p.basename(entity.path);
        if (entity is Directory) {
          final child = await _scanTree(
            entity.path,
            onChunk: (chunk) {
              onProgress?.call(DirectoryScanProgress(
                phase: '正在统计文件夹',
                files: files + chunk.files,
                folders: folders + chunk.folders,
                bytes: bytes + chunk.bytes,
                currentPath: entity.path,
              ));
            },
          );
          bytes += child.bytes;
          files += child.files;
          folders += child.folders + 1;
          inaccessible += child.inaccessible;
          report();
          children.add(FolderChildMetric(
            name: name,
            path: entity.path,
            bytes: child.bytes,
            isDirectory: true,
          ));
        } else {
          files++;
          var childBytes = 0;
          try {
            childBytes = (await entity.stat()).size;
          } catch (_) {
            inaccessible++;
          }
          bytes += childBytes;
          children.add(FolderChildMetric(
            name: name,
            path: entity.path,
            bytes: childBytes,
            isDirectory: false,
          ));
          processedSinceReport++;
          if (processedSinceReport >= 128) report();
        }
      }
      report();
    } catch (_) {
      inaccessible++;
    }
    children.sort((a, b) => b.bytes.compareTo(a.bytes));
    final result = FolderPreviewMetrics(
      path: folderPath,
      name: p.basename(folderPath),
      bytes: bytes,
      fileCount: files,
      folderCount: folders,
      modified: modified,
      children: List.unmodifiable(children.take(8)),
      inaccessibleCount: inaccessible,
      updatedAt: DateTime.now(),
    );
    _folderCache[folderPath] = result;
    return result;
  }

  static Future<_TreeScan> _scanTree(
    String folderPath, {
    void Function(_TreeScan progress)? onChunk,
  }) async {
    var bytes = 0;
    var files = 0;
    var folders = 0;
    var inaccessible = 0;
    final pending = <Directory>[Directory(folderPath)];
    var processedSinceReport = 0;
    while (pending.isNotEmpty) {
      final current = pending.removeLast();
      try {
        await for (final entity in current.list(followLinks: false)) {
          if (entity is Directory) {
            folders++;
            pending.add(entity);
            continue;
          }
          files++;
          try {
            bytes += (await entity.stat()).size;
          } catch (_) {
            inaccessible++;
          }
          processedSinceReport++;
          if (processedSinceReport >= 128) {
            onChunk?.call(_TreeScan(
              bytes: bytes,
              files: files,
              folders: folders,
              inaccessible: inaccessible,
            ));
            processedSinceReport = 0;
          }
        }
      } catch (_) {
        inaccessible++;
      }
    }
    onChunk?.call(_TreeScan(
      bytes: bytes,
      files: files,
      folders: folders,
      inaccessible: inaccessible,
    ));
    return _TreeScan(
      bytes: bytes,
      files: files,
      folders: folders,
      inaccessible: inaccessible,
    );
  }

  static Future<int?> _verifiedSavings(
    ArchiveService service,
    ArchiveFile archive,
  ) async {
    if (archive.fullPath.isEmpty) return null;
    FileStat stat;
    try {
      stat = await File(archive.fullPath).stat();
    } catch (_) {
      return null;
    }
    final key =
        '${archive.fullPath}|${stat.size}|${stat.modified.millisecondsSinceEpoch}';
    if (_archiveCache.containsKey(key)) return _archiveCache[key]?.saved;
    try {
      final entries = await service.listInside(archive.fullPath);
      final originalBytes = entries
          .where((entry) => !entry.isDirectory)
          .fold<int>(0, (sum, entry) => sum + entry.size);
      if (originalBytes <= 0 || stat.size <= 0) {
        _archiveCache[key] = null;
        return null;
      }
      final saving = _ArchiveSavings(saved: originalBytes - stat.size);
      _archiveCache[key] = saving;
      return saving.saved;
    } catch (_) {
      _archiveCache[key] = null;
      return null;
    }
  }
}

class _TreeScan {
  const _TreeScan({
    required this.bytes,
    required this.files,
    required this.folders,
    required this.inaccessible,
  });

  final int bytes;
  final int files;
  final int folders;
  final int inaccessible;
}

class _ArchiveSavings {
  const _ArchiveSavings({required this.saved});

  final int saved;
}
