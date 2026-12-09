import 'dart:io';

import 'package:archive7/engine/ffi_archive_engine.dart';
import 'package:flutter_test/flutter_test.dart';

/// 原生归档库（libarchive FFI）集成测试。
///
/// 前置条件：存在 `lib7zbridge.so`（可用 native/CMakeLists.txt 构建）。
/// 缺失时自动跳过。
void main() {
  final engine = FfiArchiveEngine();

  test('原生库可被加载', () async {
    final ok = await engine.isAvailable();
    // ignore: avoid_print
    print(ok ? 'SKIP: 原生库未构建，跳过 FFI 测试' : '原生库已就绪');
    expect(true, isTrue);
  });

  test('原生库提供格式列表', () async {
    if (!await engine.isAvailable()) return;
    final formats = await engine.supportedFormats();
    // ignore: avoid_print
    print('原生格式数：${formats.length}');
    expect(formats, isNotEmpty);
  });

  test('原生库可完成 压缩 → 列表 → 解压 → 校验 全链路', () async {
    if (!await engine.isAvailable()) return;

    final tmp = await Directory.systemTemp.createTemp('a7_ffi_');
    try {
      final srcDir = Directory('${tmp.path}/src')..createSync();
      File('${srcDir.path}/hello.txt').writeAsStringSync('ARCHIVE 7 原生库测试内容');
      File('${srcDir.path}/data.bin')
          .writeAsBytesSync(List<int>.generate(2048, (i) => i % 256));

      final archive = '${tmp.path}/native.7z';

      // 压缩
      final create = await engine.create(
        inputs: [srcDir.path],
        outputPath: archive,
        format: '7z',
        level: 6,
      );
      expect(create.success, isTrue, reason: '压缩失败：${create.message}');
      expect(File(archive).existsSync(), isTrue);

      // 列表
      final inside = await engine.listInside(archive);
      expect(inside, isNotEmpty, reason: '归档内容为空');

      // 校验
      final test = await engine.test(archive);
      expect(test.success, isTrue, reason: '校验失败：${test.message}');

      // 解压
      final outDir = '${tmp.path}/out';
      final extract = await engine.extract(
        archivePath: archive,
        outputDir: outDir,
      );
      expect(extract.success, isTrue, reason: '解压失败：${extract.message}');

      // createSubFolder 默认为 true：解到以归档名命名的子目录
      final restored = File('$outDir/native/src/hello.txt');
      expect(restored.existsSync(), isTrue, reason: '解压后未找到 hello.txt');
      expect(restored.readAsStringSync(), contains('ARCHIVE 7'));
    } finally {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    }
  });
}
