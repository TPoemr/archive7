// Ed25519 签名验证（RFC 8032）。
//
// 为什么自己实现而不是引第三方包：
// - 只需要**验签**，不需要签名与密钥生成，全部逻辑约 200 行；
// - 项目已有自研 A7Digest 的先例，验签代码可以离线审计；
// - 避免为单一用途引入 pointycastle 这样的大依赖（会显著增大安装包）。
//
// 安全约束：
// - 任何格式错误、长度不符、坐标非法都返回 false，绝不「失败即通过」；
// - 使用 BigInt 做模运算，正确性优先于极致性能；
// - 严格按 RFC 8032 检查点的规范编码，拒绝非规范坐标（防可延展性）。

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;

import 'a7_digest.dart';

/// Ed25519 验签结果。
class Ed25519VerifyResult {
  const Ed25519VerifyResult.ok() : error = null;
  const Ed25519VerifyResult.fail(this.error);

  final String? error;
  bool get ok => error == null;
}

/// 最小可用的 Ed25519 验签器。
class Ed25519 {
  const Ed25519._();

  // ---- 曲线参数（RFC 8032 §5.1）----
  static final BigInt _p = (BigInt.one << 255) - BigInt.from(19);
  static final BigInt _l = (BigInt.one << 252) +
      BigInt.parse('27742317777372353535851937790883648493');
  static final BigInt _d = BigInt.parse(
    '37095705934669439343138083508754565189542113879843219016388785533085940283555',
  );
  // sqrt(-1) mod p
  static final BigInt _sqrtM1 = BigInt.parse(
    '19681161376707505956807079304988542015446066515923890162744021073123829784752',
  );

  // ---- 曲线算术（扩展坐标，避免每次求逆）----
  //
  // 点用 (X, Y, Z, T) 表示，满足 x = X/Z, y = Y/Z, x*y = T/Z。

  static List<BigInt> _identity() => [
        BigInt.zero,
        BigInt.one,
        BigInt.one,
        BigInt.zero,
      ];

  static BigInt _mod(BigInt a) {
    final r = a % _p;
    return r.isNegative ? r + _p : r;
  }

  static BigInt _modL(BigInt a) {
    final r = a % _l;
    return r.isNegative ? r + _l : r;
  }

  static BigInt _inv(BigInt a) {
    // p 是素数；用 Fermat 小定理求逆：a^(p-2) mod p。
    var result = BigInt.one;
    var base = _mod(a);
    var exp = _p - BigInt.two;
    while (exp > BigInt.zero) {
      if (exp.isOdd) result = _mod(result * base);
      base = _mod(base * base);
      exp >>= 1;
    }
    return result;
  }

  static BigInt _pow(BigInt base, BigInt exp) {
    var result = BigInt.one;
    var b = _mod(base);
    var e = exp;
    while (e > BigInt.zero) {
      if (e.isOdd) result = _mod(result * b);
      b = _mod(b * b);
      e >>= 1;
    }
    return result;
  }

  static List<BigInt> _add(List<BigInt> p, List<BigInt> q) {
    final a = _mod((p[1] - p[0]) * (q[1] - q[0]));
    final b = _mod((p[1] + p[0]) * (q[1] + q[0]));
    final c = _mod(BigInt.two * p[3] * q[3] * _d);
    final dd = _mod(BigInt.two * p[2] * q[2]);
    final e = b - a;
    final f = dd - c;
    final g = dd + c;
    final h = b + a;
    return [
      _mod(e * f),
      _mod(g * h),
      _mod(f * g),
      _mod(e * h),
    ];
  }

  static List<BigInt> _double(List<BigInt> p) {
    final a = _mod(p[0] * p[0]);
    final b = _mod(p[1] * p[1]);
    final c = _mod(BigInt.two * p[2] * p[2]);
    final h = a + b;
    final e = _mod(h - (p[0] + p[1]) * (p[0] + p[1]));
    final g = a - b;
    final f = c + g;
    return [
      _mod(e * f),
      _mod(g * h),
      _mod(f * g),
      _mod(e * h),
    ];
  }

