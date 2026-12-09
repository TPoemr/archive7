import 'dart:io';

import 'package:path/path.dart' as p;

import 'trash_models.dart';
import 'trash_sidecar.dart';

/// XDG 回收站实现。
///
/// 遵循 freedesktop.org 规范：
/// - 文件移到 `$XDG_DATA_HOME/Trash/files/`
/// - 元数据写在 `$XDG_DATA_HOME/Trash/info/<name>.trashinfo`
/// - `.trashinfo` 为 key=value 格式，路径需 URL 编码
///
/// 该实现仅在具备 `dart:io` 的平台使用；Web 端由 `trash_service_stub.dart` 提供空实现。
class TrashService {
  const TrashService();

  /// 自定义根目录覆盖（测试隔离用）。
  ///
  /// 为 null 时按 XDG 规范推导。
  static String? rootOverride;

  /// 回收站根目录（`$XDG_DATA_HOME/Trash`）。
  static String trashRoot() {
    final override = rootOverride;
    if (override != null) return override;

    final xdg = Platform.environment['XDG_DATA_HOME'];
    final base = (xdg != null && xdg.isNotEmpty)
        ? xdg
        : '${Platform.environment['HOME'] ?? '/tmp'}/.local/share';
    return '$base/Trash';
  }

  /// 回收站中的文件目录。
  static String filesDir() => '${trashRoot()}/files';

  /// 回收站中的元数据目录。
  static String infoDir() => '${trashRoot()}/info';

  /// 确保回收站目录存在。
  static void ensureDirs() {
    for (final d in [filesDir(), infoDir()]) {
      try {
        final dir = Directory(d);
        if (!dir.existsSync()) dir.createSync(recursive: true);
      } catch (_) {
        // 无权限时忽略
      }
    }
  }

  /// 把文件移动到回收站。
  ///
  /// 返回回收站内的新路径；失败时返回 `null`。
  /// 同名文件会自动加序号避免覆盖。
  ///
  /// **安全护栏**：应用自身数据目录（`~/.local/share/com.archive7.studio/`）
  /// 内的文件一律拒绝回收——否则「一键回收全部」可能把用户的设置文件
  /// 扫进回收站，造成配置丢失。
  static Future<String?> moveToTrash(String sourcePath) async {
    try {
      final src = File(sourcePath);
      if (!await src.exists()) return null;
      if (_isProtected(sourcePath)) return null;

      ensureDirs();

      final name = _baseName(sourcePath);
      final target = _uniqueTarget(name);

      // 移动文件（跨设备时 rename 会失败，需回退到复制+删除）
      if (!await _moveAcross(src, target.path)) return null;

      // 写元数据
      final info = File(target.infoPath);
      final trashInfo = _trashInfo(sourcePath);
      await info.writeAsString(trashInfo);
      await _writeSidecar(
        trashPath: target.path,
        originalPath: sourcePath,
        deletedAt: _deletedAtFromInfo(trashInfo),
      );

      return target.path;
    } catch (_) {
      return null;
    }
  }

  /// 移动文件到目标路径。
  ///
  /// `File.rename()` 在跨文件系统时抛 `FileSystemException`（如 /tmp → ~），
  /// 此时回退为「复制 + 删除」，语义等价。
  static Future<bool> _moveAcross(File src, String dest) async {
    try {
      await src.rename(dest);
      return true;
    } catch (_) {
      try {
        await src.copy(dest);
        await src.delete();
        return true;
      } catch (_) {
        return false;
      }
    }
  }

  /// 把目录移动到回收站。
  static Future<String?> moveDirToTrash(String sourcePath) async {
    try {
      final src = Directory(sourcePath);
      if (!await src.exists()) return null;

      ensureDirs();

      final name = _baseName(sourcePath);
      final target = _uniqueTarget(name);

      // 目录跨设备移动：先尝试 rename，失败则递归复制
      var moved = false;
      try {
        await src.rename(target.path);
        moved = true;
      } catch (_) {
        try {
          await _copyDir(src, Directory(target.path));
          await src.delete(recursive: true);
          moved = true;
        } catch (_) {
          moved = false;
        }
      }
      if (!moved) return null;

      final info = File(target.infoPath);
      final trashInfo = _trashInfo(sourcePath);
      await info.writeAsString(trashInfo);
      await _writeSidecar(
        trashPath: target.path,
        originalPath: sourcePath,
        deletedAt: _deletedAtFromInfo(trashInfo),
      );

      return target.path;
    } catch (_) {
      return null;
    }
  }

  /// 递归复制目录。
  static Future<void> _copyDir(Directory src, Directory dest) async {
    await dest.create(recursive: true);
    await for (final e in src.list(recursive: true, followLinks: false)) {
      final rel = e.path.substring(src.path.length + 1);
      if (e is Directory) {
        await Directory('${dest.path}/$rel').create(recursive: true);
      } else if (e is File) {
        final target = File('${dest.path}/$rel');
        await target.parent.create(recursive: true);
        await e.copy(target.path);
      }
    }
  }

