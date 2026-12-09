import 'dart:async';
import 'dart:io';
import 'dart:collection';

import 'package:archive7/core/files/file_thumbnail_service.dart';
import 'package:archive7/core/state/models.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

ArchiveFile _file(String path, String kind) => ArchiveFile(
      name: p(path),
      ext: '',
      size: '1 B',
      packed: '—',
      ratio: 0,
      type: kind,
      date: '',
      crc: '',
      kind: kind,
      path: '.',
      color: const Color(0xFF5B6CFF),
      fullPath: path,
    );

String p(String path) => path.split(Platform.pathSeparator).last;

ProcessResult _ok() => ProcessResult(0, 0, '', '');

void main() {
  test('图片直接返回原路径并由组件限制解码尺寸', () async {
    final root = await Directory.systemTemp.createTemp('a7-thumb-image-');
    addTearDown(() => root.delete(recursive: true));
    final image = File('${root.path}/photo.png')..writeAsStringSync('image');
    var calls = 0;
    final service = FileThumbnailService(
      cacheDirectory: root,
      processRunner: (_, __, ___) async {
        calls++;
        return _ok();
      },
    );

    expect(await service.resolve(_file(image.path, 'image')), image.path);
    expect(await service.resolve(_file('${root.path}/missing.png', 'image')),
        isNull);
    expect(calls, 0);
  });

  test('PDF 首页渲染写入磁盘缓存并按文件变更失效', () async {
    final root = await Directory.systemTemp.createTemp('a7-thumb-pdf-');
    addTearDown(() => root.delete(recursive: true));
    final pdf = File('${root.path}/doc.pdf')..writeAsStringSync('pdf');
    final commands = <List<String>>[];
    final service = FileThumbnailService(
      cacheDirectory: root,
      toolResolver: (_) => '/tools/pdftoppm',
      processRunner: (executable, arguments, environment) async {
        expect(executable, '/tools/pdftoppm');
        expect(environment, isNotEmpty);
        commands.add(arguments);
        File('${arguments.last}.png').writeAsStringSync('rendered');
        return _ok();
      },
    );

    final first = await service.resolve(_file(pdf.path, 'pdf'));
    final second = await service.resolve(_file(pdf.path, 'pdf'));
    expect(first, isNotNull);
    expect(second, first);
    expect(commands, hasLength(1));
    expect(commands.single,
        containsAllInOrder(['-f', '1', '-l', '1', '-singlefile']));
    expect(await File(first!).exists(), isTrue);

    pdf.writeAsStringSync('pdf changed');
    final third = await service.resolve(_file(pdf.path, 'pdf'));
    expect(third, isNot(first));
    expect(commands, hasLength(2));
  });

  test('生成并发受上限约束且相同文件复用单飞', () async {
    final root = await Directory.systemTemp.createTemp('a7-thumb-limit-');
    addTearDown(() => root.delete(recursive: true));
    final files = List.generate(
        4, (i) => File('${root.path}/$i.pdf')..writeAsStringSync('$i'));
    final gates = Queue<Completer<ProcessResult>>();
    final starts = List.generate(4, (_) => Completer<void>());
    var calls = 0;
    var active = 0;
    var peak = 0;
    final service = FileThumbnailService(
      cacheDirectory: root,
      maxConcurrent: 2,
      toolResolver: (_) => '/tools/pdftoppm',
      processRunner: (_, arguments, __) async {
        calls++;
        active++;
        peak = active > peak ? active : peak;
        final gate = Completer<ProcessResult>();
        gates.add(gate);
        starts[calls - 1].complete();
        try {
          final result = await gate.future;
          File('${arguments.last}.png').writeAsStringSync('rendered');
          return result;
        } finally {
          active--;
        }
      },
    );

    final futures = [
      for (final file in files) service.resolve(_file(file.path, 'pdf')),
      service.resolve(_file(files.first.path, 'pdf')),
    ];
    await starts[1].future.timeout(const Duration(seconds: 2));
    expect(gates, hasLength(2));
    expect(peak, 2);

    for (var i = 0; i < 4; i++) {
      gates.removeFirst().complete(_ok());
      if (i < 2) {
        await starts[i + 2].future.timeout(const Duration(seconds: 2));
      }
    }
    final results = await Future.wait(futures);
    expect(results.whereType<String>(), hasLength(5));
    expect(results.last, results.first);
    expect(calls, 4);
    expect(peak, 2);
  });

  test('工具缺失或渲染失败返回空预览且不重复轰炸进程', () async {
    final root = await Directory.systemTemp.createTemp('a7-thumb-fail-');
    addTearDown(() => root.delete(recursive: true));
    final pdf = File('${root.path}/doc.pdf')..writeAsStringSync('pdf');
    var calls = 0;
    final missing = FileThumbnailService(
      cacheDirectory: root,
      toolResolver: (_) => null,
      processRunner: (_, __, ___) async {
        calls++;
        return _ok();
      },
    );
    expect(await missing.resolve(_file(pdf.path, 'pdf')), isNull);
    expect(await missing.resolve(_file(pdf.path, 'pdf')), isNull);
    expect(calls, 0);

    final failing = FileThumbnailService(
      cacheDirectory: root,
      toolResolver: (_) => '/tools/pdftoppm',
      processRunner: (_, __, ___) async {
        calls++;
        return ProcessResult(0, 1, '', 'broken');
      },
    );
    expect(await failing.resolve(_file(pdf.path, 'pdf')), isNull);
    expect(await failing.resolve(_file(pdf.path, 'pdf')), isNull);
    expect(calls, 1);
  });

  test('磁盘缓存超过上限时清理最旧条目', () async {
    final root = await Directory.systemTemp.createTemp('a7-thumb-prune-');
    addTearDown(() => root.delete(recursive: true));
    var calls = 0;
    final service = FileThumbnailService(
      cacheDirectory: root,
      maxCacheEntries: 2,
      maxMemoryEntries: 5,
      toolResolver: (_) => '/tools/pdftoppm',
      processRunner: (_, arguments, __) async {
        calls++;
        File('${arguments.last}.png').writeAsStringSync('rendered');
        return _ok();
      },
    );
    final files = List.generate(
      3,
      (i) => File('${root.path}/$i.pdf')..writeAsStringSync('$i'),
    );
    for (var i = 0; i < files.length; i++) {
      final before = root
          .listSync()
          .whereType<File>()
          .where((file) => file.path.endsWith('.png'))
          .map((file) => file.path)
          .toSet();
      expect(await service.resolve(_file(files[i].path, 'pdf')), isNotNull);
      final created = root
          .listSync()
          .whereType<File>()
          .where((file) => file.path.endsWith('.png'))
          .firstWhere((file) => !before.contains(file.path));
      await created.setLastModified(DateTime(2020, 1, 1 + i));
    }
    final cached = root
        .listSync()
        .whereType<File>()
        .where((file) => file.path.endsWith('.png'));
    expect(cached, hasLength(2));

    final regenerated = await service.resolve(_file(files.first.path, 'pdf'));
    expect(regenerated, isNotNull);
    expect(await File(regenerated!).exists(), isTrue);
    expect(calls, 4);
  });
}
