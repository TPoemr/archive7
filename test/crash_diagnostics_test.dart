import 'dart:convert';
import 'dart:io';

import 'package:archive7/core/diagnostics/crash_reporter.dart';
import 'package:archive7/core/diagnostics/diagnostic_bundle.dart';
import 'package:archive7/core/search/bundled_tool_resolver.dart';
import 'package:archive7/core/state/app_paths.dart';
import 'package:flutter_test/flutter_test.dart';

/// 崩溃报告落盘、脱敏与诊断包导出测试。
void main() {
  late Directory tmp;
  late String? previousOverride;

  setUp(() async {
    previousOverride = AppPaths.overrideDataDir;
    tmp = await Directory.systemTemp.createTemp('a7_diag_test_');
    AppPaths.overrideDataDir = tmp.path;
  });

  tearDown(() async {
    AppPaths.overrideDataDir = previousOverride;
    if (tmp.existsSync()) await tmp.delete(recursive: true);
  });

  test('异常记录落盘并脱敏路径与凭据', () {
    const secret = 'Sup3rSecret123';
    CrashReporter.record(
      source: 'test',
      error: 'password=$secret at ${tmp.path}/archive.zip',
      stack: 'Stack: token=abcd1234 path=${tmp.path}/secret.txt',
    );

    final raw = File(CrashReporter.logFile).readAsStringSync();
    expect(raw, isNot(contains(secret)));
    expect(raw, isNot(contains(tmp.path)));
    expect(raw, isNot(contains('abcd1234')));
    expect(raw, contains('password=***'));
    expect(CrashReporter.readAll(), hasLength(1));
    expect(CrashReporter.hasPendingCrash(), isTrue);
    final pending = CrashReporter.consumePendingCrash();
    expect(pending, isNotNull);
    expect(pending!.source, 'test');
    expect(CrashReporter.hasPendingCrash(), isFalse);
  });

  test('环形缓冲只保留最近 20 条', () {
    for (var i = 0; i < 25; i++) {
      CrashReporter.record(source: 'test', error: 'e$i');
    }
    expect(CrashReporter.readAll(), hasLength(20));
    expect(CrashReporter.readAll().last.error, 'e24');
  });

  test('诊断包包含必要文件且设置脱敏', () async {
    final bsdtar = BundledToolResolver.execute('bsdtar');
    if (bsdtar == null) {
      markTestSkipped('bsdtar is unavailable');
      return;
    }
    AppPaths.writeSettings({
      'a7.password': 'Sup3rSecret123',
      'a7.displayName': '工作台',
    });
    CrashReporter.record(source: 'test', error: 'boom');
    final target = '${tmp.path}/diag.tar.gz';
    final bundle = await DiagnosticBundle.build(outputPath: target);
    expect(bundle.existsSync(), isTrue);
    expect(bundle.lengthSync(), greaterThan(0));

    final listing = await Process.run(bsdtar, ['-tzf', target]);
    expect(listing.exitCode, 0, reason: listing.stderr.toString());
    for (final name in [
      'crashes.jsonl',
      'settings-redacted.json',
      'environment.txt',
      'README.txt',
    ]) {
      expect('${listing.stdout}', contains(name));
    }

    final out = Directory('${tmp.path}/unpack')..createSync(recursive: true);
    final extract = await Process.run(bsdtar, [
      '-xmzf', // 沙箱禁止还原文件时间
      target,
      '-C',
      out.path,
    ]);
    expect(extract.exitCode, 0, reason: extract.stderr.toString());
    final settingsText =
        File('${out.path}/settings-redacted.json').readAsStringSync();
    expect(settingsText, isNot(contains('Sup3rSecret123')));
    expect(jsonDecode(settingsText)['a7.displayName'], '工作台');
  });
}