  /// 从回收站还原到原始路径。
  ///
  /// 安全约束：必须有应用写入的签名 sidecar，且原路径、父目录、条目名
  /// 全部匹配。无签名的旧条目/外部条目一律拒绝自动还原，需改用
  /// [restoreTo] 由用户显式指定目标目录。
  /// 原路径已存在时返回 `null`（避免覆盖）。
  static Future<String?> restore(String trashPath) async {
    try {
      final side = TrashSidecar.read(trashPath);
      if (side == null || !side.isValid) return null;
      final original = side.originalPath;
      if (!_isSafeRestoreTarget(original, side)) return null;

      return await _performRestore(trashPath, original);
    } catch (_) {
      return null;
    }
  }

  /// 手动还原到指定目录（用于无签名的旧条目）。
  ///
  /// 不做路径来源信任，但强制：[targetDir] 必须存在、是绝对/规范化路径、
  /// 不在受保护目录内，且目标文件名取回收站条目名（不接受用户输入的相对路径）。
  static Future<String?> restoreTo(String trashPath, String targetDir) async {
    try {
      final dir = Directory(targetDir);
      if (!await dir.exists()) return null;
      final normalized = p.normalize(dir.path);
      if (_isProtected(normalized)) return null;
      final name = p.basename(trashPath);
      final target = p.join(normalized, name);
      return await _performRestore(trashPath, target);
    } catch (_) {
      return null;
    }
  }

  /// 判定 sidecar 记录的原路径是否可以安全还原。
  static bool _isSafeRestoreTarget(String original, TrashSidecar side) {
    if (p.isRelative(original)) return false;
    final normalized = p.normalize(original);
    if (normalized != side.originalPath) return false;
    if (p.dirname(normalized) != side.originalParent) return false;
    if (p.basename(normalized) != side.itemName) return false;
    if (_isProtected(normalized)) return false;
    for (final sensitive in _sensitivePrefixes()) {
      if (normalized == sensitive ||
          normalized.startsWith('$sensitive/')) {
        return false;
      }
    }
    return true;
  }

  /// 系统/自启动等敏感路径，即使 sidecar 有效也拒绝还原。
  static List<String> _sensitivePrefixes() {
    final home = Platform.environment['HOME'] ?? '';
    final out = <String>['/etc', '/usr', '/bin', '/sbin', '/boot', '/proc', '/sys'];
    if (home.isNotEmpty) {
      out.addAll([
        '$home/.config/autostart',
        '$home/.bashrc',
        '$home/.zshrc',
        '$home/.profile',
      ]);
    }
    return out;
  }

  static Future<String?> _performRestore(
    String trashPath,
    String original,
  ) async {
    try {
      // 原路径已存在 → 不覆盖
      if (await File(original).exists() || await Directory(original).exists()) {
        return null;
      }

      final type = FileSystemEntity.typeSync(trashPath, followLinks: false);
      if (type == FileSystemEntityType.directory) {
        final source = Directory(trashPath);
        await Directory(original).parent.create(recursive: true);
        try {
          await source.rename(original);
        } catch (_) {
          try {
            await _copyDir(source, Directory(original));
            await source.delete(recursive: true);
          } catch (_) {
            return null;
          }
        }
      } else {
        final f = File(trashPath);
        final dest = File(original);
        await dest.parent.create(recursive: true);
        if (!await _moveAcross(f, original)) return null;
      }

      // 删元数据与签名 sidecar
      final info = File(_infoPathFor(trashPath));
      if (await info.exists()) await info.delete();
      final side = File(TrashSidecar.sidecarPathFor(trashPath));
      if (await side.exists()) await side.delete();

      return original;
    } catch (_) {
      return null;
    }
  }

  /// 彻底删除（从回收站移除）。
  static Future<bool> purge(String trashPath) async {
    try {
      final f = File(trashPath);
      if (await f.exists()) await f.delete();
      final info = File(_infoPathFor(trashPath));
      if (await info.exists()) await info.delete();
      final side = File(TrashSidecar.sidecarPathFor(trashPath));
      if (await side.exists()) await side.delete();
      return true;
    } catch (_) {
      return false;
    }
  }

  /// 列出回收站内容。
  static Future<List<TrashItem>> list() async {
    final out = <TrashItem>[];
    try {
      final dir = Directory(filesDir());
      if (!await dir.exists()) return out;

      await for (final e in dir.list(followLinks: false)) {
        if (e is! File) continue;
        final name = p.basename(e.path);
        final meta = _readTrashInfo(e.path);
        var size = 0;
        try {
          size = await e.stat().then((s) => s.size);
        } catch (_) {
          size = 0;
        }
        out.add(TrashItem(
          trashPath: e.path,
          name: name,
          originalPath: meta?['Path'] ?? '',
          deletedAt: meta?['DeletionDate'] ?? '',
          size: size,
        ));
      }

      // 最近删除在前
      out.sort((a, b) => b.deletedAt.compareTo(a.deletedAt));
    } catch (_) {
      return out;
    }
    return out;
  }

