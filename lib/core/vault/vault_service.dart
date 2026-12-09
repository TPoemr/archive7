import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// 一条保存的归档密码。
class VaultEntry {
  /// 归档标识（用于检索：通常是归档文件名或路径）。
  final String target;

  /// 密码明文（仅在内存中，不落盘）。
  final String password;

  /// 备注。
  final String note;

  /// 创建时间（ISO8601）。
  final String createdAt;

  const VaultEntry({
    required this.target,
    required this.password,
    this.note = '',
    this.createdAt = '',
  });

  /// 展示用标识（不含路径的末段）。
  String get displayName {
    final separator = target.lastIndexOf(RegExp(r'[/\\]'));
    return separator < 0 ? target : target.substring(separator + 1);
  }
}

/// 密码本服务：把归档密码存入系统密钥环。
///
/// 平台后端：
/// - Linux：`secret-tool`（libsecret / GNOME Keyring / KWallet 的统一 CLI）
/// - macOS / Windows：Flutter Secure Storage（Keychain / Credential Manager）
/// - Web：不可用（浏览器无系统密钥环）
///
/// **安全特性**：密码只存在于系统密钥环与进程内存中，
/// **绝不写入应用自身的设置文件**。
class VaultService {
  const VaultService();

  /// 密钥环中的应用标识（attribute）。
  static const String application = 'archive7-studio';

  /// 密钥环中的 schema 标签。
  static const String schemaName = 'ARCHIVE 7';

  /// 后端可用性（缓存）。
  static bool? _availableCache;
  static const _storage = FlutterSecureStorage();
  static const _indexKey = 'archive7.vault.index.v1';
  static const _macOptions = MacOsOptions(
    accessibility: KeychainAccessibility.first_unlock_this_device,
  );

  static bool get _useNativeStorage =>
      !kIsWeb && (Platform.isWindows || Platform.isMacOS);

  @visibleForTesting
  static void resetAvailabilityCache() => _availableCache = null;

  /// 当前平台是否有可用的系统密钥环。
  static bool get isAvailable {
    if (lookupOverride != null || listOverride != null) return true;
    if (_availableCache != null) return _availableCache!;
    if (_useNativeStorage) {
      _availableCache = true;
    } else if (Platform.isLinux) {
      _availableCache = _which('secret-tool') != null;
    } else if (Platform.isMacOS) {
      _availableCache = _which('security') != null;
    } else {
      _availableCache = false;
    }
    return _availableCache!;
  }

  /// 子进程环境。
  ///
  /// `secret-tool` 需要连到会话 D-Bus 才能访问 GNOME Keyring。
  /// 某些宿主环境（如测试沙箱）不会自动传递 `DBUS_SESSION_BUS_ADDRESS`，
  /// 这里显式补齐，避免「命令找不到」之外更难排查的静默失败。
  static Map<String, String> get _childEnv {
    final env = <String, String>{...Platform.environment};

    // D-Bus 会话地址
    final dbus = env['DBUS_SESSION_BUS_ADDRESS'];
    if (dbus == null || dbus.isEmpty) {
      final runtime = env['XDG_RUNTIME_DIR'] ?? '/run/user/${_uid()}';
      final bus = '$runtime/bus';
      if (File(bus).existsSync()) {
        env['DBUS_SESSION_BUS_ADDRESS'] = 'unix:path=$bus';
      }
    }

    // 显示环境（libsecret 可能需要）
    if (env['DISPLAY'] == null && env['WAYLAND_DISPLAY'] == null) {
      final runtime = env['XDG_RUNTIME_DIR'];
      if (runtime != null && runtime.isNotEmpty) {
        final wl = File('$runtime/wayland-0');
        if (wl.existsSync()) {
          env['WAYLAND_DISPLAY'] = 'wayland-0';
        }
      }
    }

    return env;
  }

  /// 当前用户 UID。
  static int _uid() {
    try {
      return int.parse(Platform.environment['UID'] ?? '1000');
    } catch (_) {
      return 1000;
    }
  }

  /// 查找可执行文件路径。
  static String? _which(String name) {
    try {
      final result = Process.runSync('which', [name]);
      if (result.exitCode != 0) return null;
      final p = (result.stdout as String).trim();
      return p.isEmpty ? null : p;
    } catch (_) {
      return null;
    }
  }

