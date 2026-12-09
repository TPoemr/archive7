/// 纯 Dart 摘要实现（无外部依赖、无 exec、跨平台可用）。
///
/// 用途：为无法调用 7-Zip 子进程的平台（HarmonyOS FFI 引擎、Web 降级）
/// 提供真实的 CRC32 / MD5 / SHA-1 / SHA-256 计算。
/// 桌面端优先用 7-Zip 子进程（更快），此处作为可信回退。
library;

import 'dart:io';

import 'package:crypto/crypto.dart' as ccrypto;

class A7Digest {
  const A7Digest._();

  /// 按请求的算法计算摘要；未知算法被忽略。
  static Map<String, String> compute(List<int> bytes, List<String> algorithms) {
    final out = <String, String>{};
    final wanted = algorithms.map(_normalize).toSet();
    // _normalize 会去掉 '-'，因此这里统一用规范化后的键名。
    if (wanted.contains('CRC32')) out['CRC32'] = crc32(bytes);
    if (wanted.contains('MD5')) out['MD5'] = md5(bytes);
    if (wanted.contains('SHA1')) out['SHA-1'] = sha1(bytes);
    if (wanted.contains('SHA256')) out['SHA-256'] = sha256(bytes);
    return out;
  }

  /// 流式按请求算法计算文件摘要，内存恒定（64 KiB 分块）。
  ///
  /// 供 FFI / 纯 Dart 引擎在无法调用外部哈希工具时使用：
  /// 大文件（GB 级）不会像 [compute] 那样把整个文件读进堆内存导致 OOM。
  /// CRC32 用本文件的 [A7Crc32]，其余用 `crypto` 包的流式 Hash。
  static Future<Map<String, String>> computeFile(
    String path,
    List<String> algorithms, {
    int chunkSize = 64 * 1024,
  }) async {
    final out = <String, String>{};
    final wanted = algorithms.map(_normalize).toSet();

    // crypto 单例 Hash 的 startChunkedConversion 返回独立 sink；
    // Digest 由各自的 _DigestSink 收集，互不污染。
    // _normalize 会把 '-' 去掉，因此这里用规范化后的键名判断。
    final md5Collector = wanted.contains('MD5') ? _DigestSink() : null;
    final sha1Collector = wanted.contains('SHA1') ? _DigestSink() : null;
    final sha256Collector = wanted.contains('SHA256') ? _DigestSink() : null;
    final md5Sink = md5Collector == null
        ? null
        : ccrypto.md5.startChunkedConversion(md5Collector);
    final sha1Sink = sha1Collector == null
        ? null
        : ccrypto.sha1.startChunkedConversion(sha1Collector);
    final sha256Sink = sha256Collector == null
        ? null
        : ccrypto.sha256.startChunkedConversion(sha256Collector);
    final crc = wanted.contains('CRC32') ? A7Crc32() : null;

    final file = File(path);
    if (!await file.exists()) return out;
    await for (final chunk in file.openRead()) {
      md5Sink?.add(chunk);
      sha1Sink?.add(chunk);
      sha256Sink?.add(chunk);
      crc?.update(chunk);
    }
    md5Sink?.close();
    sha1Sink?.close();
    sha256Sink?.close();

    if (md5Collector?.digest != null) out['MD5'] = md5Collector!.digest!;
    if (sha1Collector?.digest != null) out['SHA-1'] = sha1Collector!.digest!;
    if (sha256Collector?.digest != null) {
      out['SHA-256'] = sha256Collector!.digest!;
    }
    if (crc != null) out['CRC32'] = crc.finish();
    return out;
  }

  static String _normalize(String a) {
    final v = a.trim().toUpperCase().replaceAll('-', '');
    return switch (v) {
      'CRC' => 'CRC32',
      'SHA' => 'SHA256',
      _ => v,
    };
  }

  /// CRC32（IEEE 多项式，与 ZIP/7z 一致）。
  static String crc32(List<int> data) {
    var crc = 0xFFFFFFFF;
    for (final byte in data) {
      crc ^= byte & 0xFF;
      for (var i = 0; i < 8; i++) {
        crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB88320 : crc >> 1;
      }
    }
    return ((crc ^ 0xFFFFFFFF) & 0xFFFFFFFF)
        .toRadixString(16)
        .toUpperCase()
        .padLeft(8, '0');
  }

