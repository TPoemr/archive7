import 'dart:io';

import 'package:archive7/engine/archive_engine.dart';
import 'package:archive7/engine/archive_service.dart';
import 'package:archive7/engine/process_archive_engine.dart';
import 'package:flutter_test/flutter_test.dart';

/// 归档后端端到端测试：真实调用 7-Zip 验证压缩 / 解压 / 列表 / 校验。
///
/// 前置条件：PATH 中存在 `7zz`（7-Zip 25.x）。缺失时自动跳过。
void main() {
  final engine = ProcessArchiveEngine();

  setUpAll(() async {
    if (!await engine.isAvailable()) {
      // ignore: avoid_print
      print('SKIP: 未检测到 7zz，跳过后端集成测试');
    }
  });

  test('7-Zip 可执行文件可被发现', () async {
    final ok = await engine.isAvailable();
    expect(ok, isTrue, reason: 'PATH 中未找到 7zz / 7z');
  });

  test('支持的格式列表包含 7z 与 zip', () async {
    final formats = await engine.supportedFormats();
    expect(formats, contains('7z'));
    expect(formats, contains('zip'));
  });

  test('压缩 → 列表 → 解压 → 校验 全链路', () async {
    if (!await engine.isAvailable()) return;

    final tmp = await Directory.systemTemp.createTemp('a7_test_');
    try {
      // 准备源文件
      final srcDir = Directory('${tmp.path}/src')..createSync();
      File('${srcDir.path}/hello.txt')
        .writeAsStringSync('Hello ARCHIVE 7 — 归档工作台测试内容');
      File('${srcDir.path}/data.bin')
        .writeAsBytesSync(List<int>.generate(4096, (i) => i % 256));

      final archive = '${tmp.path}/test.7z';

      // 1. 压缩
      final create = await engine.create(
        inputs: [srcDir.path],
        outputPath: archive,
        format: '7z',
        level: 6,
      );
      expect(create.success, isTrue, reason: '压缩失败：${create.message}');
      expect(File(archive).existsSync(), isTrue);

      // 2. 列出归档内容
      final inside = await engine.listInside(archive);
      expect(inside, isNotEmpty, reason: '归档内容为空');
      expect(inside.any((e) => e.name.contains('hello.txt')), isTrue);
      expect(inside.any((e) => e.name.contains('data.bin')), isTrue);

      // 3. 完整性校验
      final test = await engine.test(archive);
      expect(test.success, isTrue, reason: '校验失败：${test.message}');

      // 4. 解压
      final outDir = '${tmp.path}/out';
      final extract = await engine.extract(
        archivePath: archive,
        outputDir: outDir,
      );
      expect(extract.success, isTrue, reason: '解压失败：${extract.message}');

      // createSubFolder 默认为 true：解到以归档名命名的子目录里
      final restored = File('$outDir/test/src/hello.txt');
      expect(restored.existsSync(), isTrue, reason: '解压后未找到 hello.txt');
      expect(
        restored.readAsStringSync(),
        contains('ARCHIVE 7'),
        reason: '解压内容与原始不一致',
      );

      // 关闭 createSubFolder 时应直接解到输出根目录
      final flatDir = '${tmp.path}/out_flat';
      await engine.extract(
        archivePath: archive,
        outputDir: flatDir,
        createSubFolder: false,
      );
      expect(File('$flatDir/src/hello.txt').existsSync(), isTrue);
    } finally {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    }
  });

  test('服务层把引擎条目映射为 UI 模型', () async {
    final service = ArchiveService(engine: engine);
    final tmp = await Directory.systemTemp.createTemp('a7_svc_');
    try {
      // 造一个 zip 归档
      final src = File('${tmp.path}/a.txt')..writeAsStringSync('x');
      if (await engine.isAvailable()) {
        await engine.create(
          inputs: [src.path],
          outputPath: '${tmp.path}/out.zip',
          format: 'zip',
        );
      }

      final files = await service.scanDirectory(tmp.path);
      // 至少能看到源文件；zip 存在时也应被列出
      expect(files, isNotEmpty);
      for (final f in files) {
        expect(f.fullName, isNotEmpty);
        expect(f.size, isNotEmpty);
      }
    } finally {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    }
  });

  test('命令生成器输出合法 7z 命令', () async {
    final cmd = engine.buildCommand(
      operation: 'a',
      source: '/data/*.mp4',
      output: 'archive.7z',
      format: '7z',
      level: 5,
    );
    expect(cmd, contains('7zz a'));
    expect(cmd, contains('-mx=5'));
    expect(cmd, contains('archive.7z'));
  });

  test('真实压缩会应用安全内存与线程预算', () async {
    if (!await engine.isAvailable()) return;
    final tmp = await Directory.systemTemp.createTemp('a7_memory_guard_');
    try {
      final source = File('${tmp.path}/payload.txt')
        ..writeAsStringSync(List.filled(20000, 'ARCHIVE7-MEMORY-GUARD').join());
      final result = await engine.create(
        inputs: [source.path],
        outputPath: '${tmp.path}/guarded.7z',
        format: '7z',
        level: 5,
        memoryLimitMb: 256,
      );
      expect(result.success, isTrue, reason: result.message);
      expect(File('${tmp.path}/guarded.7z').existsSync(), isTrue);
    } finally {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    }
  });

  test('覆盖策略映射到 7-Zip 开关', () async {
    final service = ArchiveService(engine: engine);
    final tmp = await Directory.systemTemp.createTemp('a7_ow_');
    try {
      final src = File('${tmp.path}/b.txt')..writeAsStringSync('y');
      if (!await engine.isAvailable()) return;
      final arc = '${tmp.path}/o.7z';
      await engine.create(inputs: [src.path], outputPath: arc, format: '7z');

      final r = await service.extract(
        archivePath: arc,
        outputDir: '${tmp.path}/o1',
        overwrite: OverwritePolicy.overwriteAll,
      );
      expect(r.success, isTrue);
    } finally {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    }
  });
}
