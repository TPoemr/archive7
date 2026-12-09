import 'dart:io';

import 'package:archive7/core/files/directory_metrics_service.dart';
import 'package:archive7/core/router.dart';
import 'package:archive7/core/state/app_paths.dart';
import 'package:archive7/core/state/app_state.dart';
import 'package:archive7/core/state/preferences_service.dart';
import 'package:archive7/engine/archive_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('真实目录统计', () {
    late Directory tmp;
    late Directory cacheDir;
    String? previousDataDir;

    setUp(() async {
      DirectoryMetricsService.resetMemoryCache();
      tmp = await Directory.systemTemp.createTemp('a7_dir_metrics_');
      cacheDir = await Directory.systemTemp.createTemp('a7_dir_metrics_data_');
      previousDataDir = AppPaths.overrideDataDir;
      AppPaths.overrideDataDir = cacheDir.path;
    });

    tearDown(() {
      DirectoryMetricsService.resetMemoryCache();
      AppPaths.overrideDataDir = previousDataDir;
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      if (cacheDir.existsSync()) cacheDir.deleteSync(recursive: true);
    });

    test('递归文件夹大小、文件数、归档数与已验证收益', () async {
      final alpha = Directory('${tmp.path}/alpha')..createSync();
      final nested = Directory('${alpha.path}/nested')..createSync();
      final beta = Directory('${tmp.path}/beta')..createSync();
      File('${nested.path}/nested.bin').writeAsBytesSync(List.filled(300, 1));
      File('${alpha.path}/a.bin').writeAsBytesSync(List.filled(100, 2));
      File('${beta.path}/b.bin').writeAsBytesSync(List.filled(50, 3));
      File('${tmp.path}/root.bin').writeAsBytesSync(List.filled(10, 4));

      final source = File('${tmp.path}/source.txt')
        ..writeAsStringSync(List.filled(4096, 'archive-content').join());
      final archive = '${tmp.path}/sample.7z';
      final created = await ArchiveService().compress(
        inputs: [source.path],
        outputPath: archive,
        format: '7z',
        level: 1,
      );
      expect(created.success, isTrue, reason: created.message);

      final entries = await ArchiveService().scanDirectory(tmp.path);
      final metrics = await DirectoryMetricsService.scan(tmp.path, entries);
      final archiveBytes = File(archive).lengthSync();
      expect(
        metrics.totalBytes,
        10 + 100 + 300 + 50 + source.lengthSync() + archiveBytes,
      );
      expect(metrics.recursiveFileCount, 6);
      expect(metrics.recursiveFolderCount, 3);
      expect(metrics.archiveCount, 1);
      expect(metrics.archiveBytes, archiveBytes);
      expect(metrics.verifiedArchiveCount, 1);
      expect(metrics.savedBytes, isNotNull);
      expect(metrics.folderStatsComplete, isTrue);
    });

    test('文件夹预览列出最大子项并排序', () async {
      final folder = Directory('${tmp.path}/folder')..createSync();
      File('${folder.path}/large.bin').writeAsBytesSync(List.filled(500, 1));
      File('${folder.path}/small.bin').writeAsBytesSync(List.filled(20, 2));
      final childDir = Directory('${folder.path}/child')..createSync();
      File('${childDir.path}/inside.bin').writeAsBytesSync(List.filled(100, 3));

      final preview = await DirectoryMetricsService.inspectFolder(
        folder.path,
        force: true,
      );
      expect(preview.bytes, 620);
      expect(preview.fileCount, 3);
      expect(preview.folderCount, 1);
      expect(preview.children.first.name, 'large.bin');
      expect(preview.children.map((child) => child.name), contains('child'));
    });

    test('WIM 等格式进入统一归档分类', () async {
      File('${tmp.path}/disk.wim').writeAsBytesSync([1, 2, 3]);
      final entries = await ArchiveService().scanDirectory(tmp.path);
      final wim = entries.singleWhere((entry) => entry.name == 'disk');
      expect(wim.kind, 'archive');
    });

    test('无法读取的归档不伪造 0 压缩收益', () async {
      File('${tmp.path}/broken.zip').writeAsBytesSync([1, 2, 3, 4]);
      final entries = await ArchiveService().scanDirectory(tmp.path);
      final metrics = await DirectoryMetricsService.scan(tmp.path, entries);
      expect(metrics.archiveCount, 1);
      expect(metrics.verifiedArchiveCount, 0);
      expect(metrics.savedBytes, isNull);
      expect(metrics.archiveSavingsComplete, isFalse);
    });

    test('目录快照可跨内存缓存恢复，立即内容变化会使旧快照失效', () async {
      final folder = Directory('${tmp.path}/folder')..createSync();
      File('${folder.path}/a.bin').writeAsBytesSync(List.filled(512, 1));
      final entries = await ArchiveService().scanDirectory(tmp.path);
      final first = await DirectoryMetricsService.scan(tmp.path, entries);
      expect(first.totalBytes, 512);

      DirectoryMetricsService.resetMemoryCache();
      final restored = await DirectoryMetricsService.cached(
        tmp.path,
        entries,
      );
      expect(restored, isNotNull);
      expect(restored!.totalBytes, 512);
      expect(restored.updatedAt.isAfter(DateTime(2000)), isTrue);

      File('${tmp.path}/root-change.bin').writeAsBytesSync(List.filled(32, 2));
      final changedEntries = await ArchiveService().scanDirectory(tmp.path);
      expect(
        await DirectoryMetricsService.cached(tmp.path, changedEntries),
        isNull,
      );
    });

    test('进入子目录再返回不会使未变更的父目录快照失效', () async {
      final child = Directory('${tmp.path}/child')..createSync();
      File('${child.path}/a.bin').writeAsBytesSync(List.filled(64, 1));
      final rootEntries = await ArchiveService().scanDirectory(tmp.path);
      await DirectoryMetricsService.scan(tmp.path, rootEntries);

      final childEntries = await ArchiveService().scanDirectory(child.path);
      await DirectoryMetricsService.scan(child.path, childEntries);

      final backEntries = await ArchiveService().scanDirectory(tmp.path);
      final restored = await DirectoryMetricsService.cached(
        tmp.path,
        backEntries,
      );
      expect(restored, isNotNull);
      expect(restored!.totalBytes, 64);
    });

    test('AppState 后台统计完成后提供目录指标', () async {
      final folder = Directory('${tmp.path}/folder')..createSync();
      File('${folder.path}/a.bin').writeAsBytesSync(List.filled(128, 1));
      final st = AppState(prefs: PreferencesService.memory());
      addTearDown(st.dispose);
      await st.scanRealDirectory(tmp.path);
      final sw = Stopwatch()..start();
      while (sw.elapsed < const Duration(seconds: 10) &&
          st.directoryMetricsLoading) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(st.directoryMetricsLoading, isFalse);
      expect(st.directoryMetrics, isNotNull);
      expect(st.directoryMetrics!.totalBytes, 128);
      expect(st.directoryMetrics!.recursiveFileCount, 1);
      expect(st.directoryMetrics!.recursiveFolderCount, 1);
    });
  });

  group('动态面包屑', () {
    test('Linux 路径逐级生成真实节点', () {
      final parts = breadcrumbPartsFor(
        ViewKey.browse,
        currentDir: '/home/user/Downloads',
      );
      expect(parts.map((part) => part.label).toList(), [
        '本地磁盘',
        'home',
        'user',
        'Downloads',
      ]);
      expect(parts[2].path, '/home/user');
      expect(
        crumbFor(ViewKey.browse, currentDir: '/home'),
        '本地磁盘 / home',
      );
    });
  });
}
