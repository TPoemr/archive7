import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

/// 应用数据目录定位（不依赖 path_provider 插件）。
///
/// 背景：`shared_preferences_linux` 内部用 `path_provider_linux` 的
/// `getApplicationSupportPath()` 定位目录，而后者在部分 Linux 环境下
/// 返回 null（`xdg-user-dir` 缺失或环境变量不完整），导致设置无法落盘。
///
/// 这里直接按 XDG 规范推导路径，保证持久化在任何 Linux 环境下都可用：
///   - `$XDG_DATA_HOME/<appId>` 或 `~/.local/share/<appId>`
class AppPaths {
  const AppPaths._();

  /// 应用 ID（与 Linux runner 的 APPLICATION_ID 一致）。
  static const appId = 'com.archive7.studio';

  /// 数据目录覆盖（测试用）。
  ///
  /// 为 null 时按 XDG 规范推导；测试可指向临时目录，
  /// 避免多个测试实例与正在运行的应用互相覆盖同一份 settings.json。
  static String? overrideDataDir;

  /// 数据目录（`XDG_DATA_HOME` 优先）。
  static String dataDir() {
    final override = overrideDataDir;
    if (override != null && override.isNotEmpty) {
      return p.join(override, appId);
    }
    final String base;
    if (Platform.isWindows) {
      base = windowsDataBase(
        localAppData: Platform.environment['LOCALAPPDATA'],
        profile: Platform.environment['USERPROFILE'],
        fallback: Directory.current.path,
      );
    } else {
      final xdg = Platform.environment['XDG_DATA_HOME'];
      final home = Platform.environment['HOME'];
      base = xdg != null && xdg.isNotEmpty
          ? xdg
          : '${home ?? Directory.current.path}/.local/share';
    }
    return p.join(base, appId);
  }

  /// Windows 本地数据根目录，独立于宿主平台以便测试。
  @visibleForTesting
  static String windowsDataBase({
    String? localAppData,
    String? profile,
    required String fallback,
  }) {
    if (localAppData != null && localAppData.isNotEmpty) return localAppData;
    if (profile != null && profile.isNotEmpty) {
      return p.join(profile, 'AppData', 'Local');
    }
    return fallback;
  }

  /// 确保目录存在，返回其路径。
  static String ensureDataDir() {
    final dir = dataDir();
    try {
      final d = Directory(dir);
      if (!d.existsSync()) d.createSync(recursive: true);
    } catch (_) {
      // 无权限时忽略（写入时会失败，但不影响其他功能）
    }
    return dir;
  }

  /// 设置文件完整路径。
  static String settingsFile() => p.join(ensureDataDir(), 'settings.json');

  /// 读取设置 JSON；不存在或损坏时返回空 Map。
  static Map<String, dynamic> readSettings() {
    try {
      final f = File(settingsFile());
      if (!f.existsSync()) return {};
      final raw = f.readAsStringSync();
      if (raw.trim().isEmpty) return {};
      final decoded = _decode(raw);
      return decoded;
    } catch (_) {
      return {};
    }
  }

  /// 写入设置 JSON（原子替换，避免半写状态）。
  static void writeSettings(Map<String, dynamic> data) {
    try {
      final dir = ensureDataDir();
      final target = p.join(dir, 'settings.json');
      final tmp = '$target.${DateTime.now().microsecondsSinceEpoch}.tmp';
      final handle = File(tmp).openSync(mode: FileMode.write);
      try {
        handle.writeStringSync(jsonEncode(data));
        handle.flushSync();
      } finally {
        handle.closeSync();
      }
      if (Platform.isWindows && File(target).existsSync()) {
        final backup = '$target.${DateTime.now().microsecondsSinceEpoch}.bak';
        File(target).renameSync(backup);
        try {
          File(tmp).renameSync(target);
          File(backup).deleteSync();
        } catch (_) {
          File(backup).renameSync(target);
          rethrow;
        }
      } else {
        File(tmp).renameSync(target);
      }
    } catch (_) {
      // 落盘失败不阻断 UI
    }
  }

  static Map<String, dynamic> _decode(String raw) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        return decoded.map((key, value) => MapEntry(key.toString(), value));
      }
    } catch (_) {
      // 损坏的设置按空配置处理。
    }
    return <String, dynamic>{};
  }
}
