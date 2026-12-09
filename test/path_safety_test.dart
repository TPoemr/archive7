import 'dart:io';

import 'package:archive7/core/files/file_operations.dart';
import 'package:archive7/engine/archive_engine.dart';
import 'package:archive7/engine/process_archive_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  group('archive staging path safety', () {
    late Directory tmp;
    late Directory root;

    setUp(() {
      tmp = Directory.systemTemp.createTempSync('a7_path_safety_');
      root = Directory(p.join(tmp.path, 'stage'))..createSync();
    });

    tearDown(() {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });

    test('accepts normalized relative paths under the staging root', () {
      final resolved = ProcessArchiveEngine.resolveStagingPath(
        root.path,
        r'folder\sub\file.txt',
      );
      expect(p.equals(resolved, p.join(root.path, 'folder', 'sub', 'file.txt')),
          isTrue);
    });

    test('rejects traversal, absolute, drive, UNC and invalid Windows names',
        () {
      final invalid = <String>[
        '',
        '.',
        '..',
        '../../victim',
        r'..\..\victim',
        'folder/./file.txt',
        r'folder\..\file.txt',
        '/absolute/victim.txt',
        r'\absolute\victim.txt',
        r'C:\outside\victim.txt',
        'C:outside/victim.txt',
        r'\\server\share\victim.txt',
        '//server/share/victim.txt',
        'bad\u0000name.txt',
        'CON',
        'nul.txt',
        'NUL .txt',
        r'LPT1\file.txt',
        'COM¹.txt',
        'trailing.',
        'trailing ',
        'folder//file.txt',
      ];
      for (final entry in invalid) {
        expect(
          () => ProcessArchiveEngine.resolveStagingPath(root.path, entry),
          throwsA(isA<FileSystemException>()),
          reason: 'should reject $entry',
        );
      }
    });

    test('sibling-prefix escape is rejected without touching the victim', () {
      final sibling = Directory(p.join(tmp.path, 'stage-escape'))..createSync();
      final victim = File(p.join(sibling.path, 'victim.txt'))
        ..writeAsStringSync('keep');
      expect(
        () => ProcessArchiveEngine.resolveStagingPath(
          root.path,
          '../stage-escape/victim.txt',
        ),
        throwsA(isA<FileSystemException>()),
      );
      expect(victim.readAsStringSync(), 'keep');
    });

    test('existing parent symlinks cannot escape the canonical root', () async {
      final outside = Directory(p.join(tmp.path, 'outside'))..createSync();
      final victim = File(p.join(outside.path, 'victim.txt'))
        ..writeAsStringSync('keep');
      try {
        await Link(p.join(root.path, 'escape')).create(outside.path);
      } on FileSystemException {
        markTestSkipped('symlink creation is not permitted');
        return;
      }
      expect(
        () => ProcessArchiveEngine.resolveStagingPath(
          root.path,
          'escape/victim.txt',
        ),
        throwsA(isA<FileSystemException>()),
      );
      expect(victim.readAsStringSync(), 'keep');
    });

    test('filesystem edits reject unsafe paths before deleting or renaming',
        () async {
      final staging = Directory(p.join(tmp.path, 'edit', 'root'))
        ..createSync(recursive: true);
      final inside = File(p.join(staging.path, 'inside.txt'))
        ..writeAsStringSync('inside');
      final deleteMe = File(p.join(staging.path, 'delete-me.txt'))
        ..writeAsStringSync('delete');
      final victim = File(p.join(tmp.path, 'victim.txt'))
        ..writeAsStringSync('outside');
      final sibling = Directory(p.join(tmp.path, 'edit', 'stage-escape'))
        ..createSync();
      final siblingVictim = File(p.join(sibling.path, 'victim.txt'))
        ..writeAsStringSync('sibling outside');
      const archive = 'unused.cab';
      final requests = <ArchiveEditRequest>[
        const ArchiveEditRequest(
          archivePath: archive,
          outputPath: '',
          deleteEntries: ['../../victim.txt'],
        ),
        const ArchiveEditRequest(
          archivePath: archive,
          outputPath: '',
          deleteEntries: ['../stage-escape/victim.txt'],
        ),
        const ArchiveEditRequest(
          archivePath: archive,
          outputPath: '',
          renames: {'../../victim.txt': 'inside.txt'},
        ),
        const ArchiveEditRequest(
          archivePath: archive,
          outputPath: '',
          deleteEntries: ['delete-me.txt'],
          renames: {'inside.txt': '../../victim.txt'},
        ),
        ArchiveEditRequest(
          archivePath: archive,
          outputPath: '',
          deleteEntries: [victim.path],
        ),
        const ArchiveEditRequest(
          archivePath: archive,
          outputPath: '',
          renames: {
            'inside.txt': r'\\server.invalid\share\victim.txt',
          },
        ),
      ];
      for (final request in requests) {
        final result =
            await ProcessArchiveEngine.applyFilesystemEditsForTesting(
          request,
          staging.path,
        );
        expect(result, isNotNull);
        expect(result!.success, isFalse, reason: result.message);
        expect(result.message, contains('路径不安全'));
        expect(victim.readAsStringSync(), 'outside');
        expect(siblingVictim.readAsStringSync(), 'sibling outside');
        expect(inside.readAsStringSync(), 'inside');
        expect(deleteMe.readAsStringSync(), 'delete');
      }
    });

    test('filesystem edits still apply valid normalized deletes and renames',
        () async {
      final inside = File(p.join(root.path, 'inside.txt'))
        ..writeAsStringSync('inside');
      final deleteMe = File(p.join(root.path, 'delete-me.txt'))
        ..writeAsStringSync('delete');
      final result = await ProcessArchiveEngine.applyFilesystemEditsForTesting(
        const ArchiveEditRequest(
          archivePath: 'unused.cab',
          outputPath: '',
          deleteEntries: ['delete-me.txt'],
          renames: {'inside.txt': r'moved\nested\renamed.txt'},
        ),
        root.path,
      );
      expect(result, isNull);
      expect(deleteMe.existsSync(), isFalse);
      expect(inside.existsSync(), isFalse);
      expect(
        File(p.join(root.path, 'moved', 'nested', 'renamed.txt'))
            .readAsStringSync(),
        'inside',
      );
    });
  });

  group('archiveStemOf', () {
    test('uses a safe fixed stem for empty, dot and reserved names', () {
      for (final name in <String>[
        '',
        '.',
        '..',
        '...',
        '...7z',
        '.7z',
        '..7z',
        '   .7z',
        ' . . .7z',
        'CON',
        'con.7z',
        'NUL.txt.7z',
        'NUL .txt.7z',
        'lpt9.tar.gz',
        'COM¹.zip',
        r'C:\',
        r'\\server\share\',
      ]) {
        expect(archiveStemOf(name), 'extracted', reason: name);
      }
    });

    test('keeps ordinary and compound archive stems', () {
      expect(archiveStemOf(r'C:\data\photo.tar.gz'), 'photo');
      expect(archiveStemOf('backup.7z.001'), 'backup');
      expect(archiveStemOf('movie.part1'), 'movie');
    });

    test('default extraction of ...7z stays below outputDir', () async {
      final engine = ProcessArchiveEngine();
      if (!await engine.isAvailable()) return;
      final tmp = Directory.systemTemp.createTempSync('a7_stem_extract_');
      try {
        final source = File(p.join(tmp.path, 'victim.txt'))
          ..writeAsStringSync('from archive');
        final archive = p.join(tmp.path, '...7z');
        final created = await engine.create(
          inputs: [source.path],
          outputPath: archive,
          format: '7z',
        );
        expect(created.success, isTrue, reason: created.message);

        final outputDir = p.join(tmp.path, 'out');
        final outside = File(p.join(tmp.path, 'victim.txt'))
          ..writeAsStringSync('keep outside');
        final result = await engine.extract(
          archivePath: archive,
          outputDir: outputDir,
          overwrite: OverwritePolicy.overwriteAll,
        );
        expect(result.success, isTrue, reason: result.message);
        expect(
          File(p.join(outputDir, 'extracted', 'victim.txt')).readAsStringSync(),
          'from archive',
        );
        expect(outside.readAsStringSync(), 'keep outside');
      } finally {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      }
    });
  });

  group('FileOperations path and overwrite safety', () {
    late Directory tmp;

    setUp(() {
      tmp = Directory.systemTemp.createTempSync('a7_file_ops_safety_');
    });

    tearDown(() {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });

    test('Windows trailing separators preserve the source basename', () {
      expect(
        p.windows.equals(
          FileOperations.destinationFor(r'C:\src\', r'D:\dest\'),
          r'D:\dest\src',
        ),
        isTrue,
      );
      expect(
        p.windows.equals(
          FileOperations.destinationFor(
            r'\\server\share\src\\',
            r'D:\dest\',
          ),
          r'D:\dest\src',
        ),
        isTrue,
      );
      final uncTarget =
          FileOperations.destinationFor(r'C:\src\', r'\\server\share\dest\');
      expect(
        p.windows.equals(
          p.windows.normalize(uncTarget),
          p.windows.normalize(r'\\server\share\dest\src'),
        ),
        isTrue,
        reason: uncTarget,
      );
    });

    test('empty basenames and drive or UNC roots are rejected', () {
      for (final source in <String>[
        '',
        '/',
        r'C:\',
        'C:/',
        r'\\server\share',
        r'\\server\share\',
      ]) {
        expect(
          () => FileOperations.destinationFor(source, tmp.path),
          throwsA(isA<FormatException>()),
          reason: source,
        );
      }
    });

    test('copy and move refuse filesystem roots as destination sources',
        () async {
      final marker = File(p.join(tmp.path, 'marker.txt'))
        ..writeAsStringSync('keep');
      await expectLater(
        FileOperations.copy(
          p.rootPrefix(tmp.path),
          tmp.path,
          conflictPolicy: FileConflictPolicy.overwrite,
        ),
        throwsA(isA<FormatException>()),
      );
      await expectLater(
        FileOperations.move(
          p.rootPrefix(tmp.path),
          tmp.path,
          conflictPolicy: FileConflictPolicy.overwrite,
        ),
        throwsA(isA<FormatException>()),
      );
      expect(marker.readAsStringSync(), 'keep');
      expect(Directory(tmp.path).existsSync(), isTrue);
    });

    test('a trailing-separator source cannot erase destinationDir', () async {
      final destination = Directory(p.join(tmp.path, 'destination'))
        ..createSync();
      final marker = File(p.join(destination.path, 'marker.txt'))
        ..writeAsStringSync('keep');
      final sourceWithTrailingSeparator =
          '${destination.path}${Platform.pathSeparator}';
      for (final operation in <Future<void> Function()>[
        () => FileOperations.copy(
              sourceWithTrailingSeparator,
              destination.path,
              conflictPolicy: FileConflictPolicy.overwrite,
            ),
        () => FileOperations.move(
              sourceWithTrailingSeparator,
              destination.path,
              conflictPolicy: FileConflictPolicy.overwrite,
            ),
      ]) {
        await expectLater(operation(), throwsA(isA<FileSystemException>()));
        expect(marker.readAsStringSync(), 'keep');
        expect(Directory(destination.path).existsSync(), isTrue);
      }
    });

    test('invalid overwrite sources never delete existing destinations',
        () async {
      final destination = Directory(p.join(tmp.path, 'destination'))
        ..createSync();
      final target = File(p.join(destination.path, 'same.txt'))
        ..writeAsStringSync('old');
      final missing = p.join(tmp.path, 'missing', 'same.txt');
      for (final operation in <Future<void> Function()>[
        () => FileOperations.copy(
              missing,
              destination.path,
              conflictPolicy: FileConflictPolicy.overwrite,
            ),
        () => FileOperations.move(
              missing,
              destination.path,
              conflictPolicy: FileConflictPolicy.overwrite,
            ),
      ]) {
        await expectLater(operation(), throwsA(isA<FileSystemException>()));
        expect(target.readAsStringSync(), 'old');
      }
    });

    test('self-child copy and move are rejected before overwrite deletion',
        () async {
      final source = Directory(p.join(tmp.path, 'source'))..createSync();
      final child = Directory(p.join(source.path, 'child'))..createSync();
      final target = Directory(p.join(child.path, 'source'))..createSync();
      final marker = File(p.join(target.path, 'marker.txt'))
        ..writeAsStringSync('keep');
      for (final operation in <Future<void> Function()>[
        () => FileOperations.copy(
              source.path,
              child.path,
              conflictPolicy: FileConflictPolicy.overwrite,
            ),
        () => FileOperations.move(
              source.path,
              child.path,
              conflictPolicy: FileConflictPolicy.overwrite,
            ),
      ]) {
        await expectLater(operation(), throwsA(isA<FileSystemException>()));
        expect(marker.readAsStringSync(), 'keep');
        expect(Directory(source.path).existsSync(), isTrue);
      }
    });

    test('file and directory overwrites replace content and clean staging',
        () async {
      final destination = Directory(p.join(tmp.path, 'destination'))
        ..createSync();
      final sourceFile = File(p.join(tmp.path, 'same.txt'))
        ..writeAsStringSync('new');
      final targetFile = File(p.join(destination.path, 'same.txt'))
        ..writeAsStringSync('old');
      await FileOperations.copy(
        sourceFile.path,
        destination.path,
        conflictPolicy: FileConflictPolicy.overwrite,
      );
      expect(targetFile.readAsStringSync(), 'new');

      final sourceDir = Directory(p.join(tmp.path, 'tree'))..createSync();
      File(p.join(sourceDir.path, 'new.txt')).writeAsStringSync('new tree');
      final targetDir = Directory(p.join(destination.path, 'tree'))
        ..createSync();
      File(p.join(targetDir.path, 'stale.txt')).writeAsStringSync('stale');
      await FileOperations.copy(
        sourceDir.path,
        destination.path,
        conflictPolicy: FileConflictPolicy.overwrite,
      );
      expect(File(p.join(targetDir.path, 'new.txt')).existsSync(), isTrue);
      expect(File(p.join(targetDir.path, 'stale.txt')).existsSync(), isFalse);
      expect(
        destination
            .listSync()
            .where((entry) => p.basename(entry.path).startsWith('.a7-'))
            .isEmpty,
        isTrue,
      );
    });

    test('move overwrite replaces the destination and removes the source',
        () async {
      final destination = Directory(p.join(tmp.path, 'destination'))
        ..createSync();
      final source = File(p.join(tmp.path, 'same.txt'))
        ..writeAsStringSync('new');
      final target = File(p.join(destination.path, 'same.txt'))
        ..writeAsStringSync('old');
      await FileOperations.move(
        source.path,
        destination.path,
        conflictPolicy: FileConflictPolicy.overwrite,
      );
      expect(target.readAsStringSync(), 'new');
      expect(source.existsSync(), isFalse);
    });
  });
}
