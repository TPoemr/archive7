import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import '../../engine/archive_engine.dart';
import '../../engine/archive_service.dart';
import '../search/bundled_tool_resolver.dart';
import '../state/app_paths.dart';
import '../watch/directory_watcher.dart';
import '../watch/watcher_factory_entry.dart';
import 'archive_version_service.dart';

class ArchiveMount {
  final String archivePath;
  final String mountPath;

  /// fuse = 内核级实时（ZIP/fuse-zip）；workspace = 工作区防抖写回。
  final String mode;
  final bool encryptNames;

  const ArchiveMount({
    required this.archivePath,
    required this.mountPath,
    this.mode = 'fuse',
    this.encryptNames = false,
  });
}

/// Linux 归档实时挂载。
///
/// - ZIP：fuse-zip 内核级可读写文件系统（修改即时写回）。
/// - 7z/TAR 系/WIM：**工作区模式**——解压到数据目录工作区，inotify
///   监听变更，防抖 2.5s 后整包重建写回（写回前自动进版本仓库备份）。
///   非内核级 FUSE：写回有防抖延迟，UI 如实标注。
class ArchiveMountService {
  const ArchiveMountService._();

  static final Map<String, ArchiveMount> _mounted = {};
  static final Map<String, DirectoryWatcher> _watchers = {};
  static final Map<String, String?> _passwords = {};
  static final Map<String, String?> _errors = {};
  static final Set<String> _writing = {};
  static final Set<String> _dirty = {};
  static final Map<String, Timer> _debounce = {};
  static final Map<String, Completer<bool>> _writeCompleters = {};

  /// 状态回调（错误/写回完成），UI 可订阅刷新。
  static void Function(String archivePath, String? error)? onStatus;

  static String get _manifestPath =>
      '${AppPaths.ensureDataDir()}/mounts/mounted.json';

  /// 实时挂载是否可用。
  ///
  /// 三个条件缺一不可，任一不满足就如实返回 false（UI 据此禁用入口）：
  /// 1. Linux；
  /// 2. 有 `fuse-zip` 可执行文件；
  /// 3. `/dev/fuse` 真实可打开——只有可执行文件是不够的：
  ///    内核未加载 fuse 模块、或缺少对应的设备节点时，挂载必然失败，
  ///    不能让用户点了才发现不可用。
  static bool get supported =>
      Platform.isLinux &&
      BundledToolResolver.execute('fuse-zip') != null &&
      fuseDeviceAvailable;

  static bool? _fuseDeviceCache;

  /// `/dev/fuse` 是否可用（存在且当前用户可读写）。
  ///
  /// 用缓存是因为它会在 UI 构建路径上被查询；用户刚装好 fuse 时可调用
  /// [resetCapabilityCache] 或直接用 [unavailableReason]（走实时探测）。
  static bool get fuseDeviceAvailable =>
      _fuseDeviceCache ??= _probeFuseDevice();

  /// 实时探测 `/dev/fuse`，不读缓存。
  ///
  /// 不能靠「试开文件」判断：`/dev/fuse` 要求以 `O_RDWR` 打开，
  /// 而 Dart 的 [FileMode] 只有 O_RDONLY / O_WRONLY 系列（没有 RDWR），
  /// 用 `FileMode.append`（O_WRONLY）试开会一律失败——即使设备完全可用。
  ///
  /// 因此改用两个不依赖打开模式的内核事实：
  /// 1. 设备节点存在（`devtmpfs` 中的字符设备）；
  /// 2. fuse 文件系统已注册——`fuse` 模块加载时会建 `/sys/fs/fuse`，
  ///    并在 `/proc/filesystems` 中登记 `fuse`。二者任一成立即可，
  ///    因为不同内核配置暴露的路径略有差异。
  static bool _probeFuseDevice() {
    try {
      if (!File('/dev/fuse').existsSync()) return false;
      if (Directory('/sys/fs/fuse').existsSync()) return true;
      final fs = File('/proc/filesystems');
      if (!fs.existsSync()) return false;
      return fs.readAsStringSync().contains('fuse');
    } catch (_) {
      return false;
    }
  }

  /// 测试缝：重置能力缓存。
  static void resetCapabilityCache() => _fuseDeviceCache = null;

  /// 不可用时的具体原因（可直接展示给用户，含修复建议）。
  ///
  /// 空字符串表示可用。UI 在入口处调用，把「点了才报错」变成「点了就知道怎么修」。
  /// 这里对 `/dev/fuse` 走**实时探测**：用户可能刚 `modprobe fuse`，
  /// 不应被上一次的缓存判为不可用。
  static String get unavailableReason {
    if (!Platform.isLinux) return '实时挂载仅在 Linux 上提供';
    if (BundledToolResolver.execute('fuse-zip') == null) {
      return '实时挂载需要 fuse-zip 工具，可在「设置 → 外部工具」中安装';
    }
    // fuse-zip 本体随应用分发，但卸载动作依赖系统的 fusermount。
    if (BundledToolResolver.execute('fusermount3') == null &&
        BundledToolResolver.execute('fusermount') == null) {
      return '实时挂载需要 fusermount：请执行 sudo pacman -S fuse3 fuse2';
    }
    if (!_probeFuseDevice()) {
      return '实时挂载需要 /dev/fuse 设备：请安装 fuse3 后执行 '
          'sudo modprobe fuse，再重新尝试（无需重启应用）';
    }
    return '';
  }

