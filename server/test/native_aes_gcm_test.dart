import 'dart:typed_data';

import 'package:archive7_server/src/storage/native_aes_gcm.dart';
import 'package:cryptography/cryptography.dart';
import 'package:test/test.dart';

void main() {
  final native = NativeAesGcm.create();

  test('native AES-256-GCM matches the NIST empty-message vector', () async {
    if (native == null) return;
    final encrypted = native.encrypt(
      plaintext: Uint8List(0),
      key: Uint8List(32),
      nonce: Uint8List(12),
      aad: const [],
    );
    expect(encrypted, hasLength(28));
    expect(
      encrypted
          .sublist(12)
          .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
          .join(),
      '530f8afbc74536b9a963b4f1c4cb738b',
    );
    expect(
        native
            .decrypt(ciphertext: encrypted, key: Uint8List(32), aad: const []),
        isEmpty);
  });

  test('native and Dart AES-GCM implementations interoperate', () async {
    if (native == null) return;
    final key = Uint8List.fromList(List<int>.generate(32, (i) => i + 1));
    final nonce = Uint8List.fromList(List<int>.generate(12, (i) => 100 + i));
    final plaintext =
        Uint8List.fromList(List<int>.generate(4096, (i) => i % 251));
    const aad = [1, 3, 5, 7];
    final nativeCiphertext = native.encrypt(
      plaintext: plaintext,
      key: key,
      nonce: nonce,
      aad: aad,
    );
    final dartBox = SecretBox(
      Uint8List.sublistView(nativeCiphertext, 12, nativeCiphertext.length - 16),
      nonce: nonce,
      mac: Mac(Uint8List.sublistView(
          nativeCiphertext, nativeCiphertext.length - 16)),
    );
    final dartPlaintext = await AesGcm.with256bits().decrypt(
      dartBox,
      secretKey: SecretKey(key),
      aad: aad,
    );
    expect(dartPlaintext, plaintext);

    final dartBoxEncrypted = await AesGcm.with256bits().encrypt(
      plaintext,
      secretKey: SecretKey(key),
      nonce: nonce,
      aad: aad,
    );
    final dartCiphertext = Uint8List.fromList([
      ...nonce,
      ...dartBoxEncrypted.cipherText,
      ...dartBoxEncrypted.mac.bytes,
    ]);
    expect(native.decrypt(ciphertext: dartCiphertext, key: key, aad: aad),
        plaintext);
  });
}
