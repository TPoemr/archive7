import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';

import '../organization/organization_models.dart';
import '../state/app_state.dart';

/// 命令行动作。
///
/// 由文件管理器的右键菜单 / 桌面启动器传入：
/// - `--extract-here <路径...>` —— 解压到归档所在目录
/// - `--test <路径...>` —— 校验完整性
/// - `--compress <路径...>` —— 使用当前默认设置直接压缩
/// - `--open <路径...>` —— 打开归档（默认行为）
class CliAction {
  /// 动作类型。
  final String kind;

  /// 目标路径列表。
  final List<String> paths;

  const CliAction({required this.kind, this.paths = const []});

  /// 是否为空动作（无参数启动）。
  bool get isEmpty => kind.isEmpty;

  /// 解析命令行参数。
  ///
  /// 支持的格式：
  /// - `--extract-here a.7z b.zip`
  /// - `--test a.7z`
  /// - `--open a.7z`
  /// - 裸路径（视为 open）
  static CliAction parse(List<String> args) {
    if (args.isEmpty) return const CliAction(kind: '');
    final callback = args.where(
      (argument) => argument.toLowerCase().startsWith('archive7://'),
    );
    if (callback.isNotEmpty) {
      return CliAction(kind: '--auth-callback', paths: [callback.first]);
    }

    // 找到第一个已知动作标记
    const known = {'--extract-here', '--test', '--compress', '--open'};
    String? kind;
    var rest = <String>[];

    for (var i = 0; i < args.length; i++) {
      final a = args[i];
      if (known.contains(a)) {
        kind = a;
        rest = args.sublist(i + 1);
        break;
      }
    }

    // 无标记：第一个非选项参数即为要打开的文件
    if (kind == null) {
      final files = args.where((a) => !a.startsWith('-')).toList();
      if (files.isEmpty) return const CliAction(kind: '');
      return CliAction(kind: '--open', paths: files);
    }

    // 过滤掉选项参数
    final paths = rest.where((a) => !a.startsWith('-')).toList();
    return CliAction(kind: kind, paths: paths);
  }

  /// 从 `/proc/self/cmdline` 的原始 argv 解析动作。
  ///
  /// [raw] 的第一项是应用自身路径（argv[0]），会被剔除，
  /// 避免无参数启动时把它误判为「要打开的归档」。
  static CliAction parseRaw(List<String> raw) {
    if (raw.isEmpty) return const CliAction(kind: '');
    return parse(raw.skip(1).toList());
  }
}

/// 执行命令行动作。
class CliRunner {
  const CliRunner._();

  /// 执行动作，返回是否已处理（处理后应用可退出）。
  static Future<bool> run(AppState st, CliAction action) async {
    if (action.isEmpty) return false;

    final tracePaths =
        action.kind == '--auth-callback' ? const ['<redacted>'] : action.paths;
    // ignore: avoid_print
    print('CLI_TRACE action=${action.kind} paths=$tracePaths');

    switch (action.kind) {
      case '--auth-callback':
        await _authCallback(st, action.paths);
        return true;
      case '--extract-here':
        await _extractHere(st, action.paths);
        return true;
      case '--test':
        await _test(st, action.paths);
        return true;
      case '--compress':
        await _compress(st, action.paths);
        return true;
      case '--open':
        await _open(st, action.paths);
        return true;
    }
    return false;
  }

  static Future<void> _authCallback(AppState st, List<String> paths) async {
    if (paths.length != 1) {
      st.showToast('OIDC 回跳参数无效');
      return;
    }
    try {
      await st.organizationSession.completeOidcRedirect(paths.single);
      st.showToast('组织登录成功');
    } on OrganizationException catch (error) {
      st.showToast(error.message);
    } on Object {
      st.showToast('OIDC 回跳无效或已过期');
    }
  }

  /// 解压到归档所在目录。
  static Future<void> _extractHere(AppState st, List<String> paths) async {
    for (final p in paths) {
      final task = st.addTask(
        name: '解压 ${_basename(p)}',
        sub: '正在解压',
        color: const Color(0xFF5B6CFF),
        total: 1,
        silent: true,
        op: 'extract',
        source: p,
        output: File(p).parent.path,
      );
      st.runTask(task);
    }
    st.showToast('已加入解压队列：${paths.length} 个文件');
    // ignore: avoid_print
    print('CLI_TRACE extract queued=${paths.length}');
  }

  /// 校验完整性。
  static Future<void> _test(AppState st, List<String> paths) async {
    for (final p in paths) {
      final task = st.addTask(
        name: '校验 ${_basename(p)}',
        sub: '正在校验',
        color: const Color(0xFF5B6CFF),
        total: 1,
        silent: true,
        op: 'test',
        source: p,
      );
      st.runTask(task);
    }
    st.showToast('已加入校验队列：${paths.length} 个文件');
    // ignore: avoid_print
    print('CLI_TRACE test queued=${paths.length}');
  }

  /// 打开归档。
  static Future<void> _open(AppState st, List<String> paths) async {
    final nonArchives = paths.where((p) => !_isArchivePath(p)).toList();
    if (nonArchives.isNotEmpty || paths.isEmpty) {
      await _compress(st, paths);
      return;
    }
    for (final path in paths) {
      await st.openArchiveAt(path);
    }
  }

