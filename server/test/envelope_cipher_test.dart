import 'dart:typed_data';

import 'package:archive7_server/src/storage/envelope_cipher.dart';
import 'package:test/test.dart';

void main() {
  test('KMS wraps data keys and envelope cipher round-trips segments',
      () async {
    final kms =
        LocalDevelopmentKms(Uint8List.fromList(List<int>.filled(32, 7)));
    final generated = await kms.generateDataKey('tenant-a:key-1');
    final unwrapped = await kms.decryptDataKey(
      keyId: generated.keyId,
      wrapped: generated.wrapped,
    );
    expect(unwrapped, generated.plaintext);

    const cipher = EnvelopeCipher();
    const aad = [1, 2, 3];
    final encrypted = await cipher.encrypt(
      plaintext: Uint8List.fromList(List<int>.generate(1024, (i) => i % 256)),
      dataKey: generated.plaintext,
      aad: aad,
    );
    final decrypted = await cipher.decrypt(
      ciphertext: encrypted,
      dataKey: generated.plaintext,
      aad: aad,
    );
    expect(decrypted, List<int>.generate(1024, (i) => i % 256));
  });

  test('tampered ciphertext and wrong KMS context fail closed', () async {
    final kms =
        LocalDevelopmentKms(Uint8List.fromList(List<int>.filled(32, 9)));
    final generated = await kms.generateDataKey('key-1');
    const cipher = EnvelopeCipher();
    final encrypted = await cipher.encrypt(
      plaintext: Uint8List.fromList([1, 2, 3]),
      dataKey: generated.plaintext,
      aad: const [4, 5, 6],
    );
    final tampered = Uint8List.fromList(encrypted)..[20] ^= 1;
    await expectLater(
      cipher.decrypt(
          ciphertext: tampered,
          dataKey: generated.plaintext,
          aad: const [4, 5, 6]),
      throwsA(anything),
    );
    await expectLater(
      kms.decryptDataKey(keyId: 'other-key', wrapped: generated.wrapped),
      throwsA(anything),
    );
    final contextual = await kms.generateDataKey('key-1',
        encryptionContext: const {'tenantId': 'tenant-a'});
    await expectLater(
      kms.decryptDataKey(
        keyId: 'key-1',
        wrapped: contextual.wrapped,
        encryptionContext: const {'tenantId': 'tenant-b'},
      ),
      throwsA(anything),
    );
  });
}