  static List<BigInt> _mul(List<BigInt> p, BigInt scalar) {
    var result = _identity();
    var base = p;
    var k = scalar;
    while (k > BigInt.zero) {
      if (k.isOdd) result = _add(result, base);
      base = _double(base);
      k >>= 1;
    }
    return result;
  }

  /// 基点 B。
  static final List<BigInt> _basePoint = _recoverBasePoint();

  static List<BigInt> _recoverBasePoint() {
    // B 的 y = 4/5 mod p，x 取偶数值（RFC 8032 §5.1）。
    final y = _mod(BigInt.from(4) * _inv(BigInt.from(5)));
    final x = _recoverX(y, 0);
    return [x, y, BigInt.one, _mod(x * y)];
  }

  /// 由 y 与符号位恢复 x。
  static BigInt _recoverX(BigInt y, int sign) {
    final y2 = _mod(y * y);
    final num = _mod(y2 - BigInt.one);
    final den = _mod(_d * y2 + BigInt.one);
    final x2 = _mod(num * _inv(den));
    if (x2 == BigInt.zero) {
      if (sign != 0) throw const FormatException('x 为零但符号位为 1');
      return BigInt.zero;
    }
    // p ≡ 5 (mod 8)：x = x2^((p+3)/8)
    var x = _pow(x2, (_p + BigInt.from(3)) >> 3);
    if (_mod(x * x - x2) != BigInt.zero) {
      x = _mod(x * _sqrtM1);
    }
    if (_mod(x * x - x2) != BigInt.zero) {
      throw const FormatException('点不在曲线上');
    }
    // 规范编码要求 x 的奇偶与符号位一致。
    if (x.isOdd != (sign == 1)) {
      x = _mod(_p - x);
    }
    return x;
  }

  /// 解码 32 字节压缩点。
  static List<BigInt>? _decodePoint(Uint8List bytes) {
    if (bytes.length != 32) return null;
    final data = Uint8List.fromList(bytes);
    final sign = (data[31] >> 7) & 1;
    data[31] &= 0x7F;
    final y = _leToBigInt(data);
    if (y >= _p) return null; // 非规范编码
    try {
      final x = _recoverX(y, sign);
      return [x, y, BigInt.one, _mod(x * y)];
    } on FormatException {
      return null;
    }
  }

  static List<int> _pointToBytes(List<BigInt> p) {
    final zInv = _inv(p[2]);
    final x = _mod(p[0] * zInv);
    final y = _mod(p[1] * zInv);
    final out = _bigIntToLe(y, 32);
    if (x.isOdd) out[31] |= 0x80;
    return out;
  }

  static BigInt _leToBigInt(List<int> bytes) {
    var result = BigInt.zero;
    for (var i = bytes.length - 1; i >= 0; i--) {
      result = (result << 8) | BigInt.from(bytes[i]);
    }
    return result;
  }

  static Uint8List _bigIntToLe(BigInt value, int length) {
    final out = Uint8List(length);
    var v = value;
    for (var i = 0; i < length; i++) {
      out[i] = (v & BigInt.from(0xFF)).toInt();
      v >>= 8;
    }
    return out;
  }

  static bool _pointsEqual(List<BigInt> a, List<BigInt> b) {
    // 比较仿射坐标，避免 Z 不同导致误判。
    final zaInv = _inv(a[2]);
    final zbInv = _inv(b[2]);
    final ax = _mod(a[0] * zaInv);
    final ay = _mod(a[1] * zaInv);
    final bx = _mod(b[0] * zbInv);
    final by = _mod(b[1] * zbInv);
    return ax == bx && ay == by;
  }

  // ---- 公开 API ----