  /// 文件管理器右键或桌面图标拖入后的自动压缩。
  static Future<void> _compress(AppState st, List<String> paths) async {
    final inputs =
        paths.where((p) => p.isNotEmpty && File(p).existsSync()).toList();
    if (inputs.isEmpty) {
      st.showToast('没有可压缩的文件');
      return;
    }
    final first = FileSystemEntity.typeSync(inputs.first) ==
            FileSystemEntityType.directory
        ? Directory(inputs.first)
        : File(inputs.first);
    final outDir = first.parent.path;
    final stamp = DateTime.now();
    final base = inputs.length == 1
        ? _stem(_basename(inputs.first))
        : '归档_${stamp.year}${_two(stamp.month)}${_two(stamp.day)}_'
            '${_two(stamp.hour)}${_two(stamp.minute)}${_two(stamp.second)}';
    final format = st.defaultFormat;
    final output = _uniqueOutput(
      '$outDir/$base.${_extensionForFormat(format)}',
    );
    final bytes = await _sumSizes(inputs);
    final volume = st.defaultVolumeMb;
    final task = st.addTask(
      name: _basename(output),
      sub: '正在压缩',
      color: const Color(0xFF5B6CFF),
      total: inputs.length,
      silent: true,
      op: 'compress',
      source: inputs.first,
      output: output,
      format: format,
      level: st.defaultLevel,
      sources: inputs,
      volumeSize: volume,
      inputBytes: bytes,
    );
    st.runTask(task);
    st.showToast('已从文件管理器加入压缩：${_basename(output)}');
    // ignore: avoid_print
    print('CLI_TRACE compress queued=${inputs.length} output=$output');
  }

  static bool _isArchivePath(String path) {
    final lower = path.toLowerCase();
    return RegExp(
      r'\.(7z|zip|rar|tar|tgz|gz|bz2|xz|zst|lzma|iso|cab|lzh|arj|cpio|rpm|deb|wim|z)(\.\d{3})?$',
    ).hasMatch(lower);
  }

  static String _extensionForFormat(String format) => switch (format) {
        'gzip' => 'gz',
        'bzip2' => 'bz2',
        'zstd' => 'zst',
        _ => format,
      };

  static String _basename(String path) {
    final normalized = path.replaceAll('\\', '/');
    return normalized.substring(normalized.lastIndexOf('/') + 1);
  }

  static String _stem(String name) {
    final dot = name.lastIndexOf('.');
    return dot > 0 ? name.substring(0, dot) : name;
  }

  static String _uniqueOutput(String preferred) {
    if (!File(preferred).existsSync() && !Directory(preferred).existsSync()) {
      return preferred;
    }
    final slash = preferred.lastIndexOf('/');
    final parent = preferred.substring(0, slash);
    final name = preferred.substring(slash + 1);
    final dot = name.lastIndexOf('.');
    final stem = dot > 0 ? name.substring(0, dot) : name;
    final ext = dot > 0 ? name.substring(dot) : '';
    for (var i = 1; i < 10000; i++) {
      final candidate = '$parent/$stem ($i)$ext';
      if (!File(candidate).existsSync() && !Directory(candidate).existsSync()) {
        return candidate;
      }
    }
    return '$parent/$stem-${DateTime.now().microsecondsSinceEpoch}$ext';
  }

  static Future<int> _sumSizes(List<String> paths) async {
    var total = 0;
    for (final path in paths) {
      final file = File(path);
      if (await file.exists()) {
        total += await file.length();
        continue;
      }
      final dir = Directory(path);
      if (!await dir.exists()) continue;
      await for (final entity in dir.list(recursive: true)) {
        if (entity is File) {
          try {
            total += await entity.length();
          } catch (_) {}
        }
      }
    }
    return total;
  }

  static String _two(int value) => value.toString().padLeft(2, '0');

  /// 从进程参数读取动作（仅桌面端可用）。
  ///
  /// **为什么不用 `Platform.executableArguments`**：
  /// GTK 的 `GApplication` 会重写 `argv`（剥离自身选项），导致
  /// 通过 `.desktop` 的 `Actions` 传入的 `--extract-here` 等标记丢失。
  /// 直接读 `/proc/self/cmdline`（Linux）能拿到**原始启动参数**，
  /// 这是唯一可靠来源。
  static CliAction fromProcess([List<String>? entrypointArguments]) {
    // 优先读 /proc/self/cmdline（Linux 原始参数）
    final raw = _rawCmdline();
    if (raw != null && raw.isNotEmpty) {
      final action = CliAction.parseRaw(raw);
      if (!action.isEmpty) return action;
    }

    // Windows/macOS 使用引擎传入的 Dart 入口参数。
    final arguments = entrypointArguments ?? Platform.executableArguments;
    try {
      return CliAction.parse(arguments);
    } catch (_) {
      return const CliAction(kind: '');
    }
  }

  /// 读取 Linux 原始命令行参数。
  static List<String>? _rawCmdline() {
    try {
      final f = File('/proc/self/cmdline');
      if (!f.existsSync()) return null;
      final bytes = f.readAsBytesSync();
      // NUL 分隔
      final parts = <String>[];
      var start = 0;
      for (var i = 0; i < bytes.length; i++) {
        if (bytes[i] == 0) {
          if (i > start) {
            parts.add(
                utf8.decode(bytes.sublist(start, i), allowMalformed: true));
          }
          start = i + 1;
        }
      }
      if (start < bytes.length) {
        parts.add(utf8.decode(bytes.sublist(start), allowMalformed: true));
      }
      return parts;
    } catch (_) {
      return null;
    }
  }
}
