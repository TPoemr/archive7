import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import 'native_aes_gcm.dart';

class GeneratedDataKey {
  const GeneratedDataKey({
    required this.plaintext,
    required this.wrapped,
    required this.keyId,
  });

  final Uint8List plaintext;
  final Uint8List wrapped;
  final String keyId;
}

abstract interface class KmsClient {
  Future<GeneratedDataKey> generateDataKey(
    String keyId, {
    Map<String, String> encryptionContext = const {},
  });
  Future<Uint8List> decryptDataKey({
    required String keyId,
    required Uint8List wrapped,
    Map<String, String> encryptionContext = const {},
  });
}

class LocalDevelopmentKms implements KmsClient {
  LocalDevelopmentKms(Uint8List masterKey)
      : _masterKey = SecretKey(masterKey),
        _algorithm = AesGcm.with256bits() {
    if (masterKey.length != 32) {
      throw ArgumentError.value(
          masterKey.length, 'masterKey', 'Expected 32 bytes');
    }
  }

  final SecretKey _masterKey;
  final AesGcm _algorithm;

  @override
  Future<GeneratedDataKey> generateDataKey(
    String keyId, {
    Map<String, String> encryptionContext = const {},
  }) async {
    final plaintext =
        Uint8List.fromList(List<int>.generate(32, (_) => _random.nextInt(256)));
    return GeneratedDataKey(
      plaintext: plaintext,
      wrapped: await _wrap(keyId, plaintext, encryptionContext),
      keyId: keyId,
    );
  }

  @override
  Future<Uint8List> decryptDataKey({
    required String keyId,
    required Uint8List wrapped,
    Map<String, String> encryptionContext = const {},
  }) =>
      _unwrap(keyId, wrapped, encryptionContext);

  Future<Uint8List> _wrap(String keyId, Uint8List plaintext,
      Map<String, String> encryptionContext) async {
    final nonce = _nonce();
    final box = await _algorithm.encrypt(
      plaintext,
      secretKey: _masterKey,
      nonce: nonce,
      aad: utf8.encode(_wrapAad(keyId, encryptionContext)),
    );
    return Uint8List.fromList([...nonce, ...box.cipherText, ...box.mac.bytes]);
  }

  Future<Uint8List> _unwrap(String keyId, Uint8List wrapped,
      Map<String, String> encryptionContext) async {
    if (wrapped.length < 28) {
      throw const FormatException('Wrapped key is truncated');
    }
    final box = SecretBox(
      wrapped.sublist(12, wrapped.length - 16),
      nonce: wrapped.sublist(0, 12),
      mac: Mac(wrapped.sublist(wrapped.length - 16)),
    );
    return Uint8List.fromList(await _algorithm.decrypt(
      box,
      secretKey: _masterKey,
      aad: utf8.encode(_wrapAad(keyId, encryptionContext)),
    ));
  }

  static String _wrapAad(String keyId, Map<String, String> context) {
    final entries = context.entries.toList()
      ..sort((a, b) => a.key.compareTo(b.key));
    return jsonEncode([
      'archive7-kms-wrap',
      keyId,
      entries.map((entry) => [entry.key, entry.value]).toList(),
    ]);
  }

  Uint8List _nonce() =>
      Uint8List.fromList(List<int>.generate(12, (_) => _random.nextInt(256)));

  static final _random = Random.secure();
}

class EnvelopeCipher {
  const EnvelopeCipher();

  static final _random = Random.secure();
  static final NativeAesGcm? _native = NativeAesGcm.create();

  Future<Uint8List> encrypt({
    required Uint8List plaintext,
    required Uint8List dataKey,
    required List<int> aad,
  }) async {
    final nonce =
        Uint8List.fromList(List<int>.generate(12, (_) => _random.nextInt(256)));
    final native = _native;
    if (native != null) {
      return native.encrypt(
        plaintext: plaintext,
        key: dataKey,
        nonce: nonce,
        aad: aad,
      );
    }
    final box = await AesGcm.with256bits().encrypt(
      plaintext,
      secretKey: SecretKey(dataKey),
      nonce: nonce,
      aad: aad,
    );
    return Uint8List.fromList([...nonce, ...box.cipherText, ...box.mac.bytes]);
  }

  Future<Uint8List> decrypt({
    required Uint8List ciphertext,
    required Uint8List dataKey,
    required List<int> aad,
  }) async {
    if (ciphertext.length < 28) {
      throw const FormatException('Ciphertext is truncated');
    }
    final native = _native;
    if (native != null) {
      return native.decrypt(ciphertext: ciphertext, key: dataKey, aad: aad);
    }
    final box = SecretBox(
      ciphertext.sublist(12, ciphertext.length - 16),
      nonce: ciphertext.sublist(0, 12),
      mac: Mac(ciphertext.sublist(ciphertext.length - 16)),
    );
    return Uint8List.fromList(await AesGcm.with256bits().decrypt(
      box,
      secretKey: SecretKey(dataKey),
      aad: aad,
    ));
  }
}
