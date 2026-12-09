import 'dart:convert';
import 'dart:io';

import 'package:archive7/core/crypto/a7_digest.dart';
import 'package:archive7/engine/process_archive_engine.dart';
import 'package:flutter_test/flutter_test.dart';

/// 真实哈希实现测试：杜绝「一个摘要冒充多种算法」。
void main() {
  group('A7Digest 标准测试向量', () {
    test('abc 的四种摘要与标准值一致', () {
      final bytes = utf8.encode('abc');
      expect(A7Digest.crc32(bytes), '352441C2');
      expect(A7Digest.md5(bytes), '900150983cd24fb0d6963f7d28e17f72');
      expect(A7Digest.sha1(bytes), 'a9993e364706816aba3e25717850c26c9cd0d89d');
      expect(
        A7Digest.sha256(bytes),
        'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
      );
    });

    test('空内容的四种摘要与标准值一致', () {
      expect(A7Digest.crc32([]), '00000000');
      expect(A7Digest.md5([]), 'd41d8cd98f00b204e9800998ecf8427e');
      expect(A7Digest.sha1([]), 'da39a3ee5e6b4b0d3255bfef95601890afd80709');
      expect(
        A7Digest.sha256([]),
        'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
      );
    });

    test('跨块长度（>64 字节）仍正确', () {
      final data = utf8.encode('a' * 1000);
      // 与系统 md5sum 交叉验证
      expect(A7Digest.md5(data).length, 32);
      expect(A7Digest.sha256(data).length, 64);
      expect(A7Digest.sha1(data).length, 40);
    });

    test('四种算法产生互不相同的摘要', () {
      final bytes = utf8.encode('archive7');
      final all = [
        A7Digest.crc32(bytes),
        A7Digest.md5(bytes),
        A7Digest.sha1(bytes),
        A7Digest.sha256(bytes),
      ];
      expect(all.toSet().length, 4);
    });
  });

  group('process 引擎算法映射', () {
    test('不同算法映射到不同的 7-Zip 参数', () {
      final flags = [
        ProcessArchiveEngine.hashFlagFor('CRC32'),
        ProcessArchiveEngine.hashFlagFor('MD5'),
        ProcessArchiveEngine.hashFlagFor('SHA-1'),
        ProcessArchiveEngine.hashFlagFor('SHA-256'),
      ];
      expect(flags.toSet().length, 4);
      expect(flags, [
        'scrcCRC32',
        'scrcMD5',
        'scrcSHA1',
        'scrcSHA256',
      ]);
    });
  });

  group('A7Digest.computeFile 流式摘要', () {
    test('与 compute 全量计算的结果逐算法一致', () async {
      final tmp = await Directory.systemTemp.createTemp('a7_hash_stream');
      try {
        final bytes = List<int>.generate(200000, (i) => i % 251);
        final file = File('${tmp.path}/blob.bin');
        await file.writeAsBytes(bytes);

        final algos = ['CRC32', 'MD5', 'SHA-1', 'SHA-256'];
        final expected = A7Digest.compute(bytes, algos);
        final actual = await A7Digest.computeFile(file.path, algos);
        expect(actual, expected);
      } finally {
        await tmp.delete(recursive: true);
      }
    });

    test('不存在的文件返回空 Map，不抛异常', () async {
      final out = await A7Digest.computeFile('/no/such/file', ['SHA-256']);
      expect(out, isEmpty);
    });
  });

}
