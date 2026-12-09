import 'dart:io';
import 'dart:math';

import 'package:archive7/core/search/archive_search_query.dart';
import 'package:archive7/core/state/file_view_model.dart';
import 'package:archive7/core/state/models.dart';
import 'package:archive7/engine/archive_engine.dart';
import 'package:archive7/engine/process_archive_engine.dart';
import 'package:archive7/ui/wizard/wizard_host.dart';
import 'package:archive7/ui/wizard/wizard_spec.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('筛选下标映射', () {
    test('筛选后的局部下标映射回完整列表而非使用同一下标', () {
      final all = [
        _file('a', '/tmp/a.txt'),
        _file('b', '/tmp/b.zip'),
        _file('c', '/tmp/c.pdf'),
      ];
      final visible = [all[1], all[2]];

      expect(globalFileIndex(all, visible, 0), 1);
      expect(globalFileIndex(all, visible, 1), 2);
      expect(globalFileIndex(all, visible, 2), -1);
    });
  });

  group('跨归档筛选', () {
    const query = ArchiveSearchQuery(
      keyword: '报告',
      type: '文档',
      minBytes: 1024,
    );

    test('关键词、类型和大小同时参与', () {
      expect(
        query.matches(
          const ArchiveEntry(path: '报告.pdf', name: '报告.pdf', size: 2048),
        ),
        isTrue,
      );
      expect(
        query.matches(
          const ArchiveEntry(path: '报告.png', name: '报告.png', size: 2048),
        ),
        isFalse,
      );
      expect(
        query.matches(
          const ArchiveEntry(path: '报告.pdf', name: '报告.pdf', size: 100),
        ),
        isFalse,
      );
      expect(
        query.matches(
          const ArchiveEntry(path: '照片.pdf', name: '照片.pdf', size: 4096),
        ),
        isFalse,
      );
    });
  });

  group('分卷参数', () {
    test('分卷压缩工具无需高级勾选也使用所选大小', () {
      final v = WizardValues();
      v.setValue('vol', '100 MB');
      expect(resolveWizardVolumeSize('分卷压缩', v), 100);
      expect(resolveWizardVolumeSize('新建压缩包', v), isNull);

      v.setCheck('adv', 2, true);
      expect(resolveWizardVolumeSize('新建压缩包', v), 100);
    });
  });

  group('真实 Linux 归档行为', () {
    final engine = ProcessArchiveEngine();

    test('询问冲突会中止且不覆盖原文件', () async {
      if (!await engine.isAvailable()) return;
      final tmp = await Directory.systemTemp.createTemp('a7_ask_');
      addTearDown(() async {
        if (tmp.existsSync()) await tmp.delete(recursive: true);
      });

      final src = File('${tmp.path}/a.txt');
      await src.writeAsString('NEW');
      final archive = '${tmp.path}/a.7z';
      final created = await engine.create(
        inputs: [src.path],
        outputPath: archive,
        format: '7z',
      );
      expect(created.success, isTrue, reason: created.message);

      final out = Directory('${tmp.path}/out')..createSync();
      final target = File('${out.path}/a.txt');
      await target.writeAsString('KEEP');

      final blocked = await engine.extract(
        archivePath: archive,
        outputDir: out.path,
        createSubFolder: false,
        overwrite: OverwritePolicy.ask,
      );
      expect(blocked.success, isFalse);
      expect(blocked.message, contains('避免覆盖'));
      expect(await target.readAsString(), 'KEEP');

      final overwritten = await engine.extract(
        archivePath: archive,
        outputDir: out.path,
        createSubFolder: false,
        overwrite: OverwritePolicy.overwriteAll,
      );
      expect(overwritten.success, isTrue, reason: overwritten.message);
      expect(await target.readAsString(), 'NEW');
    });

    test('分卷压缩会生成多个真实 .001 分卷', () async {
      if (!await engine.isAvailable()) return;
      final tmp = await Directory.systemTemp.createTemp('a7_volume_');
      addTearDown(() async {
        if (tmp.existsSync()) await tmp.delete(recursive: true);
      });

      final src = File('${tmp.path}/blob.bin');
      final random = Random(42);
      await src.writeAsBytes(
        List<int>.generate(3 * 1024 * 1024, (_) => random.nextInt(256)),
        flush: true,
      );
      final result = await engine.create(
        inputs: [src.path],
        outputPath: '${tmp.path}/split.7z',
        format: '7z',
        level: 1,
        volumeSize: 1,
      );
      expect(result.success, isTrue, reason: result.message);

      final volumes = tmp
          .listSync()
          .whereType<File>()
          .where((f) => RegExp(r'\.\d{3}$').hasMatch(f.path))
          .toList();
      expect(volumes.length, greaterThan(1));
    });

    test('解压进度会收到真实已处理字节', () async {
      if (!await engine.isAvailable()) return;
      final tmp = await Directory.systemTemp.createTemp('a7_progress_');
      addTearDown(() async {
        if (tmp.existsSync()) await tmp.delete(recursive: true);
      });

      final src = Directory('${tmp.path}/src')..createSync();
      await File('${src.path}/a.bin').writeAsBytes(
        List<int>.generate(256 * 1024, (i) => i & 0xff),
      );
      await File('${src.path}/b.bin').writeAsBytes(
        List<int>.generate(256 * 1024, (i) => (i * 3) & 0xff),
      );
      final archive = '${tmp.path}/progress.7z';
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

      final updates = <ArchiveProgressInfo>[];
      final result = await engine.extract(
        archivePath: archive,
        outputDir: '${tmp.path}/out',
        onProgress: updates.add,
      );
      expect(result.success, isTrue, reason: result.message);
      expect(updates.any((e) => e.processedBytes > 0), isTrue);
      expect(updates.any((e) => e.currentFile.isNotEmpty), isTrue);
      expect(updates.last.percent, 100);
    });
  });
}

ArchiveFile _file(String name, String path) => ArchiveFile(
      name: name,
      ext: path.split('.').last,
      size: '1 KB',
      packed: '1 KB',
      ratio: 0,
      type: '文件',
      date: '',
      crc: '—',
      kind: 'file',
      path: '/tmp',
      color: Colors.blue,
      fullPath: path,
    );
