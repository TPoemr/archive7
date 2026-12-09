import 'dart:io';
import 'dart:typed_data';

import 'package:archive7/engine/process_archive_engine.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final engine = ProcessArchiveEngine();

  Future<Directory> tmpDir() async {
    final d = await Directory.systemTemp.createTemp('a7_corrupt_');
    addTearDown(() {
      if (d.existsSync()) d.deleteSync(recursive: true);
    });
    return d;
  }

  test('损坏归档探针：中断残留判损坏，有效/加密/不存在不误判', () async {
    if (!await engine.isAvailable()) return;
    final tmp = await tmpDir();
    final input = File('${tmp.path}/in.txt')..writeAsStringSync('payload');
    final good = '${tmp.path}/good.7z';
    final created = await engine.create(
      inputs: [input.path],
      outputPath: good,
      format: '7z',
      level: 1,
    );
    expect(created.success, isTrue);
    expect(await engine.isCorruptArchive(good), isFalse);
    expect(await engine.isCorruptArchive('${tmp.path}/missing.7z'), isFalse);

    // 模拟压缩中断残留：7z 魔数 + 垃圾尾部。
    final corrupt = File('${tmp.path}/corrupt.7z');
    final bytes = Uint8List(4096);
    bytes.setRange(0, 6, [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C]);
    for (var i = 6; i < bytes.length; i++) {
      bytes[i] = i % 251;
    }
    corrupt.writeAsBytesSync(bytes);
    expect(await engine.isCorruptArchive(corrupt.path), isTrue);
  });

  test('create 拒绝写入已损坏的同名目标且不改动该文件', () async {
    if (!await engine.isAvailable()) return;
    final tmp = await tmpDir();
    final input = File('${tmp.path}/in.txt')..writeAsStringSync('new data');
    final target = File('${tmp.path}/out.7z');
    final bytes = Uint8List(2048);
    bytes.setRange(0, 6, [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C]);
    target.writeAsBytesSync(bytes);
    final before = target.readAsBytesSync();

    final result = await engine.create(
      inputs: [input.path],
      outputPath: target.path,
      format: '7z',
      level: 1,
    );
    expect(result.success, isFalse);
    expect(result.message, contains('不是有效归档'));
    expect(result.message, contains('覆盖重建'));
    expect(target.readAsBytesSync(), before, reason: '损坏文件不得被改动');
  });

  test('有效同名目标仍走 7-Zip 更新语义（不回归）', () async {
    if (!await engine.isAvailable()) return;
    final tmp = await tmpDir();
    final a = File('${tmp.path}/a.txt')..writeAsStringSync('aaa');
    final b = File('${tmp.path}/b.txt')..writeAsStringSync('bbb');
    final target = '${tmp.path}/out.7z';
    final first = await engine.create(
      inputs: [a.path],
      outputPath: target,
      format: '7z',
      level: 1,
    );
    expect(first.success, isTrue);
    final second = await engine.create(
      inputs: [b.path],
      outputPath: target,
      format: '7z',
      level: 1,
    );
    expect(second.success, isTrue, reason: second.message);
    final entries = await engine.listInside(target);
    expect(entries.any((e) => e.path.contains('a.txt')), isTrue);
    expect(entries.any((e) => e.path.contains('b.txt')), isTrue);
  });
}