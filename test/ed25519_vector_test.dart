import 'dart:convert';
import 'dart:typed_data';

import 'package:archive7/core/crypto/ed25519.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List hex(String s) {
  final out = Uint8List(s.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    out[i] = int.parse(s.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}

void main() {
  group('Ed25519 RFC 8032 测试向量', () {
    test('测试 1：空消息', () {
      final seed = hex('9d61b19deffd5a60ba844af492ec2cc4'
          '4449c5697b326919703bac031cae7f60');
      final pub = hex('d75a980182b10ab7d54bfed3c964073a'
          '0ee172f3daa62325af021a68f707511a');
      final sig = hex('e5564300c360ac729086e2cc806e828a'
          '84877f1eb8e5d974d873e06522490155'
          '5fb8821590a33bacc61e39701cf9b46b'
          'd25bf5f0595bbe24655141438e7a100b');
      expect(Ed25519.derivePublicKey(seed), pub);
      final produced = Ed25519.sign(message: Uint8List(0), seed: seed);
      expect(produced, sig, reason: '签名结果应与 RFC 向量一致');
      final r = Ed25519.verify(
        message: Uint8List(0),
        signature: sig,
        publicKey: pub,
      );
      expect(r.ok, isTrue, reason: r.error);
    });

    test('测试 2：1 字节消息', () {
      final seed = hex('4ccd089b28ff96da9db6c346ec114e0f'
          '5b8a319f35aba624da8cf6ed4fb8a6fb');
      final pub = hex('3d4017c3e843895a92b70aa74d1b7ebc'
          '9c982ccf2ec4968cc0cd55f12af4660c');
      final msg = hex('72');
      final sig = hex('92a009a9f0d4cab8720e820b5f642540'
          'a2b27b5416503f8fb3762223ebdb69da'
          '085ac1e43e15996e458f3613d0f11d8c'
          '387b2eaeb4302aeeb00d291612bb0c00');
      expect(Ed25519.derivePublicKey(seed), pub);
      expect(Ed25519.sign(message: msg, seed: seed), sig);
      final r = Ed25519.verify(message: msg, signature: sig, publicKey: pub);
      expect(r.ok, isTrue, reason: r.error);
    });

    test('测试 3：2 字节消息', () {
      final seed = hex('c5aa8df43f9f837bedb7442f31dcb7b1'
          '66d38535076f094b85ce3a2e0b4458f7');
      final pub = hex('fc51cd8e6218a1a38da47ed00230f058'
          '0816ed13ba3303ac5deb911548908025');
      final msg = hex('af82');
      final sig = hex('6291d657deec24024827e69c3abe01a3'
          '0ce548a284743a445e3680d7db5ac3ac'
          '18ff9b538d16f290ae67f760984dc659'
          '4a7c15e9716ed28dc027beceea1ec40a');
      expect(Ed25519.derivePublicKey(seed), pub);
      expect(Ed25519.sign(message: msg, seed: seed), sig);
      final r = Ed25519.verify(message: msg, signature: sig, publicKey: pub);
      expect(r.ok, isTrue, reason: r.error);
    });
  });

  group('Ed25519 拒绝非法输入', () {
    test('篡改消息后验签失败', () {
      final seed = hex('4ccd089b28ff96da9db6c346ec114e0f'
          '5b8a319f35aba624da8cf6ed4fb8a6fb');
      final pub = Ed25519.derivePublicKey(seed);
      final sig = Ed25519.sign(message: hex('72'), seed: seed);
      final r = Ed25519.verify(
        message: hex('73'),
        signature: sig,
        publicKey: pub,
      );
      expect(r.ok, isFalse);
      expect(r.error, isNotNull);
    });

    test('篡改签名字节后验签失败', () {
      final seed = hex('4ccd089b28ff96da9db6c346ec114e0f'
          '5b8a319f35aba624da8cf6ed4fb8a6fb');
      final pub = Ed25519.derivePublicKey(seed);
      final sig = Ed25519.sign(message: hex('72'), seed: seed);
      final tampered = Uint8List.fromList(sig);
      tampered[0] ^= 0x01;
      expect(
        Ed25519.verify(message: hex('72'), signature: tampered, publicKey: pub).ok,
        isFalse,
      );
    });

    test('长度不符直接失败，不抛异常', () {
      expect(
        Ed25519.verify(
          message: hex('72'),
          signature: Uint8List(63),
          publicKey: Uint8List(32),
        ).ok,
        isFalse,
      );
      expect(
        Ed25519.verify(
          message: hex('72'),
          signature: Uint8List(64),
          publicKey: Uint8List(31),
        ).ok,
        isFalse,
      );
    });

    test('S 分量 >= L 被拒绝（防可延展性）', () {
      final pub = hex('3d4017c3e843895a92b70aa74d1b7ebc'
          '9c982ccf2ec4968cc0cd55f12af4660c');
      final sig = Uint8List(64);
      // S 全 0xFF，显然 >= L。
      for (var i = 32; i < 64; i++) {
        sig[i] = 0xFF;
      }
      final r = Ed25519.verify(
        message: hex('72'),
        signature: sig,
        publicKey: pub,
      );
      expect(r.ok, isFalse);
    });

    test('非曲线点公钥被拒绝', () {
      final bogus = Uint8List(32);
      for (var i = 0; i < 32; i++) {
        bogus[i] = 0xFF;
      }
      final r = Ed25519.verify(
        message: hex('72'),
        signature: Uint8List(64),
        publicKey: bogus,
      );
      expect(r.ok, isFalse);
    });

    test('编码形式：hex 与 base64 都能验签', () {
      final seed = hex('4ccd089b28ff96da9db6c346ec114e0f'
          '5b8a319f35aba624da8cf6ed4fb8a6fb');
      final pub = Ed25519.derivePublicKey(seed);
      final sig = Ed25519.sign(message: hex('72'), seed: seed);
      final msg = hex('72');
      final hexResult = Ed25519.verifyEncoded(
        message: msg,
        signature: sig.map((b) => b.toRadixString(16).padLeft(2, '0')).join(),
        publicKey: pub.map((b) => b.toRadixString(16).padLeft(2, '0')).join(),
      );
      expect(hexResult.ok, isTrue, reason: hexResult.error);
      final b64Result = Ed25519.verifyEncoded(
        message: msg,
        signature: base64.encode(sig),
        publicKey: base64.encode(pub),
      );
      expect(b64Result.ok, isTrue, reason: b64Result.error);
      final badResult = Ed25519.verifyEncoded(
        message: msg,
        signature: '!!!not-a-key!!!',
        publicKey: base64.encode(pub),
      );
      expect(badResult.ok, isFalse);
    });
  });
}
