import 'dart:io';
import 'dart:math';

import 'package:archive7/core/state/app_state.dart';
import 'package:archive7/core/trash/recycle_scanner.dart';
import 'package:archive7/engine/archive_service.dart';
import 'package:archive7/engine/process_archive_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  group('修复语义', () {
    final engine = ProcessArchiveEngine();

    test('结构完整的归档明确返回无需修复', () async {
      if (!await engine.isAvailable()) return;
      final tmp = await Directory.systemTemp.createTemp('a7_repair_ok_');
      addTearDown(() => _deleteDirectory(tmp));
      final source = File('${tmp.path}/a.txt')..writeAsStringSync('ok');
      final archive = '${tmp.path}/a.7z';
      expect(
        (await engine.create(
          inputs: [source.path],
          outputPath: archive,
          format: '7z',
        ))
            .success,
        isTrue,
      );

      final result = await engine.repair(
        archivePath: archive,
        outputDir: '${tmp.path}/recovered',
      );
      expect(result.success, isTrue);
      expect(result.recoveredFiles, 0);
      expect(result.partial, isFalse);
      expect(result.message, contains('无需修复'));
    });

    test('损坏归档只报告实际恢复的可读文件', () async {
      if (!await engine.isAvailable()) return;
      final tmp = await Directory.systemTemp.createTemp('a7_repair_bad_');
      addTearDown(() => _deleteDirectory(tmp));
      final src = Directory('${tmp.path}/src')..createSync();
      final random = Random(7);
      for (final name in ['a.bin', 'b.bin']) {
        await File('${src.path}/$name').writeAsBytes(
          List<int>.generate(512 * 1024, (_) => random.nextInt(256)),
        );
      }
      final archive = '${tmp.path}/damaged.7z';
      expect(
        (await engine.create(
          inputs: [src.path],
          outputPath: archive,
          format: '7z',
          level: 1,
        ))
            .success,
        isTrue,
      );

      final raf = await File(archive).open(mode: FileMode.append);
      final length = await raf.length();
      await raf.setPosition(length ~/ 2);
      await raf.writeFrom(List<int>.filled(2048, 0));
      await raf.close();

      final result = await engine.repair(
        archivePath: archive,
        outputDir: '${tmp.path}/recovered',
      );
      if (result.success) {
        expect(result.partial, isTrue);
        expect(result.recoveredFiles, greaterThan(0));
        expect(result.repairedArchivePath, isNotNull);
        expect(File(result.repairedArchivePath!).existsSync(), isTrue);
        expect(result.message, contains('已重建新归档'));
      } else {
        expect(result.message, isNotEmpty);
      }
    });
  });

  group('回收建议准确性', () {
    test('多个重复组全部计入并返回精确字节数', () async {
      final tmp = await Directory.systemTemp.createTemp('a7_scan_');
      addTearDown(() => _deleteDirectory(tmp));
      await File('${tmp.path}/a1.dat').writeAsBytes(List.filled(1000, 1));
      await File('${tmp.path}/a2.dat').writeAsBytes(List.filled(1000, 1));
      await File('${tmp.path}/b1.dat').writeAsBytes(List.filled(2000, 2));
      await File('${tmp.path}/b2.dat').writeAsBytes(List.filled(2000, 2));
      await File('${tmp.path}/cache.tmp').writeAsBytes(List.filled(123, 3));

      final suggestions = await RecycleScanner.scan(tmp.path, maxDepth: 1);
      final duplicates = suggestions.singleWhere((s) => s.kind == 'duplicate');
      final temporary = suggestions.singleWhere((s) => s.kind == 'temp');
      expect(duplicates.paths, hasLength(2));
      expect(duplicates.gainBytes, 3000);
      expect(temporary.gainBytes, 123);
    });
  });

  group('数据画像使用真实归档内容', () {
    test('画像聚合归档内部条目而不是当前目录普通文件', () async {
      final engine = ProcessArchiveEngine();
      if (!await engine.isAvailable()) return;
      final tmp = await Directory.systemTemp.createTemp('a7_insights_');
      addTearDown(() => _deleteDirectory(tmp));
      final src = Directory('${tmp.path}/src')..createSync();
      await File('${src.path}/inside.txt').writeAsString('inside');
      final archive = '${tmp.path}/insight.7z';
      expect(
        (await engine.create(
          inputs: [src.path],
          outputPath: archive,
          format: '7z',
        ))
            .success,
        isTrue,
      );

      final st = AppState(
        service: ArchiveService(engine: engine),
      );
      addTearDown(st.dispose);
      st.currentDir = tmp.path;
      await st.refreshArchiveInsights();

      expect(st.archiveInsightEntries, isNotEmpty);
      expect(
        st.archiveInsightEntries.any((e) => e.name == 'inside.txt'),
        isTrue,
      );
      expect(
        st.archiveInsightEntries.any(
            (e) => p.equals(e.path.split('::').first, p.normalize(archive))),
        isTrue,
      );
    });
  });

  group('可创建格式过滤', () {
    test('只读格式不会出现在创建列表，7z/zip 可用', () async {
      final engine = ProcessArchiveEngine();
      if (!await engine.isAvailable()) return;
      final create = await engine.supportedCreateFormats();
      expect(create, containsAll(<String>['7z', 'zip']));
      expect(create, isNot(contains('rar')));
      expect(create, isNot(contains('apfs')));
    });
  });
}

Future<void> _deleteDirectory(Directory directory) async {
  for (var attempt = 0;; attempt++) {
    try {
      if (await directory.exists()) await directory.delete(recursive: true);
      return;
    } on FileSystemException catch (error) {
      if (!Platform.isWindows ||
          error.osError?.errorCode != 32 ||
          attempt >= 39) {
        rethrow;
      }
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
  }
}
