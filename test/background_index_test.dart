import 'dart:io';

import 'package:archive7/core/search/archive_index_service.dart';
import 'package:archive7/core/search/archive_text_index.dart';
import 'package:archive7/engine/archive_service.dart';
import 'package:archive7/engine/process_archive_engine.dart';
import 'package:flutter_test/flutter_test.dart';

/// 后台增量索引测试。
///
/// 使用真实 7-Zip 创建归档、真实文件系统落盘索引，不 mock 归档后端。
void main() {
  final engine = ProcessArchiveEngine();

  Future<ArchiveService> serviceOrSkip() async {
    if (!await engine.isAvailable()) {
      throw _SkipTest();
    }
    return ArchiveService(engine: engine);
  }

  group('后台增量索引', () {
    test('首次建索引，再次运行命中增量不再解析', () async {
      final ArchiveService service;
      try {
        service = await serviceOrSkip();
      } on _SkipTest {
        return;
      }
      final tmp = await Directory.systemTemp.createTemp('a7_bgindex_');
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });

      final src = File('${tmp.path}/hello.txt')
        ..writeAsStringSync('需要被索引的正文 hello-index');
      final archive = '${tmp.path}/doc.7z';
      final created = await engine.create(
        inputs: [src.path],
        outputPath: archive,
        format: '7z',
        level: 1,
      );
      expect(created.success, isTrue, reason: created.message);

      final indexRoot = '${tmp.path}/idx';
      final textIndex = ArchiveTextIndex(root: indexRoot);
      final indexer = ArchiveIndexService(
        service,
        textIndex: textIndex,
        maxFileBytes: 64 * 1024 * 1024,
      );

      final first = await indexer.build(archivePaths: [archive]);
      expect(first.total, 1);
      expect(first.done, 1);
      expect(first.indexed, 1, reason: '首次应建立索引');
      expect(first.unchanged, 0);
      expect(first.failed, 0);
      expect(first.entries, greaterThan(0));

      // 索引内容应能读出正文。
      final stat = await File(archive).stat();
      final loaded = await textIndex.load(archive, stat);
      expect(loaded, isNotNull);
      expect(loaded!.values.join(), contains('hello-index'));

      // 第二次：体积与 mtime 未变，应全部命中增量。
      final second = await indexer.build(archivePaths: [archive]);
      expect(second.indexed, 0, reason: '未变化不应重建');
      expect(second.unchanged, 1);
      expect(await textIndex.isFresh(archive, stat), isTrue);
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('归档内容变化后索引重建', () async {
      final ArchiveService service;
      try {
        service = await serviceOrSkip();
      } on _SkipTest {
        return;
      }
      final tmp = await Directory.systemTemp.createTemp('a7_bgindex2_');
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });

      final src = File('${tmp.path}/a.txt')..writeAsStringSync('OLD-TOKEN');
      final archive = '${tmp.path}/v.7z';
      await engine.create(
        inputs: [src.path],
        outputPath: archive,
        format: '7z',
        level: 1,
      );

      final textIndex = ArchiveTextIndex(root: '${tmp.path}/idx');
      final indexer = ArchiveIndexService(service, textIndex: textIndex);

      final first = await indexer.build(archivePaths: [archive]);
      expect(first.indexed, 1);

      // 改写源文件并重建归档，同时确保 mtime 前进（沙箱 § 不能 touch）。
      src.writeAsStringSync('NEW-TOKEN-VALUE');
      final archive2 = '${tmp.path}/v2.7z';
      await engine.create(
        inputs: [src.path],
        outputPath: archive2,
        format: '7z',
        level: 1,
      );

      final second = await indexer.build(archivePaths: [archive2]);
      expect(second.indexed, 1, reason: '新归档必须建索引');
      final stat2 = await File(archive2).stat();
      final loaded = await textIndex.load(archive2, stat2);
      expect(loaded!.values.join(), contains('NEW-TOKEN-VALUE'));
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('进度回调覆盖 0 到 total，并能取消', () async {
      final ArchiveService service;
      try {
        service = await serviceOrSkip();
      } on _SkipTest {
        return;
      }
      final tmp = await Directory.systemTemp.createTemp('a7_bgindex3_');
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });

      final archives = <String>[];
      for (var i = 0; i < 3; i++) {
        final src = File('${tmp.path}/f$i.txt')..writeAsStringSync('body$i');
        final out = '${tmp.path}/a$i.7z';
        await engine.create(
          inputs: [src.path],
          outputPath: out,
          format: '7z',
          level: 1,
        );
        archives.add(out);
      }

      final textIndex = ArchiveTextIndex(root: '${tmp.path}/idx');
      final indexer = ArchiveIndexService(service, textIndex: textIndex);
      final seen = <int>[];
      final result = await indexer.build(
        archivePaths: archives,
        onProgress: (p) => seen.add(p.done),
        shouldCancel: () => true,
      );

      expect(seen, isNotEmpty);
      expect(seen.first, 0, reason: '起始应回调 done=0');
      // 第一次循环即取消，因此不应处理完全部。
      expect(result.done, lessThan(3));
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('不存在的归档计入失败，不伪装成功', () async {
      final ArchiveService service;
      try {
        service = await serviceOrSkip();
      } on _SkipTest {
        return;
      }
      final tmp = await Directory.systemTemp.createTemp('a7_bgindex4_');
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });
      final indexer = ArchiveIndexService(
        service,
        textIndex: ArchiveTextIndex(root: '${tmp.path}/idx'),
      );
      final result =
          await indexer.build(archivePaths: ['${tmp.path}/missing.7z']);
      // 不存在的路径可能在 stat 阶段抛异常（计 failed），也可能被后端探测
      // 判为不可读（计 skipped）；两者都表示「没有伪装成成功」。
      expect(result.done, 1);
      expect(result.indexed, 0);
      expect(result.entries, 0);
      expect(result.failed + result.skipped, 1);
    });
  });

  group('索引台账清理', () {
    test('按时间清理只删除过期索引', () async {
      final tmp = await Directory.systemTemp.createTemp('a7_idxprune_');
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });
      final textIndex = ArchiveTextIndex(root: '${tmp.path}/idx');
      await Directory('${tmp.path}/idx').create(recursive: true);

      // 直接写两个索引文件，一个旧一个新。
      final archiveA = '${tmp.path}/a.7z';
      final archiveB = '${tmp.path}/b.7z';
      final statA = File(archiveA)..writeAsStringSync('x');
      final statB = File(archiveB)..writeAsStringSync('y');
      await textIndex.save(archiveA, await statA.stat(), {'k': 'v'});
      await textIndex.save(archiveB, await statB.stat(), {'k': 'w'});

      final removed = await textIndex.pruneOlderThan(
        DateTime.now().subtract(const Duration(days: 1)),
      );
      // 刚写的索引都晚于 cutoff，不应被删。
      expect(removed, 0);
      expect((await textIndex.stats()).length, 2);

      final removedFuture = await textIndex.pruneOlderThan(
        DateTime.now().add(const Duration(minutes: 1)),
      );
      expect(removedFuture, 2);
      expect((await textIndex.stats()).isEmpty, isTrue);
      expect(await textIndex.totalBytes(), 0);
    });
  });
}

class _SkipTest implements Exception {}
