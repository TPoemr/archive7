import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:archive7/core/search/bundled_tool_resolver.dart';
import 'package:archive7/engine/archive_engine.dart';
import 'package:archive7/engine/process_archive_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  final engine = ProcessArchiveEngine();

  Future<Directory> tempDir(String prefix) =>
      Directory.systemTemp.createTemp(prefix);

  bool toolsAvailable() =>
      BundledToolResolver.execute('bsdtar') != null &&
      BundledToolResolver.execute('wimlib-imagex') != null;

  group('复合 TAR 与 WIM 创建路由', () {
    test('创建能力列表包含复合 TAR 与 WIM', () async {
      if (!toolsAvailable()) return;
      final formats = await engine.supportedCreateFormats();
      expect(formats, contains('tar.gz'));
      expect(formats, contains('tar.xz'));
      expect(formats, contains('wim'));
    });

    test('TAR、TAR.GZ、WIM 可真实创建、列出并读取成员', () async {
      if (!toolsAvailable()) return;
      final tmp = await tempDir('a7_external_create_');
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });
      final source = Directory('${tmp.path}/src')..createSync();
      File('${source.path}/a.txt').writeAsStringSync('created-$source');

      for (final format in ['tar', 'tar.gz', 'wim']) {
        final output = '${tmp.path}/created.$format';
        final progress = <ArchiveProgressInfo>[];
        final result = await engine.create(
          inputs: [source.path],
          outputPath: output,
          format: format,
          level: 1,
          preservePosixMeta: true,
          memoryLimitMb: 2048,
          threads: 2,
          onProgress: progress.add,
        );
        expect(result.success, isTrue, reason: '$format: ${result.message}');
        expect(File(output).existsSync(), isTrue, reason: format);

        final entries = await engine.listInside(output);
        expect(
          entries.any((entry) => p.equals(entry.path, 'src/a.txt')),
          isTrue,
          reason: '$format entries=${entries.map((e) => e.path).toList()}',
        );
        final bytes = await engine.readInside(output, 'src/a.txt');
        expect(
          String.fromCharCodes(bytes),
          'created-$source',
          reason: format,
        );
        expect(progress, isNotEmpty, reason: '$format 未报告真实进度');
        expect(progress.last.percent, 100, reason: format);
        final verified = await engine.test(output);
        expect(verified.success, isTrue,
            reason: '$format: ${verified.message}');
      }
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('多文件使用各自顶层名称，不把两个目录内容混在一起', () async {
      if (!toolsAvailable()) return;
      final tmp = await tempDir('a7_external_multi_');
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });
      final left = Directory('${tmp.path}/left')..createSync();
      final right = Directory('${tmp.path}/right')..createSync();
      File('${left.path}/a.txt').writeAsStringSync('left');
      File('${right.path}/b.txt').writeAsStringSync('right');

      for (final format in ['tar.gz', 'wim']) {
        final output = '${tmp.path}/multi.$format';
        final result = await engine.create(
          inputs: [left.path, right.path],
          outputPath: output,
          format: format,
          level: 1,
        );
        expect(result.success, isTrue, reason: '$format: ${result.message}');
        final entries = await engine.listInside(output);
        final paths = entries.map((entry) => p.normalize(entry.path)).toSet();
        expect(paths, contains(p.normalize('left/a.txt')));
        expect(paths, contains(p.normalize('right/b.txt')));
      }
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('加密、密码和分卷在 helper 分流前被拒绝', () async {
      if (!toolsAvailable()) return;
      final tmp = await tempDir('a7_external_reject_');
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });
      final source = Directory('${tmp.path}/src')..createSync();
      File('${source.path}/a.txt').writeAsStringSync('secret');

      for (final format in ['tar.gz', 'wim']) {
        final encrypted = await engine.create(
          inputs: [source.path],
          outputPath: '${tmp.path}/encrypted.$format',
          format: format,
          encryptContent: true,
          password: 'pw',
        );
        expect(encrypted.success, isFalse, reason: format);
        expect(encrypted.message, contains('不支持加密'));
        expect(File('${tmp.path}/encrypted.$format').existsSync(), isFalse);

        final passwordOnly = await engine.create(
          inputs: [source.path],
          outputPath: '${tmp.path}/password.$format',
          format: format,
          password: 'pw',
        );
        expect(passwordOnly.success, isFalse, reason: format);
        expect(passwordOnly.message, contains('不支持加密'));

        final volume = await engine.create(
          inputs: [source.path],
          outputPath: '${tmp.path}/volume.$format',
          format: format,
          volumeSize: 1,
        );
        expect(volume.success, isFalse, reason: format);
        expect(volume.message, contains('不支持分卷'));
      }
    });

    test('同名顶层输入被明确拒绝', () async {
      if (!toolsAvailable()) return;
      final tmp = await tempDir('a7_external_duplicate_');
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });
      final a = Directory('${tmp.path}/a')..createSync();
      final b = Directory('${tmp.path}/b')..createSync();
      File('${a.path}/same.txt').writeAsStringSync('a');
      File('${b.path}/same.txt').writeAsStringSync('b');

      final result = await engine.create(
        inputs: ['${a.path}/same.txt', '${b.path}/same.txt'],
        outputPath: '${tmp.path}/duplicate.tar.gz',
        format: 'tar.gz',
      );
      expect(result.success, isFalse);
      expect(result.message, contains('同名顶层条目'));
      expect(File('${tmp.path}/duplicate.tar.gz').existsSync(), isFalse);
    });

    test('已有输出仅在成功后替换，失败时保持原文件不变', () async {
      if (!toolsAvailable()) return;
      final tmp = await tempDir('a7_external_atomic_');
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });
      final source = Directory('${tmp.path}/src')..createSync();
      File('${source.path}/new.txt').writeAsStringSync('new');

      for (final format in ['tar.gz', 'wim']) {
        final output = File('${tmp.path}/existing.$format')
          ..writeAsStringSync('OLD-ARCHIVE-SENTINEL');
        final created = await engine.create(
          inputs: [source.path],
          outputPath: output.path,
          format: format,
          level: 1,
        );
        expect(created.success, isTrue, reason: '$format: ${created.message}');
        expect(output.readAsBytesSync(),
            isNot(equals('OLD-ARCHIVE-SENTINEL'.codeUnits)));

        final sentinel = 'KEEP-ON-FAILURE-$format';
        output.writeAsStringSync(sentinel);
        final a = Directory('${tmp.path}/a-$format')..createSync();
        final b = Directory('${tmp.path}/b-$format')..createSync();
        File('${a.path}/same.txt').writeAsStringSync('a');
        File('${b.path}/same.txt').writeAsStringSync('b');
        final failed = await engine.create(
          inputs: ['${a.path}/same.txt', '${b.path}/same.txt'],
          outputPath: output.path,
          format: format,
        );
        expect(failed.success, isFalse);
        expect(output.readAsStringSync(), sentinel);
        expect(
          tmp
              .listSync()
              .whereType<File>()
              .any((file) => file.path.contains('.a7tmp-')),
          isFalse,
          reason: '$format 失败后残留临时文件',
        );
      }
    });
  });

  group('外部创建工具真实进程控制', () {
    test('TAR.GZ 支持暂停、继续和动态限速', () async {
      if (!toolsAvailable()) return;
      final tmp = await tempDir('a7_tar_control_');
      addTearDown(() async {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });
      final source = File('${tmp.path}/payload.bin');
      await source.writeAsBytes(_randomBytes(32 * 1024 * 1024), flush: true);

      final future = engine.create(
        inputs: [source.path],
        outputPath: '${tmp.path}/control.tar.gz',
        format: 'tar.gz',
        level: 9,
        taskId: 'tar-control',
        speedLimit: 100,
      );
      expect(await _waitForActive(engine, 'tar-control'), isTrue);
      expect(await engine.setTaskSpeedLimit('tar-control', 35), isTrue);
      expect(await engine.pauseTask('tar-control'), isTrue);
      expect(engine.isTaskSuspended('tar-control'), isTrue);
      expect(await engine.resumeTask('tar-control'), isTrue);
      final result = await future.timeout(const Duration(seconds: 30));
      expect(result.success, isTrue, reason: result.message);
    }, timeout: const Timeout(Duration(minutes: 1)));

    test('TAR.GZ 与 WIM 取消会终止真实进程并清理临时输出', () async {
      if (!toolsAvailable()) return;
      for (final format in ['tar.gz', 'wim']) {
        final tmp = await tempDir('a7_cancel_${format.replaceAll('.', '_')}_');
        addTearDown(() {
          if (tmp.existsSync()) tmp.deleteSync(recursive: true);
        });
        final size = format == 'wim' ? 96 * 1024 * 1024 : 24 * 1024 * 1024;
        final source = File('${tmp.path}/payload.bin');
        await source.writeAsBytes(_randomBytes(size), flush: true);
        final output = '${tmp.path}/cancelled.$format';
        final taskId = 'cancel-$format';
        final future = engine.create(
          inputs: [source.path],
          outputPath: output,
          format: format,
          level: 9,
          taskId: taskId,
        );
        expect(await _waitForActive(engine, taskId), isTrue);
        expect(await engine.cancelTask(taskId), isTrue);
        final result = await future.timeout(const Duration(seconds: 30));
        expect(result.success, isFalse, reason: format);
        expect(File(output).existsSync(), isFalse, reason: format);
        expect(
          tmp.listSync().whereType<File>().any(
                (file) => file.path.contains('.a7tmp-'),
              ),
          isFalse,
          reason: '$format 取消后残留临时文件',
        );
      }
    }, timeout: const Timeout(Duration(minutes: 2)));
  });
}

Future<bool> _waitForActive(ProcessArchiveEngine engine, String taskId) async {
  final sw = Stopwatch()..start();
  while (sw.elapsed < const Duration(seconds: 5)) {
    if (engine.isTaskActive(taskId)) return true;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  return engine.isTaskActive(taskId);
}

Uint8List _randomBytes(int size) {
  final random = Random(0xA7C0DE);
  final bytes = Uint8List(size);
  for (var i = 0; i < bytes.length; i++) {
    bytes[i] = random.nextInt(256);
  }
  return bytes;
}
