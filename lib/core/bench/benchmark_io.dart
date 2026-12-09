import 'dart:io';

import '../../engine/archive_service.dart';
import 'benchmark.dart';

/// 基于 `dart:io` 与真实归档后端的基准测试。
class IoBenchmarkRunner implements BenchmarkRunner {
  const IoBenchmarkRunner();

  /// 测试数据量：16 MB（兼顾耗时与代表性）。
  static const _dataBytes = 16 * 1024 * 1024;

  @override
  bool get supported => true;

  @override
  Future<BenchmarkResult> run() async {
    final service = ArchiveService();
    if (!await service.isAvailable()) {
      return const BenchmarkResult(error: '归档后端不可用（未找到 7-Zip）');
    }

    Directory? tmp;
    try {
      tmp = await Directory.systemTemp.createTemp('a7_bench_');
      final src = File('${tmp.path}/payload.bin');
      await src.writeAsBytes(_makeData(_dataBytes), flush: true);

      // 压缩计时
      final arc = '${tmp.path}/payload.7z';
      final cw = Stopwatch()..start();
      final cr = await service.compress(
        inputs: [src.path],
        outputPath: arc,
        format: '7z',
        level: 5,
      );
      cw.stop();
      if (!cr.success) {
        return BenchmarkResult(error: '压缩失败：${cr.message}');
      }

      // 解压计时
      final outDir = '${tmp.path}/out';
      final ew = Stopwatch()..start();
      final er = await service.extract(archivePath: arc, outputDir: outDir);
      ew.stop();
      if (!er.success) {
        return BenchmarkResult(error: '解压失败：${er.message}');
      }

      const mbytes = _dataBytes / (1024 * 1024);
      final cMbps = mbytes / (cw.elapsedMilliseconds / 1000.0);
      final eMbps = mbytes / (ew.elapsedMilliseconds / 1000.0);

      // 压缩率：压缩后字节 / 原始字节
      final arcSize = await File(arc).length();
      final ratio =
          ((_dataBytes - arcSize) * 100 / _dataBytes).round().clamp(0, 100);

      return BenchmarkResult(
        compressMbps: cMbps,
        extractMbps: eMbps,
        score: _score(cMbps, eMbps),
        ratio: ratio,
        dataBytes: _dataBytes,
      );
    } catch (e) {
      return BenchmarkResult(error: '基准测试异常：$e');
    } finally {
      try {
        await tmp?.delete(recursive: true);
      } catch (_) {
        // 清理失败不影响结果
      }
    }
  }

  /// 综合评分：以 150 MB/s 压缩 + 200 MB/s 解压为满分基准，取加权。
  static int _score(double c, double e) {
    final raw = (c / 150 * 0.6 + e / 200 * 0.4) * 100;
    return raw.round().clamp(1, 100);
  }

  /// 生成有代表性的测试数据：约 75% 可压缩文本 + 25% 确定性伪随机，
  /// 避免「全零」导致压缩率虚高或「全随机」导致压缩率接近 0。
  static List<int> _makeData(int size) {
    const text =
        'ARCHIVE7 benchmark payload: lorem ipsum dolor sit amet, consectetur. ';
    final units = text.codeUnits;
    final out = <int>[];
    var seed = 0x12345678;
    while (out.length < size) {
      out.addAll(units);
      for (var i = 0; i < 24 && out.length < size; i++) {
        seed = (seed * 1103515245 + 12345) & 0x7FFFFFFF;
        out.add(seed & 0xFF);
      }
    }
    return out.length == size ? out : out.sublist(0, size);
  }
}