  static String md5(List<int> input) {
    final bytes = _pad(input, littleEndianLength: true);
    var a0 = 0x67452301, b0 = 0xEFCDAB89, c0 = 0x98BADCFE, d0 = 0x10325476;
    for (var off = 0; off < bytes.length; off += 64) {
      final m = List<int>.filled(16, 0);
      for (var i = 0; i < 16; i++) {
        m[i] = bytes[off + i * 4] |
            (bytes[off + i * 4 + 1] << 8) |
            (bytes[off + i * 4 + 2] << 16) |
            (bytes[off + i * 4 + 3] << 24);
      }
      var a = a0, b = b0, c = c0, d = d0;
      for (var i = 0; i < 64; i++) {
        late final int f;
        late final int g;
        if (i < 16) {
          f = (b & c) | ((~b) & d);
          g = i;
        } else if (i < 32) {
          f = (d & b) | ((~d) & c);
          g = (5 * i + 1) & 15;
        } else if (i < 48) {
          f = b ^ c ^ d;
          g = (3 * i + 5) & 15;
        } else {
          f = (c ^ (b | (~d))) & 0xFFFFFFFF;
          g = (7 * i) & 15;
        }
        final tmp = d;
        d = c;
        c = b;
        b = (b + _rotl((a + f + _md5K[i] + m[g]) & 0xFFFFFFFF, _md5S[i])) &
            0xFFFFFFFF;
        a = tmp;
      }
      a0 = (a0 + a) & 0xFFFFFFFF;
      b0 = (b0 + b) & 0xFFFFFFFF;
      c0 = (c0 + c) & 0xFFFFFFFF;
      d0 = (d0 + d) & 0xFFFFFFFF;
    }
    return _hexLE(a0) + _hexLE(b0) + _hexLE(c0) + _hexLE(d0);
  }

