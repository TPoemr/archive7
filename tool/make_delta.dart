// 发布端增量补丁生成器：dart run tool/make_delta.dart old.bin new.bin out.bin
import 'dart:io';

import 'package:archive7/core/update/delta_patch.dart';

Future<void> main(List<String> args) async {
  if (args.length != 3) {
    stderr.writeln('用法：dart run tool/make_delta.dart <old> <new> <out>');
    exitCode = 2;
    return;
  }
  final oldBytes = await File(args[0]).readAsBytes();
  final newBytes = await File(args[1]).readAsBytes();
  final patch = DeltaPatch.create(oldBytes, newBytes);
  if (patch == null) {
    stderr.writeln('两个文件相同，无需补丁');
    exitCode = 3;
    return;
  }
  await File(args[2]).writeAsBytes(patch);
  stdout.writeln('DELTA ${patch.length} bytes');
}