  /// 保存一条密码。
  ///
  /// 同一 [target] 重复保存会覆盖旧值。
  Future<bool> save(String target, String password, {String note = ''}) async {
    if (!isAvailable) return false;
    if (target.isEmpty || password.isEmpty) return false;

    try {
      if (_useNativeStorage) {
        final index = await _nativeIndex();
        index[target] = {
          'note': note,
          'createdAt': DateTime.now().toUtc().toIso8601String(),
        };
        await _nativeWrite(target, password);
        await _nativeSaveIndex(index);
        return true;
      }
      if (Platform.isLinux) {
        // 先清除同 target 的旧条目（secret-tool 无覆盖语义）
        await _linuxClear(target);
        // label 编码：ARCHIVE 7 · [备注 ·] target
        final label = note.isEmpty
            ? '$schemaName · $target'
            : '$schemaName · $note · $target';
        final proc = await Process.start(
          'secret-tool',
          [
            'store',
            '--label=$label',
            'application',
            application,
            'target',
            target
          ],
          mode: ProcessStartMode.normal,
          environment: _childEnv,
          includeParentEnvironment: true,
        );
        proc.stdin.write(password);
        await proc.stdin.close();
        final code = await proc.exitCode;
        return code == 0;
      }

      if (Platform.isMacOS) {
        // Keychain：先删除同项再写入
        await Process.run(
          'security',
          ['delete-generic-password', '-s', application, '-a', target],
        );
        final proc = await Process.start(
          'security',
          [
            'add-generic-password',
            '-a',
            target,
            '-s',
            application,
            '-w',
            password,
            '-D',
            schemaName,
          ],
        );
        final code = await proc.exitCode;
        return code == 0;
      }
      return false;
    } catch (_) {
      return false;
    }
  }

  /// 按 target 读取密码。
  /// 测试缝：非 null 时替代系统密钥环查询。
  /// 测试不得读写用户真实密钥环，自动匹配链路经此缝验证。
  static Future<String?> Function(String target)? lookupOverride;

  /// 测试缝：非 null 时替代系统密钥环列表。
  static Future<List<VaultEntry>> Function()? listOverride;

