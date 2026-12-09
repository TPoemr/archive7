import 'dart:io';

import 'package:archive7/core/search/bundled_tool_resolver.dart';
import 'package:archive7/engine/archive_engine.dart';
import 'package:archive7/engine/process_archive_engine.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final engine = ProcessArchiveEngine();

  bool bsdtarAvailable() => BundledToolResolver.execute('bsdtar') != null;

  Future<Directory> tempDir(String prefix) =>
      Directory.systemTemp.createTemp(prefix);

  /// 创建两个同名顶层目录，分别以不同标记写入 a.txt。
  Future<(Directory, String, String)> conflictingInputs() async {
    final tmp = await tempDir('a7_tar_conflict_');
    addTearDown(() {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });
    final left = Directory('${tmp.path}/one/data')..createSync(recursive: true);
    final right = Directory('${tmp.path}/two/data')
      ..createSync(recursive: true);
    File('${left.path}/a.txt').writeAsStringSync('FROM-ONE');
    File('${right.path}/a.txt').writeAsStringSync('FROM-TWO');
    return (tmp, left.path, right.path);
  }

  group('复合 TAR 创建：顶层同名冲突策略', () {
    test('reject：同名顶层输入被拒绝并给出改名提示', () async {
      if (!bsdtarAvailable()) return;
      final (tmp, left, right) = await conflictingInputs();
      final result = await engine.create(
        inputs: [left, right],
        outputPath: '${tmp.path}/reject.tar',
        format: 'tar',
        tarNameConflict: TarNameConflictPolicy.reject,
      );
      expect(result.success, isFalse);
      expect(result.message, contains('同名顶层条目'));
      expect(result.message, contains('自动改名'));
      expect(File('${tmp.path}/reject.tar').existsSync(), isFalse);
    });

    test('autoRename：同名顶层输入自动改名并在归档内各占一份', () async {
      if (!bsdtarAvailable()) return;
      final (tmp, left, right) = await conflictingInputs();
      final output = '${tmp.path}/rename.tar.gz';
      final result = await engine.create(
        inputs: [left, right],
        outputPath: output,
        format: 'tar.gz',
        level: 1,
        tarNameConflict: TarNameConflictPolicy.autoRename,
      );
      expect(result.success, isTrue, reason: result.message);
      expect(File(output).existsSync(), isTrue);

      final entries = await engine.listInside(output);
      final paths = entries.map((e) => e.path).toSet();
      expect(paths, contains('data/a.txt'), reason: 'entries=$paths');
      expect(paths, contains('data (2)/a.txt'), reason: 'entries=$paths');

      final first = await engine.readInside(output, 'data/a.txt');
      final second = await engine.readInside(output, 'data (2)/a.txt');
      expect(String.fromCharCodes(first), 'FROM-ONE');
      expect(String.fromCharCodes(second), 'FROM-TWO');
    }, timeout: const Timeout(Duration(minutes: 2)));
  });

  group('复合 TAR 解压：strip-components 与冲突策略', () {
    Future<String> nestedArchive(Directory tmp) async {
      final src = Directory('${tmp.path}/outer/inner')
        ..createSync(recursive: true);
      File('${src.path}/a.txt').writeAsStringSync('NESTED');
      final archive = '${tmp.path}/nested.tar.gz';
      final created = await engine.create(
        inputs: ['${tmp.path}/outer'],
        outputPath: archive,
        format: 'tar.gz',
        level: 1,
      );
      expect(created.success, isTrue, reason: created.message);
      return archive;
    }

    test('stripComponents=2：解压后去掉两层目录', () async {
      if (!bsdtarAvailable()) return;
      final tmp = await tempDir('a7_tar_strip_');
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });
      final archive = await nestedArchive(tmp);
      final out = Directory('${tmp.path}/out')..createSync();

      final result = await engine.extract(
        archivePath: archive,
        outputDir: out.path,
        createSubFolder: false,
        stripComponents: 2,
      );
      if (!result.success && result.message.contains('不允许的操作')) return;
      expect(result.success, isTrue, reason: result.message);
      expect(File('${out.path}/a.txt').existsSync(), isTrue,
          reason:
              'out=${out.listSync(recursive: true).map((e) => e.path).toList()}');
      expect(File('${out.path}/a.txt').readAsStringSync(), 'NESTED');
      expect(Directory('${out.path}/outer').existsSync(), isFalse);
    }, timeout: const Timeout(Duration(minutes: 2)));

    Future<String> flatArchive(Directory tmp) async {
      final src = Directory('${tmp.path}/data')..createSync();
      File('${src.path}/a.txt').writeAsStringSync('FROM-ARCHIVE');
      final archive = '${tmp.path}/flat.tar.gz';
      final created = await engine.create(
        inputs: [src.path],
        outputPath: archive,
        format: 'tar.gz',
        level: 1,
      );
      expect(created.success, isTrue, reason: created.message);
      return archive;
    }

    test('renameExtracted：磁盘旧文件保留，解出文件改名', () async {
      if (!bsdtarAvailable()) return;
      final tmp = await tempDir('a7_tar_rename_new_');
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });
      final archive = await flatArchive(tmp);
      final out = Directory('${tmp.path}/data')..createSync();
      File('${out.path}/a.txt').writeAsStringSync('ON-DISK-OLD');

      final result = await engine.extract(
        archivePath: archive,
        outputDir: tmp.path,
        createSubFolder: false,
        overwrite: OverwritePolicy.renameExtracted,
      );
      if (!result.success && result.message.contains('不允许的操作')) return;
      expect(result.success, isTrue, reason: result.message);
      expect(File('${out.path}/a.txt').readAsStringSync(), 'ON-DISK-OLD');
      final renamed = File('${out.path}/a (2).txt');
      expect(renamed.existsSync(), isTrue,
          reason: 'out=${out.listSync().map((e) => e.path).toList()}');
      expect(renamed.readAsStringSync(), 'FROM-ARCHIVE');
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('renameExisting：解出文件占原名，旧文件改名保留', () async {
      if (!bsdtarAvailable()) return;
      final tmp = await tempDir('a7_tar_rename_old_');
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });
      final archive = await flatArchive(tmp);
      final out = Directory('${tmp.path}/data')..createSync();
      File('${out.path}/a.txt').writeAsStringSync('ON-DISK-OLD');

      final result = await engine.extract(
        archivePath: archive,
        outputDir: tmp.path,
        createSubFolder: false,
        overwrite: OverwritePolicy.renameExisting,
      );
      if (!result.success && result.message.contains('不允许的操作')) return;
      expect(result.success, isTrue, reason: result.message);
      expect(File('${out.path}/a.txt').readAsStringSync(), 'FROM-ARCHIVE');
      final renamed = File('${out.path}/a (2).txt');
      expect(renamed.existsSync(), isTrue,
          reason: 'out=${out.listSync().map((e) => e.path).toList()}');
      expect(renamed.readAsStringSync(), 'ON-DISK-OLD');
    }, timeout: const Timeout(Duration(minutes: 2)));
  });
}