  /// 清空回收站。
  static Future<int> empty() async {
    var n = 0;
    try {
      final dir = Directory(filesDir());
      if (await dir.exists()) {
        await for (final e in dir.list(followLinks: false)) {
          if (e is File) {
            await e.delete();
            n++;
          }
        }
      }
      final info = Directory(infoDir());
      if (await info.exists()) {
        await for (final e in info.list(followLinks: false)) {
          if (e is File) await e.delete();
        }
      }
    } catch (_) {
      return n;
    }
    return n;
  }

  // ── 内部工具 ────────────────────────────────────────────────

  /// 路径是否受保护（禁止回收）。
  ///
  /// 受保护范围：
  /// - 应用自身数据目录（设置文件所在）
  /// - 回收站自身
  static bool _isProtected(String path) {
    final p = path;
    for (final protected in _protectedDirs()) {
      if (p == protected || p.startsWith('$protected/')) return true;
    }
    return false;
  }

  /// 受保护目录列表。
  static List<String> _protectedDirs() {
    final out = <String>[
      trashRoot(),
      // 应用数据目录
      '${Platform.environment['XDG_DATA_HOME'] ?? '${Platform.environment['HOME'] ?? '/tmp'}/.local/share'}/com.archive7.studio',
    ];
    return out;
  }

  /// 生成唯一目标（同名加序号）。
  static _TrashTarget _uniqueTarget(String name) {
    final dir = Directory(filesDir());
    final dot = name.lastIndexOf('.');
    final stem = dot > 0 ? name.substring(0, dot) : name;
    final ext = dot > 0 ? name.substring(dot) : '';

    var candidate = name;
    var i = 1;
    while (File('${filesDir()}/$candidate').existsSync()) {
      candidate = '$stem.$i$ext';
      i++;
    }
    return _TrashTarget(
      path: '${dir.path}/$candidate',
      infoPath: '${infoDir()}/$candidate.trashinfo',
    );
  }

  /// 构造 `.trashinfo` 内容。
  static String _trashInfo(String originalPath) {
    final now = DateTime.now().toUtc();
    final ts = '${now.year.toString().padLeft(4, '0')}-'
        '${now.month.toString().padLeft(2, '0')}-'
        '${now.day.toString().padLeft(2, '0')}T'
        '${now.hour.toString().padLeft(2, '0')}:'
        '${now.minute.toString().padLeft(2, '0')}:'
        '${now.second.toString().padLeft(2, '0')}Z';

    // 路径需 URL 编码（保留 /）
    final encoded = Uri.encodeFull(originalPath);

    return '[Trash Info]\n'
        'Path=$encoded\n'
        'DeletionDate=$ts\n';
  }

  /// 从 `.trashinfo` 文本中取 DeletionDate（sidecar 需要同一时间戳）。
  static String _deletedAtFromInfo(String trashInfo) {
    for (final line in trashInfo.split('\n')) {
      if (line.startsWith('DeletionDate=')) {
        return line.substring('DeletionDate='.length).trim();
      }
    }
    return DateTime.now().toUtc().toIso8601String();
  }

  /// 写入签名 sidecar；失败不阻断移动（最坏退化为旧条目，只能手动还原）。
  static Future<void> _writeSidecar({
    required String trashPath,
    required String originalPath,
    required String deletedAt,
  }) async {
    try {
      final normalized = p.normalize(originalPath);
      await TrashSidecar.write(
        trashPath,
        originalPath: normalized,
        originalParent: p.dirname(normalized),
        deletedAt: deletedAt,
      );
    } catch (_) {}
  }

  /// 读取 `.trashinfo`。
  static Map<String, String>? _readTrashInfo(String trashPath) {
    try {
      final f = File(_infoPathFor(trashPath));
      if (!f.existsSync()) return null;
      final raw = f.readAsStringSync();
      final out = <String, String>{};
      for (final line in raw.split('\n')) {
        final t = line.trim();
        if (t.isEmpty || t.startsWith('[')) continue;
        final i = t.indexOf('=');
        if (i <= 0) continue;
        final k = t.substring(0, i);
        var v = t.substring(i + 1);
        if (k == 'Path') {
          try {
            v = Uri.decodeFull(v);
          } catch (_) {
            // 保留原值
          }
        }
        out[k] = v;
      }
      return out;
    } catch (_) {
      return null;
    }
  }

  /// 由回收站文件路径推导元数据路径。
  static String _infoPathFor(String trashPath) {
    final name = p.basename(trashPath);
    return '${infoDir()}/$name.trashinfo';
  }

  static String _baseName(String path) => p.basename(path);
}

/// 回收站目标（文件路径 + 元数据路径）。
class _TrashTarget {
  final String path;
  final String infoPath;

  const _TrashTarget({required this.path, required this.infoPath});
}