  /// 验证 [signature] 是否为 [publicKey] 对 [message] 的合法签名。
  ///
  /// [signature] 与 [publicKey] 均为 64 / 32 字节。任何异常都视为验签失败。
  static Ed25519VerifyResult verify({
    required Uint8List message,
    required Uint8List signature,
    required Uint8List publicKey,
  }) {
    if (publicKey.length != 32) {
      return const Ed25519VerifyResult.fail('公钥长度必须是 32 字节');
    }
    if (signature.length != 64) {
      return const Ed25519VerifyResult.fail('签名长度必须是 64 字节');
    }
    final a = _decodePoint(publicKey);
    if (a == null) {
      return const Ed25519VerifyResult.fail('公钥不是合法的曲线点');
    }
    final rBytes = Uint8List.sublistView(signature, 0, 32);
    final sBytes = Uint8List.sublistView(signature, 32, 64);
    final r = _decodePoint(rBytes);
    if (r == null) {
      return const Ed25519VerifyResult.fail('签名 R 分量不是合法的曲线点');
    }
    final s = _leToBigInt(sBytes);
    // S 必须 < L，否则签名可延展。
    if (s >= _l) {
      return const Ed25519VerifyResult.fail('签名 S 分量超出曲线阶');
    }

    // k = SHA-512(R || A || M) mod L
    final hashInput = BytesBuilder()
      ..add(rBytes)
      ..add(publicKey)
      ..add(message);
    final digest = crypto.sha512.convert(hashInput.toBytes()).bytes;
    final k = _modL(_leToBigInt(digest));

    // 检查 [S]B == R + [k]A
    final sb = _mul(_basePoint, s);
    final ka = _mul(a, k);
    final rhs = _add(r, ka);
    if (!_pointsEqual(sb, rhs)) {
      return const Ed25519VerifyResult.fail('签名与公钥/内容不匹配');
    }
    return const Ed25519VerifyResult.ok();
  }

  /// 从文件流式验签（推荐大产物使用）。
  static Future<Ed25519VerifyResult> verifyFromFile({
    required String path,
    required Uint8List signature,
    required Uint8List publicKey,
  }) async {
    if (publicKey.length != 32) {
      return const Ed25519VerifyResult.fail('公钥长度必须是 32 字节');
    }
    if (signature.length != 64) {
      return const Ed25519VerifyResult.fail('签名长度必须是 64 字节');
    }
    final a = _decodePoint(publicKey);
    if (a == null) {
      return const Ed25519VerifyResult.fail('公钥不是合法的曲线点');
    }
    final rBytes = Uint8List.sublistView(signature, 0, 32);
    final sBytes = Uint8List.sublistView(signature, 32, 64);
    final r = _decodePoint(rBytes);
    if (r == null) {
      return const Ed25519VerifyResult.fail('签名 R 分量不是合法的曲线点');
    }
    final s = _leToBigInt(sBytes);
    if (s >= _l) {
      return const Ed25519VerifyResult.fail('签名 S 分量超出曲线阶');
    }

    final collector = _DigestCollector();
    final sink = crypto.sha512.startChunkedConversion(collector);
    sink.add(rBytes);
    sink.add(publicKey);
    final file = File(path);
    if (!await file.exists()) {
      return const Ed25519VerifyResult.fail('待验签文件不存在');
    }
    await for (final chunk in file.openRead()) {
      sink.add(chunk);
    }
    sink.close();
    final digest = collector.bytes;
    if (digest == null) {
      return const Ed25519VerifyResult.fail('摘要计算失败');
    }
    return _verifyWithK(a, r, s, _leToBigInt(digest));
  }

  /// 已知 k 时完成剩余曲线校验（[S]B == R + [k]A）。
  static Ed25519VerifyResult _verifyWithK(
    List<BigInt> a,
    List<BigInt> r,
    BigInt s,
    BigInt digest,
  ) {
    final k = _modL(digest);
    final sb = _mul(_basePoint, s);
    final ka = _mul(a, k);
    final rhs = _add(r, ka);
    if (!_pointsEqual(sb, rhs)) {
      return const Ed25519VerifyResult.fail('签名与公钥/内容不匹配');
    }
    return const Ed25519VerifyResult.ok();
  }