  static const workspaceFormats = {
    '7z',
    'tar',
    'tgz',
    'tar.gz',
    'tbz2',
    'tar.bz2',
    'txz',
    'tar.xz',
    'tar.zst',
    'wim',
  };

  static bool workspaceSupported(String archivePath) =>
      Platform.isLinux &&
      workspaceFormats.contains(_extOf(archivePath)) &&
      BundledToolResolver.executeAny(
              BundledToolResolver.archiveBackendCandidates) !=
          null;

  static String _extOf(String path) {
    final lower = path.toLowerCase();
    for (final e in ['tar.gz', 'tar.bz2', 'tar.xz', 'tar.zst']) {
      if (lower.endsWith('.$e')) return e;
    }
    final dot = lower.lastIndexOf('.');
    return dot < 0 ? '' : lower.substring(dot + 1);
  }

  static String _formatOf(String ext) => switch (ext) {
        'tgz' => 'tar.gz',
        'tbz2' => 'tar.bz2',
        'txz' => 'tar.xz',
        _ => ext,
      };

  static List<ArchiveMount> get mounted => List.unmodifiable(_mounted.values);

  static String? errorOf(String archivePath) => _errors[archivePath];

  static ArchiveMount? mountOf(String archivePath) => _mounted[archivePath];

  static Future<ArchiveMount> mount(
    String archivePath, {
    String? password,
    bool encryptNames = false,
  }) async {
    final existing = _mounted[archivePath];
    if (existing != null) return existing;
    final ext = _extOf(archivePath);
    final key =
        sha256.convert(utf8.encode(archivePath)).toString().substring(0, 16);
    if (ext == 'zip' && supported) {
      final mountPath = '${AppPaths.ensureDataDir()}/mounts/$key';
      await Directory(mountPath).create(recursive: true);
      final result = await Process.run(
        BundledToolResolver.execute('fuse-zip')!,
        [archivePath, mountPath],
        environment: BundledToolResolver.processEnvironment(),
      );
      if (result.exitCode != 0) {
        throw ProcessException(
          'fuse-zip',
          [archivePath, mountPath],
          '${result.stderr}',
          result.exitCode,
        );
      }
      final mount = ArchiveMount(
        archivePath: archivePath,
        mountPath: mountPath,
        mode: 'fuse',
      );
      _mounted[archivePath] = mount;
      await _persist();
      return mount;
    }
    if (!workspaceSupported(archivePath)) {
      throw UnsupportedError(
        '该格式不支持实时挂载（ZIP 需 fuse-zip；7z/TAR/WIM 需 7zz）',
      );
    }
    final ws = '${AppPaths.ensureDataDir()}/mounts/ws-$key';
    await Directory(ws).create(recursive: true);
    final engine = ArchiveService();
    final extracted = await engine.extract(
      archivePath: archivePath,
      outputDir: ws,
      createSubFolder: false,
      overwrite: OverwritePolicy.overwriteAll,
      password: password,
    );
    if (!extracted.success) {
      throw StateError('工作区解压失败：${extracted.message}');
    }
    final mount = ArchiveMount(
      archivePath: archivePath,
      mountPath: ws,
      mode: 'workspace',
      encryptNames: encryptNames,
    );
    _mounted[archivePath] = mount;
    _passwords[archivePath] = password;
    _attachWatcher(mount);
    await _persist();
    return mount;
  }

  static void _attachWatcher(ArchiveMount mount) {
    final watcher = WatcherFactory.create();
    watcher.onChanged = (_) => _scheduleWriteBack(mount.archivePath);
    watcher.watch(mount.mountPath);
    _watchers[mount.archivePath] = watcher;
  }

  static void _scheduleWriteBack(String archivePath) {
    _debounce[archivePath]?.cancel();
    _dirty.add(archivePath);
    _debounce[archivePath] = Timer(
      const Duration(milliseconds: 2500),
      () => unawaited(_writeBack(archivePath)),
    );
  }

  /// 立即写回（测试/卸载前调用）。
  static Future<bool> flush(String archivePath) async {
    _debounce[archivePath]?.cancel();
    return _writeBack(archivePath);
  }

  static Future<bool> _writeBack(String archivePath) async {
    if (_writing.contains(archivePath)) {
      _dirty.add(archivePath);
      return await (_writeCompleters[archivePath]?.future ??
          Future<bool>.value(false));
    }
    _writing.add(archivePath);
    final completion = Completer<bool>();
    _writeCompleters[archivePath] = completion;
    var ok = false;
    try {
      do {
        ok = await _writeBackOnce(archivePath);
        if (!ok) break;
      } while (_dirty.remove(archivePath));
      return ok;
    } finally {
      _writing.remove(archivePath);
      _writeCompleters.remove(archivePath);
      completion.complete(ok);
    }
  }

