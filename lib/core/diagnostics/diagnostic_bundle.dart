import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../search/bundled_tool_resolver.dart';
import '../state/app_paths.dart';
import '../update/version.dart';
import 'crash_reporter.dart';

/// 用户主动导出的诊断包。
///
/// 不自动上传、不含归档正文；配置与日志都经过脱敏。
class DiagnosticBundle {
  const DiagnosticBundle._();

  static Future<File> build({String? outputPath}) async {
    final stamp = DateTime.now().toUtc().microsecondsSinceEpoch.toString();
    final staging = Directory(
      '${AppPaths.ensureDataDir()}/diagnostics/staging-$stamp',
    );
    if (staging.existsSync()) await staging.delete(recursive: true);
    await staging.create(recursive: true);

    // 1) 崩溃日志（写入时已脱敏，这里再过一遍）。
    final crashes = CrashReporter.readAll();
    final crashBuf = StringBuffer();
    for (final item in crashes) {
      crashBuf.writeln(jsonEncode(item.toJson()));
    }
    File('${staging.path}/crashes.jsonl')
        .writeAsStringSync(crashBuf.toString());

    // 原生层（SIGSEGV 等）写出的崩溃标记，Dart 捕获不到。
    final nativeCrash =
        File('${AppPaths.ensureDataDir()}/crashes/native-crash.jsonl');
    if (nativeCrash.existsSync()) {
      final text = CrashReporter.redact(nativeCrash.readAsStringSync());
      File('${staging.path}/native-crashes.jsonl').writeAsStringSync(text);
    }

    // 2) 脱敏设置。
    final settings = AppPaths.readSettings();
    final redacted = <String, Object?>{};
    for (final entry in settings.entries) {
      final key = entry.key.toLowerCase();
      final sensitive = ['pass', 'secret', 'token', 'key', 'credential']
          .any((s) => key.contains(s));
      redacted[entry.key] = sensitive
          ? '***'
          : CrashReporter.redact(entry.value?.toString() ?? '');
    }
    File('${staging.path}/settings-redacted.json').writeAsStringSync(
      const JsonEncoder.withIndent('  ').convert(redacted),
    );

    // 3) 环境信息。
    final env = StringBuffer();
    env.writeln(
        'version=${AppVersion.current} build=${AppVersion.currentBuild}');
    env.writeln('platform=${Platform.operatingSystem}');
    env.writeln('dart=${Platform.version}');
    env.writeln(
        'executable=${CrashReporter.redact(Platform.resolvedExecutable)}');
    try {
      final ldd = await Process.run('ldd', [Platform.resolvedExecutable]);
      env.writeln('ldd_exit=${ldd.exitCode}');
      env.writeln(CrashReporter.redact(ldd.stdout.toString()));
      env.writeln(CrashReporter.redact(ldd.stderr.toString()));
    } catch (e) {
      env.writeln('ldd_error=$e');
    }
    try {
      final probe = await Process.run('7zz', ['i']);
      env.writeln('7zz_exit=${probe.exitCode}');
    } catch (e) {
      env.writeln('7zz_error=$e');
    }
    File('${staging.path}/environment.txt').writeAsStringSync(env.toString());

    // 4) 上次崩溃标记。
    final pending = CrashReporter.consumePendingCrash();
    File('${staging.path}/pending-crash.json').writeAsStringSync(
      pending == null ? 'null\n' : '${jsonEncode(pending.toJson())}\n',
    );

    // 5) README。
    File('${staging.path}/README.txt').writeAsStringSync(
      'ARCHIVE 7 诊断包\n'
      '生成时间：${DateTime.now().toIso8601String()}\n'
      '内容：崩溃日志、脱敏设置、环境信息、上次崩溃标记。\n'
      '本包不含归档正文与密钥，不会自动上传。\n',
    );

    final target = outputPath ??
        p.join(
          AppPaths.ensureDataDir(),
          'diagnostics',
          'archive7-diagnostic-$stamp.tar.gz',
        );
    final parent = Directory(p.dirname(target));
    if (!await parent.exists()) await parent.create(recursive: true);
    final tar = BundledToolResolver.execute('bsdtar');
    if (tar == null) {
      await staging.delete(recursive: true);
      throw StateError('未找到 bsdtar 或 Windows tar.exe');
    }
    final result = await Process.run(tar, [
      '-aczf',
      target,
      '-C',
      staging.path,
      '.',
    ]);
    await staging.delete(recursive: true);
    if (result.exitCode != 0) {
      throw StateError('诊断包生成失败：${result.stderr}');
    }
    return File(target);
  }
}
