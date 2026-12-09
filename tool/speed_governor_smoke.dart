import 'dart:io';
import 'dart:math' as math;

import 'package:archive7/engine/process_archive_engine.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('真实压缩 50% 限速吞吐接近满速一半', () async {
    final engine = ProcessArchiveEngine();
    if (!await engine.isAvailable()) return;
    final tmp = await Directory.systemTemp.createTemp('a7_speed_');
    addTearDown(() {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });
    // 128MB 伪随机数据，避免高压缩比让样本过短。
    final rng = math.Random(7);
    final src = File('${tmp.path}/data.bin');
    final raf = src.openSync(mode: FileMode.write);
    final chunk = List<int>.generate(1024 * 1024, (_) => rng.nextInt(256));
    for (var i = 0; i < 128; i++) {
      raf.writeFromSync(chunk);
    }
    raf.closeSync();

    Future<double> run(int limit, String out) async {
      final sw = Stopwatch()..start();
      final r = await engine.create(
        inputs: [src.path],
        outputPath: '${tmp.path}/$out.7z',
        format: '7z',
        level: 5,
        taskId: 'speed-$limit',
        speedLimit: limit,
      );
      sw.stop();
      expect(r.success, isTrue, reason: r.message);
      return src.lengthSync() / sw.elapsedMicroseconds;
    }

    final full = await run(100, 'full');
    final half = await run(50, 'half');
    final ratio = half / full;
    // ignore: avoid_print
    print('SPEED ratio=$ratio full=${(full * 1000000 / 1048576).toStringAsFixed(1)}MiB/s '
        'half=${(half * 1000000 / 1048576).toStringAsFixed(1)}MiB/s');
    expect(ratio, inInclusiveRange(0.30, 0.72),
        reason: '闭环目标 50%，允许启动/退出与磁盘缓存带来宽误差');
  }, timeout: const Timeout(Duration(minutes: 3)));
}
