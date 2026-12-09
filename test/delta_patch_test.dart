import 'dart:convert';
import 'dart:typed_data';

import 'package:archive7/core/crypto/a7_digest.dart';
import 'package:archive7/core/update/delta_patch.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Uint8List sample(int length, [int seed = 0]) => Uint8List.fromList(
        List<int>.generate(length, (i) => (i * 31 + seed) % 251),
      );

  test('增量补丁：往返重建与压缩效果', () {
    final oldBytes = sample(8192);
    final newList = <int>[...oldBytes, ...sample(2048, 9)];
    newList.setRange(4096, 5120, sample(1024, 7));
    final newBytes = Uint8List.fromList(newList);

    final patch = DeltaPatch.create(oldBytes, newBytes, blockSize: 1024);
    expect(patch, isNotNull);
    expect(patch!.length, lessThan(newBytes.length));
    expect(DeltaPatch.apply(oldBytes, patch), newBytes);
  });

  test('相同文件不生成补丁', () {
    final data = sample(4096);
    expect(DeltaPatch.create(data, data, blockSize: 1024), isNull);
  });

  test('损坏或基准不匹配的补丁被拒绝', () {
    final oldBytes = sample(8192);
    final newList = <int>[...oldBytes];
    newList.setRange(2048, 3072, sample(1024, 3));
    final newBytes = Uint8List.fromList(newList);
    final patch = DeltaPatch.create(oldBytes, newBytes, blockSize: 1024)!;

    final corrupted = Uint8List.fromList(patch);
    corrupted[0] = 0x58; // 破坏 magic
    expect(() => DeltaPatch.apply(oldBytes, corrupted), throwsA(isA<Exception>()));
    expect(
      () => DeltaPatch.apply(sample(8192, 99), patch),
      throwsA(isA<Exception>()),
    );
  });

  test('DLT2 头标识与 32 位索引：生成与重建正确', () {
    final oldBytes = sample(8192);
    final newBytes = Uint8List.fromList([
      ...oldBytes.sublist(0, 4096),
      ...sample(4096, 77),
    ]);
    final patch = DeltaPatch.create(oldBytes, newBytes, blockSize: 1024)!;
    expect(utf8.decode(patch.sublist(0, 6)), 'A7DLT2');
    final rebuilt = DeltaPatch.apply(oldBytes, patch);
    expect(rebuilt, newBytes);
  });

  test('DLT1 旧补丁仍可应用（16 位索引）', () {
    // 用与 DLT1 相同的格式手工构造一个只含插入操作的补丁：
    // header = magic\nblockSize\noldLen\nnewLen\nopCount\noldSha\n
    // body: op=1, 4 字节长度, 数据
    const blockSize = 1024;
    final oldBytes = sample(blockSize);
    // 新文件 = 旧块复制两次，补丁里两条 op=0（复制索引 0）。
    final newBytes = Uint8List.fromList([...oldBytes, ...oldBytes]);
    final sha = A7Digest.sha256(oldBytes);
    final header = utf8.encode(
      'A7DLT1\n$blockSize\n${oldBytes.length}\n${newBytes.length}\n2\n$sha\n',
    );
    final body = BytesBuilder()
      ..addByte(0)
      ..addByte(0)
      ..addByte(0)
      ..addByte(0)
      ..addByte(0)
      ..addByte(0);
    final patch = Uint8List.fromList([...header, ...body.takeBytes()]);
    expect(DeltaPatch.apply(oldBytes, patch), newBytes);
  });
}