  Future<String?> lookup(String target) async {
    final override = lookupOverride;
    if (override != null) return override(target);
    if (!isAvailable) return null;
    try {
      if (_useNativeStorage) return _nativeRead(target);
      if (Platform.isLinux) {
        final r = await Process.run(
          'secret-tool',
          ['lookup', 'application', application, 'target', target],
          environment: _childEnv,
          includeParentEnvironment: true,
        );
        if (r.exitCode != 0) return null;
        final v = (r.stdout as String).trim();
        return v.isEmpty ? null : v;
      }

      if (Platform.isMacOS) {
        final r = await Process.run(
          'security',
          ['find-generic-password', '-s', application, '-a', target, '-w'],
        );
        if (r.exitCode != 0) return null;
        final v = (r.stdout as String).trim();
        return v.isEmpty ? null : v;
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  /// 列出所有已保存的条目。
  ///
  /// 实现说明：`secret-tool search --all` 在非 TTY 环境下**不输出**
  /// `attribute.*` 行，因此无法从中解析出 `target`。
  /// 解决办法：把 target 编码进 `label`（形如 `ARCHIVE 7 · <target>`），
  /// 这样只依赖 `label` 与 `secret` 两行即可还原完整信息。
  Future<List<VaultEntry>> list() async {
    final override = listOverride;
    if (override != null) return override();
    if (!isAvailable) return const [];
    try {
      if (_useNativeStorage) {
        final index = await _nativeIndex();
        final out = <VaultEntry>[];
        for (final entry in index.entries) {
          final password = await _nativeRead(entry.key);
          if (password == null || password.isEmpty) continue;
          final metadata = entry.value as Map<String, dynamic>;
          out.add(VaultEntry(
            target: entry.key,
            password: password,
            note: metadata['note'] as String? ?? '',
            createdAt: metadata['createdAt'] as String? ?? '',
          ));
        }
        return out;
      }
      if (Platform.isLinux) {
        final r = await Process.run(
          'secret-tool',
          ['search', '--all', 'application', application],
          environment: _childEnv,
          includeParentEnvironment: true,
        );
        if (r.exitCode != 0) return const [];

        final out = <VaultEntry>[];
        final lines = (r.stdout as String).split('\n');

        String password = '';
        String label = '';
        String created = '';
        String? target;

        void flush() {
          final t = target ?? _targetFromLabel(label);
          if (t != null && t.isNotEmpty) {
            out.add(VaultEntry(
              target: t,
              password: password,
              note: label == schemaName ? '' : _noteFromLabel(label),
              createdAt: created,
            ));
          }
          password = '';
          label = '';
          created = '';
          target = null;
        }

        for (final line in lines) {
          final t = line.trim();
          if (t.isEmpty) continue;
          // 块头 `[/N]`
          if (t.startsWith('[/')) {
            flush();
            continue;
          }
          final i = t.indexOf(' = ');
          if (i <= 0) continue;
          final k = t.substring(0, i);
          final v = t.substring(i + 3);
          switch (k) {
            case 'secret':
              password = v;
              break;
            case 'label':
              label = v;
              break;
            case 'created':
              created = v;
              break;
            case 'attribute.target':
              // 有属性行时直接采用（更可靠）
              target = v;
              break;
          }
        }
        flush();
        return out;
      }

      if (Platform.isMacOS) {
        // Keychain 不支持按 attribute 列举；用 dump 解析（较慢，条目少时可用）
        final r = await Process.run(
          'security',
          ['dump-keychain'],
          environment: _childEnv,
          includeParentEnvironment: true,
        );
        if (r.exitCode != 0) return const [];
        final out = <VaultEntry>[];
        final text = r.stdout as String;

        final blocks = text.split('0x00000007');
        for (final b in blocks) {
          if (!b.contains('svce')) continue;
          final acct = _match(b, '"acct"<blob>="([^"]*)"');
          final svce = _match(b, '"svce"<blob>="([^"]*)"');
          final data = _match(b, '"data"<blob>="([^"]*)"');
          if (svce != application) continue;
          if (acct == null) continue;
          out.add(VaultEntry(
            target: acct,
            password: data == null ? '' : _decodeHex(data),
            note: '',
          ));
        }
        return out;
      }
      return const [];
    } catch (_) {
      return const [];
    }
  }

  /// 从 label 反解 target。
  ///
  /// label 格式：`ARCHIVE 7 · <target>` 或 `ARCHIVE 7 · <note> · <target>`。
  static String? _targetFromLabel(String label) {
    if (label.isEmpty) return null;
    const marker = '$schemaName · ';
    final i = label.indexOf(marker);
    if (i < 0) return null;
    final rest = label.substring(i + marker.length);
    if (rest.isEmpty) return null;

    // 末尾一段是 target（可能含 `·`，取最后一个分隔符之后）
    final sep = rest.lastIndexOf(' · ');
    return sep < 0 ? rest : rest.substring(sep + 3);
  }

  /// 从 label 反解备注（target 之前的部分）。
  static String _noteFromLabel(String label) {
    const marker = '$schemaName · ';
    final i = label.indexOf(marker);
    if (i < 0) return '';
    final rest = label.substring(i + marker.length);
    final sep = rest.lastIndexOf(' · ');
    if (sep < 0) return '';
    return rest.substring(0, sep).trim();
  }

  /// 删除一条密码。
  Future<bool> remove(String target) async {
    if (!isAvailable) return false;
    try {
      if (_useNativeStorage) {
        final index = await _nativeIndex();
        final existed = index.remove(target) != null;
        await _storage.delete(key: _nativeKey(target));
        await _nativeSaveIndex(index);
        return existed;
      }
      if (Platform.isLinux) {
        return await _linuxClear(target) == 0;
      }
      if (Platform.isMacOS) {
        final r = await Process.run(
          'security',
          ['delete-generic-password', '-s', application, '-a', target],
        );
        return r.exitCode == 0;
      }
      return false;
    } catch (_) {
      return false;
    }
  }

  /// 清空全部条目。
  Future<int> clearAll() async {
    if (!isAvailable) return 0;
    final items = await list();
    var n = 0;
    for (final e in items) {
      if (await remove(e.target)) n++;
    }
    return n;
  }

  String _nativeKey(String target) {
    final digest = sha256.convert(utf8.encode(target)).toString();
    return '$application.vault.$digest';
  }

  Future<void> _nativeWrite(String target, String password) async {
    if (Platform.isWindows) {
      await _storage.write(
        key: _nativeKey(target),
        value: password,
        wOptions: const WindowsOptions(),
      );
    } else {
      await _storage.write(
        key: _nativeKey(target),
        value: password,
        mOptions: _macOptions,
      );
    }
  }

  Future<String?> _nativeRead(String target) async {
    if (Platform.isWindows) {
      return _storage.read(
        key: _nativeKey(target),
        wOptions: const WindowsOptions(),
      );
    }
    return _storage.read(key: _nativeKey(target), mOptions: _macOptions);
  }

  Future<Map<String, dynamic>> _nativeIndex() async {
    final raw = Platform.isWindows
        ? await _storage.read(key: _indexKey, wOptions: const WindowsOptions())
        : await _storage.read(key: _indexKey, mOptions: _macOptions);
    if (raw == null || raw.isEmpty) return {};
    final decoded = jsonDecode(raw);
    return decoded is Map<String, dynamic> ? decoded : <String, dynamic>{};
  }

  Future<void> _nativeSaveIndex(Map<String, dynamic> index) async {
    final value = jsonEncode(index);
    if (Platform.isWindows) {
      await _storage.write(
          key: _indexKey, value: value, wOptions: const WindowsOptions());
    } else {
      await _storage.write(key: _indexKey, value: value, mOptions: _macOptions);
    }
  }

  /// Linux 下清除指定 target 的条目。
  Future<int> _linuxClear(String target) async {
    try {
      final r = await Process.run(
        'secret-tool',
        ['clear', 'application', application, 'target', target],
        environment: _childEnv,
      );
      return r.exitCode;
    } catch (_) {
      return -1;
    }
  }

  /// 从文本中提取第一个匹配分组。
  static String? _match(String text, String pattern) {
    final re = RegExp(pattern);
    final m = re.firstMatch(text);
    return m?.group(1);
  }

  /// 解码 macOS `security dump-keychain` 的十六进制串。
  static String _decodeHex(String hex) {
    final cleaned = hex.replaceAll(RegExp(r'[^0-9A-Fa-f]'), '');
    if (cleaned.isEmpty) return '';
    try {
      final bytes = <int>[];
      for (var i = 0; i + 1 < cleaned.length; i += 2) {
        bytes.add(int.parse(cleaned.substring(i, i + 2), radix: 16));
      }
      return utf8.decode(bytes, allowMalformed: true);
    } catch (_) {
      return '';
    }
  }
}