  static Future<bool> _writeBackOnce(String archivePath) async {
    final mount = _mounted[archivePath];
    if (mount == null || mount.mode != 'workspace') return true;
    try {
      final password = _passwords[archivePath];
      if (password == null && await _needsPassword(archivePath)) {
        _errors[archivePath] = '加密归档写回需要密码：请卸载后带密码重新挂载';
        onStatus?.call(archivePath, _errors[archivePath]);
        return false;
      }
      final ws = Directory(mount.mountPath);
      if (!await ws.exists()) return false;
      final inputs =
          await ws.list(followLinks: false).map((e) => e.path).toList();
      if (inputs.isEmpty) return true;
      await ArchiveVersionService.backup(
        archivePath,
        note: '工作区写回前自动备份',
        operation: 'workspace-write',
      );
      final tmp = '${mount.mountPath}.rebuild.tmp';
      final engine = ArchiveService();
      final created = await engine.compress(
        inputs: inputs,
        outputPath: tmp,
        format: _formatOf(_extOf(archivePath)),
        level: 6,
        password: password,
        encryptContent: password != null && password.isNotEmpty,
        encryptNames: mount.encryptNames,
      );
      if (!created.success) {
        _errors[archivePath] = '写回失败：${created.message}';
        onStatus?.call(archivePath, _errors[archivePath]);
        return false;
      }
      await File(tmp).rename(archivePath);
      _errors[archivePath] = null;
      onStatus?.call(archivePath, null);
      return true;
    } catch (e) {
      _errors[archivePath] = '写回异常：$e';
      onStatus?.call(archivePath, _errors[archivePath]);
      return false;
    }
  }

  static Future<bool> _needsPassword(String archivePath) async {
    try {
      return await ArchiveService().isEncrypted(archivePath);
    } catch (_) {
      return false;
    }
  }

  static Future<void> unmount(String archivePath) async {
    final mount = _mounted[archivePath];
    if (mount == null) return;
    _debounce.remove(archivePath)?.cancel();
    if (mount.mode == 'workspace') {
      _watchers.remove(archivePath)?.stopAll();
      final flushed = await flush(archivePath);
      if (!flushed) {
        _attachWatcher(mount);
        throw StateError(
          _errors[archivePath] ?? '工作区写回失败，已保留工作区，未执行卸载',
        );
      }
      _mounted.remove(archivePath);
      _passwords.remove(archivePath);
      try {
        final ws = Directory(mount.mountPath);
        if (await ws.exists()) await ws.delete(recursive: true);
      } catch (_) {}
    } else {
      _mounted.remove(archivePath);
      final fusermount = BundledToolResolver.execute('fusermount3') ??
          BundledToolResolver.execute('fusermount');
      if (fusermount == null) {
        throw UnsupportedError('未检测到 fusermount');
      }
      final result = await Process.run(fusermount, ['-u', mount.mountPath]);
      if (result.exitCode != 0) {
        _mounted[archivePath] = mount;
        throw ProcessException(
          fusermount,
          ['-u', mount.mountPath],
          '${result.stderr}',
          result.exitCode,
        );
      }
    }
    await _persist();
  }

  static Future<void> restore() async {
    try {
      final file = File(_manifestPath);
      if (!await file.exists()) return;
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! List) return;
      final fuseMounts = <String>{};
      try {
        final raw = await File('/proc/mounts').readAsLines();
        for (final line in raw) {
          final parts = line.split(' ');
          if (parts.length > 1) fuseMounts.add(parts[1]);
        }
      } catch (_) {}
      for (final item in decoded) {
        if (item is! Map) continue;
        final archive = item['archivePath']?.toString() ?? '';
        final mountPath = item['mountPath']?.toString() ?? '';
        final mode = item['mode']?.toString() ?? 'fuse';
        if (archive.isEmpty || mountPath.isEmpty) continue;
        if (mode == 'fuse') {
          if (!fuseMounts.contains(mountPath)) continue;
          _mounted[archive] = ArchiveMount(
            archivePath: archive,
            mountPath: mountPath,
            mode: 'fuse',
          );
        } else {
          if (!await Directory(mountPath).exists()) continue;
          final mount = ArchiveMount(
            archivePath: archive,
            mountPath: mountPath,
            mode: 'workspace',
            encryptNames: item['encryptNames'] == true,
          );
          _mounted[archive] = mount;
          // 重启后无密码：加密归档写回会诚实报错，普通归档继续监听。
          _attachWatcher(mount);
        }
      }
      await _persist();
    } catch (_) {}
  }

  static Future<void> _persist() async {
    try {
      final file = File(_manifestPath);
      await file.parent.create(recursive: true);
      // 密码不落盘：重启后加密归档需重新带密码挂载。
      await file.writeAsString(jsonEncode([
        for (final mount in _mounted.values)
          {
            'archivePath': mount.archivePath,
            'mountPath': mount.mountPath,
            'mode': mount.mode,
            'encryptNames': mount.encryptNames,
          },
      ]));
    } catch (_) {}
  }
}
