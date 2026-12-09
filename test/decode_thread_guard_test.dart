import 'dart:async';
import 'dart:io';

import 'package:archive7/engine/archive_engine.dart';
import 'package:archive7/engine/process_archive_engine.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final engine = ProcessArchiveEngine();

  test('校验与解压的真实子进程带内存预算线程上限', () async {
    if (!await engine.isAvailable()) return;
    final tmp = await Directory.systemTemp.createTemp('a7_decode_guard_');
    addTearDown(() {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });
    final input = File('${tmp.path}/in.bin');
    final raf = input.openSync(mode: FileMode.write);
    final chunk = List<int>.filled(1024 * 1024, 65);
    for (var i = 0; i < 384; i++) {
      raf.writeFromSync(chunk);
    }
    raf.closeSync();
    final archive = '${tmp.path}/g.7z';
    final created = await engine.create(
      inputs: [input.path],
      outputPath: archive,
      format: '7z',
      level: 1,
    );
    expect(created.success, isTrue);

    final seen = <String>[];
    // 只采集真正的解码子命令：t（校验）/ x（解压）。
    // 7.6.8 起 extract 会先用 `l -slt` 做加密预检，该探测进程同样带临时目录名，
    // 但它不解码数据、也不接受 -mmt，不能纳入「解码线程上限」断言。
    final decodeCmd = RegExp(r'7z[a-z]*(\.exe)?\s+[tx]\s');
    final sampler = Timer.periodic(const Duration(milliseconds: 5), (_) {
      for (final entry in Directory('/proc').listSync()) {
        final name = entry.uri.pathSegments.where((s) => s.isNotEmpty).last;
        if (int.tryParse(name) == null) continue;
        try {
          final cmd = File('${entry.path}/cmdline').readAsStringSync();
          final line = cmd.replaceAll('\u0000', ' ');
          if (line.contains('a7_decode_guard_') && decodeCmd.hasMatch(line)) {
            if (!seen.contains(line)) seen.add(line);
          }
        } catch (_) {}
      }
    });

    final tested = await engine.test(archive);
    expect(tested.success, isTrue, reason: tested.message);
    final extracted = await engine.extract(
      archivePath: archive,
      outputDir: '${tmp.path}/out',
      overwrite: OverwritePolicy.overwriteAll,
    );
    expect(extracted.success, isTrue, reason: extracted.message);
    sampler.cancel();

    expect(seen.length, greaterThanOrEqualTo(2), reason: '应捕获 t 与 x 两个子进程');
    for (final cmd in seen) {
      final m = RegExp(r'-mmt=(\d+)').firstMatch(cmd);
      expect(m, isNotNull, reason: '解码路径缺少线程上限: $cmd');
      expect(int.parse(m!.group(1)!), lessThanOrEqualTo(6));
      expect(cmd.contains('-mmemuse='), isFalse, reason: '解码不应传硬内存上限');
    }
  }, timeout: const Timeout(Duration(minutes: 2)), skip: !Platform.isLinux);
}
