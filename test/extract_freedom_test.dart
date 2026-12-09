import 'dart:io';

import 'package:archive7/engine/archive_engine.dart';
import 'package:archive7/engine/process_archive_engine.dart';
import 'package:archive7/ui/wizard/wizard_blocks.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final engine = ProcessArchiveEngine();

  group('单根结构识别', () {
    const e = ArchiveEntry.new;
    test('单一根目录（含目录条目）返回根名', () {
      expect(
        A7WizardBlocks.singleRootOf([
          e(path: 'Pass', name: 'Pass', isDirectory: true),
          e(path: 'Pass/a.txt', name: 'a.txt'),
          e(path: 'Pass/sub/b.txt', name: 'b.txt'),
        ]),
        'Pass',
      );
    });
    test('顶层散文件判平铺', () {
      expect(
        A7WizardBlocks.singleRootOf([
          e(path: 'a.txt', name: 'a.txt'),
          e(path: 'Pass/b.txt', name: 'b.txt'),
        ]),
        isNull,
      );
    });
    test('多根判平铺', () {
      expect(
        A7WizardBlocks.singleRootOf([
          e(path: 'A/x', name: 'x'),
          e(path: 'B/y', name: 'y'),
        ]),
        isNull,
      );
    });
    test('空列表返回 null', () {
      expect(A7WizardBlocks.singleRootOf([]), isNull);
    });
  });

  group('保留两者冲突策略（真实 7-Zip）', () {
    Future<(Directory, String)> fixture() async {
      final tmp = await Directory.systemTemp.createTemp('a7_freedom_');
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });
      final src = File('${tmp.path}/a.txt')..writeAsStringSync('FROM-ARCHIVE');
      final archive = '${tmp.path}/f.7z';
      final created = await engine.create(
        inputs: [src.path],
        outputPath: archive,
        format: '7z',
        level: 1,
      );
      expect(created.success, isTrue);
      final out = Directory('${tmp.path}/out')..createSync();
      File('${out.path}/a.txt').writeAsStringSync('ON-DISK-OLD');
      return (tmp, archive);
    }

    test('renameExtracted：旧文件不动，解出文件改名保留', () async {
      if (!await engine.isAvailable()) return;
      final (tmp, archive) = await fixture();
      final r = await engine.extract(
        archivePath: archive,
        outputDir: '${tmp.path}/out',
        createSubFolder: false,
        overwrite: OverwritePolicy.renameExtracted,
      );
      expect(r.success, isTrue, reason: r.message);
      final out = Directory('${tmp.path}/out');
      final files = out.listSync().whereType<File>().toList();
      expect(files.length, 2);
      expect(File('${out.path}/a.txt').readAsStringSync(), 'ON-DISK-OLD');
      expect(files.any((f) => f.readAsStringSync() == 'FROM-ARCHIVE'), isTrue);
    });

    test('renameExisting：解出文件占原名，旧文件改名保留', () async {
      if (!await engine.isAvailable()) return;
      final (tmp, archive) = await fixture();
      final r = await engine.extract(
        archivePath: archive,
        outputDir: '${tmp.path}/out',
        createSubFolder: false,
        overwrite: OverwritePolicy.renameExisting,
      );
      expect(r.success, isTrue, reason: r.message);
      final out = Directory('${tmp.path}/out');
      final files = out.listSync().whereType<File>().toList();
      expect(files.length, 2);
      expect(File('${out.path}/a.txt').readAsStringSync(), 'FROM-ARCHIVE');
      expect(files.any((f) => f.readAsStringSync() == 'ON-DISK-OLD'), isTrue);
    });
  });

  test('加密归档冲突预检必须带密码才能发现冲突', () async {
    if (!await engine.isAvailable()) return;
    final tmp = await Directory.systemTemp.createTemp('a7_enc_conflict_');
    addTearDown(() {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });
    final src = File('${tmp.path}/a.txt')..writeAsStringSync('secret');
    final archive = '${tmp.path}/e.7z';
    final created = await engine.create(
      inputs: [src.path],
      outputPath: archive,
      format: '7z',
      level: 1,
      password: 'pw123',
      encryptContent: true,
      encryptNames: true,
    );
    expect(created.success, isTrue, reason: created.message);
    final out = Directory('${tmp.path}/out')..createSync();
    File('${out.path}/a.txt').writeAsStringSync('old');

    // 引擎层无密码预读加密文件名归档应抛明确后端异常（服务层会兜底为空）。
    await expectLater(
      engine.extractConflicts(
        archivePath: archive,
        outputDir: out.path,
        createSubFolder: false,
      ),
      throwsA(isA<ArchiveBackendException>()),
    );
    final withPw = await engine.extractConflicts(
      archivePath: archive,
      outputDir: out.path,
      createSubFolder: false,
      password: 'pw123',
    );
    expect(withPw, contains('a.txt'));
  }, timeout: const Timeout(Duration(minutes: 2)));
}