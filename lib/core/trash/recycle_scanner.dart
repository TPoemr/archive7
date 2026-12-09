import 'package:path/path.dart' as p;

import '../state/models.dart';
import 'scanner_io_entry.dart';

/// 真实回收建议生成器。
///
/// 扫描真实目录，按规则找出可回收项：
/// 1. **重复文件** —— 同目录内内容与大小完全相同的文件
/// 2. **陈旧文件** —— 超过 N 天未修改的大文件
/// 3. **临时文件** —— `.tmp` / `.bak` / `~$` 等中间产物
///
/// 与原型的演示建议不同，这里的每条建议都携带**真实磁盘路径**，
/// 可以真正移动到回收站。
class RecycleScanner {
  const RecycleScanner();

  /// 扫描目录生成建议。
  ///
  /// [dir] 为待扫描目录；[maxDepth] 控制递归深度；
  /// [staleDays] 判定「陈旧」的天数阈值。
  static Future<List<Suggestion>> scan(
    String dir, {
    int maxDepth = 3,
    int staleDays = 90,
    int maxResults = 20,
  }) async {
    if (!await ScannerIO.exists(dir)) return const [];

    final files = <_FileInfo>[];
    try {
      await _walk(dir, files, 0, maxDepth);
    } catch (_) {
      return const [];
    }

    // 过滤受保护路径（应用自身数据目录 / 回收站）
    final safe = files.where((f) => !_isProtected(f.path)).toList();

    if (safe.isEmpty) return const [];

    final suggestions = <Suggestion>[];

    // ── 1. 重复文件（同大小 + 同内容） ──
    final dup = await _findDuplicates(safe);
    if (dup.isNotEmpty) {
      final redundant = [
        for (final group in dup) ...group.skip(1),
      ];
      final totalBytes = redundant.fold<int>(0, (s, f) => s + f.size);
      suggestions.add(Suggestion(
        icon: 'copyall',
        tone: 'violet',
        title: '发现 ${dup.length} 组重复文件',
        desc: '大小与全量 SHA-256 一致，保留每组一份可释放 ${_fmtBytes(totalBytes)}',
        gain: _fmtBytes(totalBytes),
        gainMb: totalBytes ~/ (1024 * 1024),
        gainBytes: totalBytes,
        paths: redundant.map((f) => f.path).toList(),
        kind: 'duplicate',
      ));
    }

    // ── 2. 陈旧大文件 ──
    final stale = safe.where((f) {
      final age = DateTime.now().difference(f.modified).inDays;
      return age >= staleDays && f.size >= 10 * 1024 * 1024;
    }).toList()
      ..sort((a, b) => b.size.compareTo(a.size));

    if (stale.isNotEmpty) {
      final totalBytes =
          stale.take(maxResults).fold<int>(0, (s, f) => s + f.size);
      suggestions.add(Suggestion(
        icon: 'clock',
        tone: 'amber',
        title: '${stale.length} 个大文件超过 $staleDays 天未修改',
        desc: '合计 ${_fmtBytes(totalBytes)}，建议确认用途后再归档或清理',
        gain: _fmtBytes(totalBytes),
        gainMb: totalBytes ~/ (1024 * 1024),
        gainBytes: totalBytes,
        paths: stale.take(maxResults).map((f) => f.path).toList(),
        kind: 'stale',
      ));
    }

    // ── 3. 临时文件 ──
    final temp = safe.where((f) => _isTemp(f.name)).toList();
    if (temp.isNotEmpty) {
      final totalBytes = temp.fold<int>(0, (s, f) => s + f.size);
      suggestions.add(Suggestion(
        icon: 'zap',
        tone: 'cyan',
        title: '${temp.length} 个临时文件可清理',
        desc: '编辑器备份与中间产物，合计 ${_fmtBytes(totalBytes)}',
        gain: _fmtBytes(totalBytes),
        gainMb: totalBytes ~/ (1024 * 1024),
        gainBytes: totalBytes,
        paths: temp.map((f) => f.path).toList(),
        kind: 'temp',
      ));
    }

    return suggestions.take(maxResults).toList();
  }

  /// 递归收集文件信息（委托给 [ScannerIO]）。
  static Future<void> _walk(
    String dir,
    List<_FileInfo> out,
    int depth,
    int maxDepth,
  ) async {
    if (depth > maxDepth) return;
    final entries = await ScannerIO.listDir(dir);
    for (final e in entries) {
      if (e.isDirectory) {
        await _walk(e.path, out, depth + 1, maxDepth);
      } else {
        out.add(_FileInfo(
          path: e.path,
          name: e.name,
          size: e.size,
          modified: e.modified,
        ));
      }
    }
  }