  /// 便捷入口：接受十六进制或 base64 字符串。
  static Ed25519VerifyResult verifyEncoded({
    required List<int> message,
    required String signature,
    required String publicKey,
  }) {
    final sigBytes = _decodeKey(signature);
    if (sigBytes == null) {
      return const Ed25519VerifyResult.fail('签名不是合法的十六进制或 Base64');
    }
    final keyBytes = _decodeKey(publicKey);
    if (keyBytes == null) {
      return const Ed25519VerifyResult.fail('公钥不是合法的十六进制或 Base64');
    }
    return verify(
      message: Uint8List.fromList(message),
      signature: sigBytes,
      publicKey: keyBytes,
    );
  }

  /// 解码十六进制（64/128 位）或 Base64 字符串。
  static Uint8List? _decodeKey(String raw) {
    final text = raw.trim().replaceAll(RegExp(r'\s'), '');
    if (text.isEmpty) return null;
    if (RegExp(r'^[0-9a-fA-F]+$').hasMatch(text) && text.length.isEven) {
      return _hexToBytes(text);
    }
    try {
      return Uint8List.fromList(base64.decode(base64.normalize(text)));
    } catch (_) {
      return null;
    }
  }

  static Uint8List _hexToBytes(String hex) {
    final out = Uint8List(hex.length ~/ 2);
    for (var i = 0; i < out.length; i++) {
      out[i] = int.parse(hex.substring(i * 2, i * 2 + 2), radix: 16);
    }
    return out;
  }

  /// 由 32 字节种子派生公钥（仅用于测试与工具，应用内不生成密钥）。
  static Uint8List derivePublicKey(Uint8List seed) {
    if (seed.length != 32) {
      throw const FormatException('种子必须是 32 字节');
    }
    final h = crypto.sha512.convert(seed).bytes;
    final a = Uint8List.fromList(h.sublist(0, 32));
    a[0] &= 248;
    a[31] &= 127;
    a[31] |= 64;
    final scalar = _leToBigInt(a);
    final point = _mul(_basePoint, scalar);
    return Uint8List.fromList(_pointToBytes(point));
  }

  /// 用 32 字节种子对消息签名（仅用于测试与自检，运行时不使用）。
  static Uint8List sign({
    required Uint8List message,
    required Uint8List seed,
  }) {
    if (seed.length != 32) {
      throw const FormatException('种子必须是 32 字节');
    }
    final h = crypto.sha512.convert(seed).bytes;
    final a = Uint8List.fromList(h.sublist(0, 32));
    a[0] &= 248;
    a[31] &= 127;
    a[31] |= 64;
    final scalar = _leToBigInt(a);
    final prefix = h.sublist(32, 64);
    final publicKey = derivePublicKey(seed);

    final rInput = BytesBuilder()
      ..add(prefix)
      ..add(message);
    final r = _modL(
      _leToBigInt(crypto.sha512.convert(rInput.toBytes()).bytes),
    );
    final rPoint = _mul(_basePoint, r);
    final rBytes = Uint8List.fromList(_pointToBytes(rPoint));

    final kInput = BytesBuilder()
      ..add(rBytes)
      ..add(publicKey)
      ..add(message);
    final k = _modL(
      _leToBigInt(crypto.sha512.convert(kInput.toBytes()).bytes),
    );
    final s = _modL(r + k * scalar);
    return Uint8List.fromList([
      ...rBytes,
      ..._bigIntToLe(s, 32),
    ]);
  }
}

/// 常用摘要的十六进制辅助（供更新包校验复用）。
String a7Sha256Hex(List<int> bytes) => A7Digest.sha256(bytes);

/// 收集 crypto 包流式 SHA-512 的最终 Digest。
class _DigestCollector implements Sink<crypto.Digest> {
  crypto.Digest? _value;

  List<int>? get bytes => _value?.bytes;

  @override
  void add(crypto.Digest data) => _value = data;

  @override
  void close() {}
}
