import 'dart:convert';
import 'dart:io';

import '../platform/private_path.dart';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../crypto/ed25519.dart';
import '../vault/vault_service.dart';
import 'archive_support.dart';

abstract class ArchiveAuditSecretStore {
  Future<String?> lookup(String target);
  Future<bool> save(String target, String secret, {String note});
}

class VaultAuditSecretStore implements ArchiveAuditSecretStore {
  const VaultAuditSecretStore();

  final VaultService _vault = const VaultService();

  @override
  Future<String?> lookup(String target) => _vault.lookup(target);

  @override
  Future<bool> save(String target, String secret, {String note = ''}) =>
      _vault.save(target, secret, note: note);
}

class ArchiveAuditKeyStore {
  ArchiveAuditKeyStore(
    this.root, {
    ArchiveAuditSecretStore? secrets,
  })  : _secrets = secrets ?? const VaultAuditSecretStore(),
        _keyDirectory = Directory(p.join(
          root.parent.path,
          'audit-keys',
          sha256
              .convert(utf8.encode(root.absolute.path))
              .toString()
              .substring(0, 16),
        ));

  final Directory root;
  final ArchiveAuditSecretStore _secrets;
  final Directory _keyDirectory;
  static final Map<String, Future<void>> _processKeyOperations = {};

  String get _target =>
      'archive7-audit-ed25519:${sha256.convert(utf8.encode(root.absolute.path))}';

  Future<Uint8List> _loadOrCreateSeed() => _serializeKeyOperation(() async {
        final stored = await _secrets.lookup(_target);
        if (stored != null && stored.isNotEmpty) {
          final seed = _decodeSeed(stored);
          await _storePublicKey(seed);
          return seed;
        }
        await _protectKeyDirectory();
        final lockFile = File(p.join(_keyDirectory.path, 'seed.lock'));
        final lock = await lockFile.open(mode: FileMode.append);
        try {
          await lock.lock(FileLock.blockingExclusive);
          final existing = await _secrets.lookup(_target);
          if (existing != null && existing.isNotEmpty) {
            final seed = _decodeSeed(existing);
            await _storePublicKey(seed);
            return seed;
          }
          final random = Random.secure();
          final seed = Uint8List.fromList(
              List<int>.generate(32, (_) => random.nextInt(256)));
          final encoded = base64.encode(seed);
          final saved = await _secrets.save(
            _target,
            encoded,
            note: 'ARCHIVE 7 audit signing key',
          );
          if (!saved || await _secrets.lookup(_target) != encoded) {
            throw StateError(
                'Unable to persist audit signing key in system keyring');
          }
          await _storePublicKey(seed);
          return seed;
        } finally {
          await lock.close();
        }
      });

  Future<T> _serializeKeyOperation<T>(Future<T> Function() operation) {
    final key = p.normalize(root.absolute.path);
    final previous = _processKeyOperations[key] ?? Future<void>.value();
    final result = previous.then((_) => operation());
    _processKeyOperations[key] =
        result.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return result;
  }

  Future<void> _protectKeyDirectory() async {
    await _keyDirectory.create(recursive: true);
    protectPrivatePathSync(_keyDirectory);
  }

  Uint8List _decodeSeed(String encoded) {
    try {
      final seed = base64.decode(encoded);
      if (seed.length != 32) {
        throw const FormatException('Invalid audit key seed');
      }
      return Uint8List.fromList(seed);
    } on FormatException {
      throw const FormatException('Audit key seed is not valid base64');
    }
  }

  Future<void> _storePublicKey(Uint8List seed) async {
    await _protectKeyDirectory();
    final file = File(p.join(_keyDirectory.path, 'audit-ed25519.pub'));
    final temporary = File('${file.path}.${newArchiveId('tmp')}');
    await temporary.writeAsBytes(Ed25519.derivePublicKey(seed), flush: true);
    await temporary.rename(file.path);
  }

  Map<String, String> publicKeyStatus() {
    final file = File(p.join(_keyDirectory.path, 'audit-ed25519.pub'));
    if (!file.existsSync()) {
      return {'configured': 'false', 'keyId': '', 'publicKey': ''};
    }
    final bytes = file.readAsBytesSync();
    if (bytes.length != 32) {
      return {'configured': 'false', 'keyId': '', 'publicKey': ''};
    }
    final publicKey = _hex(bytes);
    final digest = sha256.convert(utf8.encode(publicKey));
    return {
      'configured': 'true',
      'keyId': 'a7-audit-${digest.toString().substring(0, 24)}',
      'publicKey': publicKey,
    };
  }

  Future<bool> hasStoredKey() async {
    final stored = await _secrets.lookup(_target);
    return stored != null && stored.isNotEmpty;
  }

  Future<String> publicKeyHex() async {
    final seed = await _loadOrCreateSeed();
    return _hex(Ed25519.derivePublicKey(seed));
  }

  Future<String> keyId() async {
    final publicKey = await publicKeyHex();
    final digest = sha256.convert(utf8.encode(publicKey));
    return 'a7-audit-${digest.toString().substring(0, 24)}';
  }

  Future<String> sign(List<int> message) async {
    final seed = await _loadOrCreateSeed();
    return base64.encode(Ed25519.sign(
      message: Uint8List.fromList(message),
      seed: seed,
    ));
  }

  Future<bool> verify({
    required List<int> message,
    required String signature,
    String? publicKey,
  }) async {
    final key = publicKey ?? await publicKeyHex();
    return Ed25519.verifyEncoded(
      message: message,
      signature: signature,
      publicKey: key,
    ).ok;
  }

  String _hex(List<int> bytes) =>
      bytes.map((value) => value.toRadixString(16).padLeft(2, '0')).join();
}
