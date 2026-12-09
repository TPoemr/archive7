import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:archive7/core/search/bundled_tool_resolver.dart';
import 'package:archive7/engine/archive_service.dart';
import 'package:archive7/engine/process_archive_engine.dart';
import 'package:flutter_test/flutter_test.dart';

/// 部分可读归档（截断 tar.gz / 截断 7z）：
/// 清单应返回「可读出的条目 + 截断错误」，而不是整体失败。
void main() {
  final engine = ProcessArchiveEngine();
  final service = ArchiveService(engine: engine);

  bool bsdtarAvailable() => BundledToolResolver.execute('bsdtar') != null;

  /// 生成不可压缩的伪随机内容：保证截断点落在数据中段，
  /// 且 gzip/7z 前段能解出足够多的完整条目。
  List<int> randomPayload(int size, int seed) {
    final rng = Random(seed);
    return List<int>.generate(size, (_) => rng.nextInt(256));
  }

  test('截断 tar.gz：listInsideChecked 返回部分条目 + 错误', () async {
    if (!bsdtarAvailable()) return;
    if (!await engine.isAvailable()) return;
    final tmp = await Directory.systemTemp.createTemp('a7_partial_tar_');
    addTearDown(() {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });

    // 构造真实 tar.gz：6 个 ~256KB 随机条目（不可压缩）。
    final source = Directory('${tmp.path}/src')..createSync();
    for (var i = 1; i <= 6; i++) {
      await File('${source.path}/f$i.bin')
          .writeAsBytes(randomPayload(256 * 1024, i), flush: true);
    }
    final archive = '${tmp.path}/full.tar.gz';
    final created = await engine.create(
      inputs: [source.path],
      outputPath: archive,
      format: 'tar.gz',
      level: 1,
    );
    expect(created.success, isTrue, reason: 'tar.gz 创建失败：${created.message}');

    // 截断到约 60%：保留 gzip 头与大部分条目，砍掉尾部（含 gzip 流结束标记）。
    final bytes = await File(archive).readAsBytes();
    final cut = Uint8List.sublistView(
      bytes,
      0,
      (bytes.length * 0.6).floor(),
    );
    final truncated = '${tmp.path}/trunc.tar.gz';
    await File(truncated).writeAsBytes(cut, flush: true);

    // 完整文件必须正常（1 个目录条目 + 6 个文件）。
    final okQ = await service.listInsideChecked(archive);
    expect(okQ.ok, isTrue);
    expect(okQ.data.length, 7);

    // 截断文件：条目非空 + error 非空（部分可读）。
    final q = await service.listInsideChecked(truncated);
    expect(q.data.length, greaterThanOrEqualTo(2),
        reason: '截断 60% 的 tar.gz 应至少解析出 2 个条目');
    expect(q.data.length, lessThan(6), reason: '截断处之后的条目不应出现');
    expect(q.error, isNotNull, reason: 'bsdtar 对截断流必须报错（honest degradation）');
    expect(
        q.error!.toLowerCase(), anyOf(contains('bsdtar'), contains('tar.exe')));
  });

  test('截断 7z：元数据在尾部，整体失败（诚实降级）', () async {
    if (!await engine.isAvailable()) return;
    final tmp = await Directory.systemTemp.createTemp('a7_partial_7z_');
    addTearDown(() {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });
    for (var i = 1; i <= 8; i++) {
      await File('${tmp.path}/n$i.bin')
          .writeAsBytes(randomPayload(128 * 1024, 100 + i), flush: true);
    }
    final archive = '${tmp.path}/full.7z';
    final created = await engine.create(
      inputs: [Directory(tmp.path).path],
      outputPath: archive,
      format: '7z',
      level: 1,
    );
    expect(created.success, isTrue);

    // 7z 的元数据头位于文件末尾：尾部截断后整个清单不可读，
    // 此时必须整体失败（data 空 + error 明确），不得假装成功。
    final bytes = await File(archive).readAsBytes();
    final cut = Uint8List.sublistView(
      bytes,
      0,
      (bytes.length * 0.7).floor(),
    );
    final truncated = '${tmp.path}/trunc.7z';
    await File(truncated).writeAsBytes(cut, flush: true);

    final q = await service.listInsideChecked(truncated);
    expect(q.data, isEmpty, reason: '7z 元数据在尾部，截断后无任何可读条目');
    expect(q.error, isNotNull);
  });
}
