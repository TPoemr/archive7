import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';

import '../state/app_paths.dart';
import '../update/version.dart';

/// 一条崩溃 / 异常记录。
class CrashRecord {
  const CrashRecord({
    required this.at,
    required this.source,
    required this.error,
    this.stack = '',
    this.version = '',
    this.build = '',
    this.platform = '',
  });

  final DateTime at;
  final String source;
  final String error;
  final String stack;
  final String version;
  final String build;
  final String platform;

  Map<String, Object?> toJson() => {
        'at': at.toIso8601String(),
        'source': source,
        'error': error,
        'stack': stack,
        'version': version,
        'build': build,
        'platform': platform,
      };

  static CrashRecord? fromJson(Map<String, Object?> json) {
    final at = DateTime.tryParse(json['at']?.toString() ?? '');
    if (at == null) return null;
    return CrashRecord(
      at: at,
      source: json['source']?.toString() ?? '',
      error: json['error']?.toString() ?? '',
      stack: json['stack']?.toString() ?? '',
      version: json['version']?.toString() ?? '',
      build: json['build']?.toString() ?? '',
      platform: json['platform']?.toString() ?? '',
    );
  }
}

/// 应用内崩溃报告。
///
/// 原则：
/// - 只写本机 XDG 数据目录，**不自动上传**；
/// - 写前脱敏：Home 路径、凭据样式字段、Basic Auth 都会被打码；
/// - 环形缓冲最多 20 条，避免无限增长；
/// - 崩溃时留下 flag，供下次启动时自动回滚 / 提示用户。
class CrashReporter {
  CrashReporter._();

  static const int maxRecords = 20;
  static bool _installed = false;

  static String get _dir => '${AppPaths.ensureDataDir()}/crashes';
  static String get logFile => '$_dir/crash-log.jsonl';
  static String get flagFile => '$_dir/pending-crash.json';

  /// 在 runApp 之前安装全局钩子。
  static void install() {
    if (_installed) return;
    _installed = true;
    FlutterError.onError = (details) {
      record(
        source: 'flutter',
        error: details.exceptionAsString(),
        stack: details.stack?.toString() ?? '',
      );
      FlutterError.presentError(details);
    };
    WidgetsBinding.instance.platformDispatcher.onError = (error, stack) {
      record(source: 'zone', error: '$error', stack: '$stack');
      return true;
    };
  }

  /// 供 runZonedGuarded 使用。
  static void recordZone(Object error, StackTrace stack) {
    record(source: 'zone', error: '$error', stack: '$stack');
  }

  static CrashRecord record({
    required String source,
    required String error,
    String stack = '',
  }) {
    final safeError = redact(error);
    final safeStack = redact(stack);
    final item = CrashRecord(
      at: DateTime.now().toUtc(),
      source: source,
      error: safeError,
      stack: safeStack,
      version: AppVersion.current,
      build: '${AppVersion.currentBuild}',
      platform: Platform.operatingSystem,
    );
    try {
      final dir = Directory(_dir);
      if (!dir.existsSync()) dir.createSync(recursive: true);
      final existing = <Map<String, Object?>>[];
      final file = File(logFile);
      if (file.existsSync()) {
        for (final line in file.readAsLinesSync()) {
          if (line.trim().isEmpty) continue;
          try {
            final decoded = jsonDecode(line);
            if (decoded is Map<String, Object?>) existing.add(decoded);
          } catch (_) {}
        }
      }
      existing.add(item.toJson());
      final kept = existing.length > maxRecords
          ? existing.sublist(existing.length - maxRecords)
          : existing;
      final buffer = StringBuffer();
      for (final row in kept) {
        buffer.writeln(jsonEncode(row));
      }
      file.writeAsStringSync(buffer.toString());
      File(flagFile).writeAsStringSync(jsonEncode(item.toJson()));
    } catch (_) {
      // 崩溃报告失败不能反过来让应用崩掉。
    }
    return item;
  }

  static List<CrashRecord> readAll() {
    final file = File(logFile);
    if (!file.existsSync()) return const [];
    final out = <CrashRecord>[];
    for (final line in file.readAsLinesSync()) {
      if (line.trim().isEmpty) continue;
      try {
        final decoded = jsonDecode(line);
        if (decoded is Map<String, Object?>) {
          final item = CrashRecord.fromJson(decoded);
          if (item != null) out.add(item);
        }
      } catch (_) {}
    }
    return out;
  }

  /// 读取并清除上次崩溃标记。
  static CrashRecord? consumePendingCrash() {
    final file = File(flagFile);
    if (!file.existsSync()) return null;
    try {
      final decoded = jsonDecode(file.readAsStringSync());
      clearPendingCrash();
      if (decoded is Map<String, Object?>) {
        return CrashRecord.fromJson(decoded);
      }
    } catch (_) {}
    return null;
  }

  static bool hasPendingCrash() {
    try {
      return File(flagFile).existsSync();
    } catch (_) {
      return false;
    }
  }

  /// 崩溃标记文件的写入时间；无标记返回 null。
  ///
  /// 供更新回滚判断使用：只有发生在安装之后的崩溃才该触发回滚，
  /// 普通 UI 错误（layout overflow 等）不应撤销已装好的更新。
  static DateTime? pendingCrashTime() {
    try {
      final file = File(flagFile);
      if (!file.existsSync()) return null;
      return file.statSync().modified.toUtc();
    } catch (_) {
      return null;
    }
  }

  static void clearPendingCrash() {
    try {
      final file = File(flagFile);
      if (file.existsSync()) file.deleteSync();
    } catch (_) {}
  }

  /// 脱敏：路径、凭据样式字段、Basic Auth。
  static String redact(String input) {
    var s = input;
    final home = Platform.environment['HOME'];
    if (home != null && home.isNotEmpty) {
      s = s.replaceAll(home, '~');
    }
    final data = AppPaths.dataDir();
    if (data.isNotEmpty) s = s.replaceAll(data, '<data>');
    final configuredTemp = Platform.environment['TMPDIR'];
    final tempRoots = <String>{
      if (configuredTemp != null && configuredTemp.isNotEmpty) configuredTemp,
      Directory.systemTemp.path,
    };
    for (final root in tempRoots) {
      if (root.length > 1) s = s.replaceAll(root, '<tmp>');
    }
    s = s.replaceAllMapped(
      RegExp(r'(pass(word)?|passwd|secret|token|apikey|api_key)\s*[:=]\s*\S+',
          caseSensitive: false),
      (m) => '${m.group(1)}=***',
    );
    s = s.replaceAllMapped(
      RegExp(r'Basic\s+[A-Za-z0-9+/=]{8,}', caseSensitive: false),
      (m) => 'Basic ***',
    );
    return s;
  }
}