  static String sha1(List<int> input) {
    final bytes = _pad(input, littleEndianLength: false);
    var h0 = 0x67452301, h1 = 0xEFCDAB89, h2 = 0x98BADCFE;
    var h3 = 0x10325476, h4 = 0xC3D2E1F0;
    for (var off = 0; off < bytes.length; off += 64) {
      final w = List<int>.filled(80, 0);
      for (var i = 0; i < 16; i++) {
        w[i] = (bytes[off + i * 4] << 24) |
            (bytes[off + i * 4 + 1] << 16) |
            (bytes[off + i * 4 + 2] << 8) |
            bytes[off + i * 4 + 3];
      }
      for (var i = 16; i < 80; i++) {
        w[i] = _rotl(w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16], 1);
      }
      var a = h0, b = h1, c = h2, d = h3, e = h4;
      for (var i = 0; i < 80; i++) {
        late final int f;
        late final int k;
        if (i < 20) {
          f = (b & c) | ((~b) & d);
          k = 0x5A827999;
        } else if (i < 40) {
          f = b ^ c ^ d;
          k = 0x6ED9EBA1;
        } else if (i < 60) {
          f = (b & c) | (b & d) | (c & d);
          k = 0x8F1BBCDC;
        } else {
          f = b ^ c ^ d;
          k = 0xCA62C1D6;
        }
        final temp = _rotl(a, 5) + f + e + k + w[i];
        e = d;
        d = c;
        c = _rotl(b, 30);
        b = a;
        a = temp & 0xFFFFFFFF;
      }
      h0 = (h0 + a) & 0xFFFFFFFF;
      h1 = (h1 + b) & 0xFFFFFFFF;
      h2 = (h2 + c) & 0xFFFFFFFF;
      h3 = (h3 + d) & 0xFFFFFFFF;
      h4 = (h4 + e) & 0xFFFFFFFF;
    }
    return _hexBE(h0) + _hexBE(h1) + _hexBE(h2) + _hexBE(h3) + _hexBE(h4);
  }

  static String sha256(List<int> input) {
    final bytes = _pad(input, littleEndianLength: false);
    final h = <int>[
      0x6A09E667,
      0xBB67AE85,
      0x3C6EF372,
      0xA54FF53A,
      0x510E527F,
      0x9B05688C,
      0x1F83D9AB,
      0x5BE0CD19,
    ];
    for (var off = 0; off < bytes.length; off += 64) {
      final w = List<int>.filled(64, 0);
      for (var i = 0; i < 16; i++) {
        w[i] = (bytes[off + i * 4] << 24) |
            (bytes[off + i * 4 + 1] << 16) |
            (bytes[off + i * 4 + 2] << 8) |
            bytes[off + i * 4 + 3];
      }
      for (var i = 16; i < 64; i++) {
        final s0 =
            _rotr(w[i - 15], 7) ^ _rotr(w[i - 15], 18) ^ (w[i - 15] >> 3);
        final s1 = _rotr(w[i - 2], 17) ^ _rotr(w[i - 2], 19) ^ (w[i - 2] >> 10);
        w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & 0xFFFFFFFF;
      }
      var a = h[0], b = h[1], c = h[2], d = h[3];
      var e = h[4], f = h[5], g = h[6], hh = h[7];
      for (var i = 0; i < 64; i++) {
        final s1 = _rotr(e, 6) ^ _rotr(e, 11) ^ _rotr(e, 25);
        final ch = (e & f) ^ ((~e) & g);
        final t1 = (hh + s1 + ch + _sha256K[i] + w[i]) & 0xFFFFFFFF;
        final s0 = _rotr(a, 2) ^ _rotr(a, 13) ^ _rotr(a, 22);
        final maj = (a & b) ^ (a & c) ^ (b & c);
        final t2 = (s0 + maj) & 0xFFFFFFFF;
        hh = g;
        g = f;
        f = e;
        e = (d + t1) & 0xFFFFFFFF;
        d = c;
        c = b;
        b = a;
        a = (t1 + t2) & 0xFFFFFFFF;
      }
      h[0] = (h[0] + a) & 0xFFFFFFFF;
      h[1] = (h[1] + b) & 0xFFFFFFFF;
      h[2] = (h[2] + c) & 0xFFFFFFFF;
      h[3] = (h[3] + d) & 0xFFFFFFFF;
      h[4] = (h[4] + e) & 0xFFFFFFFF;
      h[5] = (h[5] + f) & 0xFFFFFFFF;
      h[6] = (h[6] + g) & 0xFFFFFFFF;
      h[7] = (h[7] + hh) & 0xFFFFFFFF;
    }
    return h.map(_hexBE).join();
  }

  static List<int> _pad(List<int> input, {required bool littleEndianLength}) {
    final bytes = <int>[...input];
    final bitLen = input.length * 8;
    bytes.add(0x80);
    while (bytes.length % 64 != 56) {
      bytes.add(0);
    }
    for (var i = 0; i < 8; i++) {
      final shift = littleEndianLength ? 8 * i : 8 * (7 - i);
      bytes.add((bitLen >> shift) & 0xFF);
    }
    return bytes;
  }

  static int _rotl(int x, int n) => ((x << n) | (x >> (32 - n))) & 0xFFFFFFFF;

  static int _rotr(int x, int n) => ((x >> n) | (x << (32 - n))) & 0xFFFFFFFF;

  static String _hexLE(int v) => [0, 8, 16, 24]
      .map((s) => ((v >> s) & 0xFF).toRadixString(16).padLeft(2, '0'))
      .join();

  static String _hexBE(int v) => [24, 16, 8, 0]
      .map((s) => ((v >> s) & 0xFF).toRadixString(16).padLeft(2, '0'))
      .join();

  static const _md5K = <int>[
    0xd76aa478,
    0xe8c7b756,
    0x242070db,
    0xc1bdceee,
    0xf57c0faf,
    0x4787c62a,
    0xa8304613,
    0xfd469501,
    0x698098d8,
    0x8b44f7af,
    0xffff5bb1,
    0x895cd7be,
    0x6b901122,
    0xfd987193,
    0xa679438e,
    0x49b40821,
    0xf61e2562,
    0xc040b340,
    0x265e5a51,
    0xe9b6c7aa,
    0xd62f105d,
    0x02441453,
    0xd8a1e681,
    0xe7d3fbc8,
    0x21e1cde6,
    0xc33707d6,
    0xf4d50d87,
    0x455a14ed,
    0xa9e3e905,
    0xfcefa3f8,
    0x676f02d9,
    0x8d2a4c8a,
    0xfffa3942,
    0x8771f681,
    0x6d9d6122,
    0xfde5380c,
    0xa4beea44,
    0x4bdecfa9,
    0xf6bb4b60,
    0xbebfbc70,
    0x289b7ec6,
    0xeaa127fa,
    0xd4ef3085,
    0x04881d05,
    0xd9d4d039,
    0xe6db99e5,
    0x1fa27cf8,
    0xc4ac5665,
    0xf4292244,
    0x432aff97,
    0xab9423a7,
    0xfc93a039,
    0x655b59c3,
    0x8f0ccc92,
    0xffeff47d,
    0x85845dd1,
    0x6fa87e4f,
    0xfe2ce6e0,
    0xa3014314,
    0x4e0811a1,
    0xf7537e82,
    0xbd3af235,
    0x2ad7d2bb,
    0xeb86d391,
  ];

  static const _md5S = <int>[
    7,
    12,
    17,
    22,
    7,
    12,
    17,
    22,
    7,
    12,
    17,
    22,
    7,
    12,
    17,
    22,
    5,
    9,
    14,
    20,
    5,
    9,
    14,
    20,
    5,
    9,
    14,
    20,
    5,
    9,
    14,
    20,
    4,
    11,
    16,
    23,
    4,
    11,
    16,
    23,
    4,
    11,
    16,
    23,
    4,
    11,
    16,
    23,
    6,
    10,
    15,
    21,
    6,
    10,
    15,
    21,
    6,
    10,
    15,
    21,
    6,
    10,
    15,
    21,
  ];

  static const _sha256K = <int>[
    0x428a2f98,
    0x71374491,
    0xb5c0fbcf,
    0xe9b5dba5,
    0x3956c25b,
    0x59f111f1,
    0x923f82a4,
    0xab1c5ed5,
    0xd807aa98,
    0x12835b01,
    0x243185be,
    0x550c7dc3,
    0x72be5d74,
    0x80deb1fe,
    0x9bdc06a7,
    0xc19bf174,
    0xe49b69c1,
    0xefbe4786,
    0x0fc19dc6,
    0x240ca1cc,
    0x2de92c6f,
    0x4a7484aa,
    0x5cb0a9dc,
    0x76f988da,
    0x983e5152,
    0xa831c66d,
    0xb00327c8,
    0xbf597fc7,
    0xc6e00bf3,
    0xd5a79147,
    0x06ca6351,
    0x14292967,
    0x27b70a85,
    0x2e1b2138,
    0x4d2c6dfc,
    0x53380d13,
    0x650a7354,
    0x766a0abb,
    0x81c2c92e,
    0x92722c85,
    0xa2bfe8a1,
    0xa81a664b,
    0xc24b8b70,
    0xc76c51a3,
    0xd192e819,
    0xd6990624,
    0xf40e3585,
    0x106aa070,
    0x19a4c116,
    0x1e376c08,
    0x2748774c,
    0x34b0bcb5,
    0x391c0cb3,
    0x4ed8aa4a,
    0x5b9cca4f,
    0x682e6ff3,
    0x748f82ee,
    0x78a5636f,
    0x84c87814,
    0x8cc70208,
    0x90befffa,
    0xa4506ceb,
    0xbef9a3f7,
    0xc67178f2,
  ];
}

/// 流式 CRC32，计算大文件时不把全部内容读入内存。
class A7Crc32 {
  int _crc = 0xFFFFFFFF;

  void update(List<int> bytes) {
    var crc = _crc;
    for (final byte in bytes) {
      crc ^= byte & 0xFF;
      for (var i = 0; i < 8; i++) {
        crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB88320 : crc >> 1;
      }
    }
    _crc = crc;
  }

  String finish() => ((_crc ^ 0xFFFFFFFF) & 0xFFFFFFFF)
      .toRadixString(16)
      .toUpperCase()
      .padLeft(8, '0');
}

/// 收集 crypto 包流式摘要的最终 [Digest]。
class _DigestSink implements Sink<ccrypto.Digest> {
  ccrypto.Digest? _value;

  String? get digest => _value?.toString();

  @override
  void add(ccrypto.Digest data) => _value = data;

  @override
  void close() {}
}