  /// 查找重复文件组。
  ///
  /// 三级判定：大小分桶 → 前 64KB 指纹预筛 → **全量 SHA-256 确认**。
  /// 只有全量哈希一致才成组；同头部同大小的不同文件（视频/镜像/
  /// 加密容器）与 32 位指纹碰撞都不会被误判为重复。
  static Future<List<List<_FileInfo>>> _findDuplicates(
      List<_FileInfo> files) async {
    // 先按大小分桶（大小不同的不可能重复）
    final bySize = <int, List<_FileInfo>>{};
    for (final f in files) {
      if (f.size <= 0) continue;
      bySize.putIfAbsent(f.size, () => []).add(f);
    }

    final groups = <List<_FileInfo>>[];
    for (final bucket in bySize.values) {
      if (bucket.length < 2) continue;

      // 64KB 指纹预筛（便宜），再全量哈希确认（准确）
      final byPre = <String, List<_FileInfo>>{};
      for (final f in bucket) {
        final h = await ScannerIO.hashOf(f.path);
        if (h == null) continue;
        byPre.putIfAbsent(h, () => []).add(f);
      }
      for (final pre in byPre.values) {
        if (pre.length < 2) continue;
        final byFull = <String, List<_FileInfo>>{};
        for (final f in pre) {
          final h = await ScannerIO.fullHashOf(f.path);
          if (h == null) continue;
          byFull.putIfAbsent(h, () => []).add(f);
        }
        for (final g in byFull.values) {
          if (g.length < 2) continue;
          // 保留谁：缓存/临时名最优先被回收，其次 tmp/回收站路径，
          // 正常路径保留；避免"留下临时副本、回收原件"。
          g.sort((a, b) {
            final ra = _reclaimRank(a.path);
            final rb = _reclaimRank(b.path);
            if (ra != rb) return ra - rb;
            return a.path.compareTo(b.path);
          });
          groups.add(g);
        }
      }
    }
    return groups;
  }

  static int _reclaimRank(String path) {
    final parts =
        p.split(p.normalize(path)).map((part) => part.toLowerCase()).toList();
    if (_isTemp(p.basename(path)) || parts.contains('cache')) return 2;
    if (parts.contains('tmp') ||
        parts.any((part) => part.startsWith('.trash-'))) {
      return 1;
    }
    return 0;
  }

  /// 路径是否受保护（不参与回收建议）。
  ///
  /// 受保护范围：应用自身数据目录、回收站自身、系统目录与
  /// 敏感个人目录（密钥/配置/密码库）。若不排除，「一键回收全部」
  /// 可能把用户设置、密钥甚至系统文件扫进回收站。
  static bool _isProtected(String path) {
    const systemPrefixes = [
      '/usr/',
      '/etc/',
      '/bin/',
      '/sbin/',
      '/lib/',
      '/lib64/',
      '/boot/',
      '/var/',
      '/opt/',
      '/proc/',
      '/sys/',
      '/dev/',
      '/run/',
    ];
    for (final p in systemPrefixes) {
      if (path.startsWith(p)) return true;
    }
    final env = ScannerIO.environment;
    final home = env['HOME'] ?? '';
    if (home.isEmpty) return false;
    const sensitiveHomeDirs = [
      '.ssh',
      '.gnupg',
      '.config',
      '.password-store',
      '.local/share/keyrings',
      '.local/share/com.archive7.studio',
      '.local/share/Trash',
    ];
    for (final d in sensitiveHomeDirs) {
      final full = '$home/$d';
      if (path == full || path.startsWith('$full/')) return true;
    }
    final dataHome = env['XDG_DATA_HOME'] ?? '$home/.local/share';
    final protected = <String>[
      '$dataHome/com.archive7.studio',
      '$dataHome/Trash',
    ];
    for (final d in protected) {
      if (path == d || path.startsWith('$d/')) return true;
    }
    return false;
  }

  /// 是否临时文件。
  static bool _isTemp(String name) {
    final lower = name.toLowerCase();
    if (lower.endsWith('.tmp')) return true;
    if (lower.endsWith('.bak')) return true;
    if (lower.endsWith('.swp')) return true;
    if (lower.endsWith('.part')) return true;
    // Excel / Office 锁定文件前缀 "~$"
    if (lower.startsWith(r'~$')) return true;
    if (lower.endsWith('~')) return true;
    return false;
  }

  static String _fmtBytes(int bytes) {
    if (bytes <= 0) return '0 B';
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(1)} KB';
    }
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
    }
    return '${(bytes / 1024 / 1024 / 1024).toStringAsFixed(2)} GB';
  }
}

/// 文件扫描信息。
class _FileInfo {
  final String path;
  final String name;
  final int size;
  final DateTime modified;

  const _FileInfo({
    required this.path,
    required this.name,
    required this.size,
    required this.modified,
  });
}
