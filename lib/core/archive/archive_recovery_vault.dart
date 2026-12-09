import 'dart:convert';
import 'dart:io';

import '../platform/private_path.dart';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:cryptography/cryptography.dart';
import 'package:path/path.dart' as p;

import 'archive_process_runner.dart';
import 'archive_support.dart';
import '../vault/vault_service.dart';

abstract class ArchiveRecoverySecretStore {
  Future<String?> lookup(String target);
  Future<bool> save(String target, String secret, {String note});
  Future<bool> remove(String target);
}

class VaultRecoverySecretStore implements ArchiveRecoverySecretStore {
  const VaultRecoverySecretStore();

  final VaultService _vault = const VaultService();

  @override
  Future<String?> lookup(String target) => _vault.lookup(target);

  @override
  Future<bool> save(String target, String secret, {String note = ''}) =>
      _vault.save(target, secret, note: note);

  @override
  Future<bool> remove(String target) => _vault.remove(target);
}

class ArchiveRecoveryBundle {
  const ArchiveRecoveryBundle({
    required this.path,
    required this.sha256,
    required this.keyTarget,
    required this.manifest,
  });

  final String path;
  final String sha256;
  final String keyTarget;
  final Map<String, Object?> manifest;
}

class ArchiveRecoveryVault {
  ArchiveRecoveryVault({
    ArchiveRecoverySecretStore? secrets,
    this.maxBundleBytes = 8 * 1024 * 1024 * 1024,
    this.maxObjectBytes = 128 * 1024 * 1024,
  }) : _secrets = secrets ?? const VaultRecoverySecretStore();

  final ArchiveRecoverySecretStore _secrets;
  final int maxBundleBytes;
  final int maxObjectBytes;
  static const _magic = <int>[65, 55, 82, 69, 67, 79, 86, 49];
  static const _version = <int>[65, 55, 82, 69, 67, 79, 86, 89, 49];

  Future<ArchiveRecoveryBundle> create({
    required Directory destinationParent,
    required String recoveryId,
    required Map<String, Object?> manifest,
    required List<File> objects,
  }) async {
    final expected = manifest['objects'];
    if (expected is! List || expected.length != objects.length) {
      throw const FormatException(
          'Recovery manifest does not match object count');
    }
    final entries = <Map<String, Object?>>[];
    late final List<int> manifestBytes;
    var dataStart = _magic.length + 4;
    for (var attempt = 0; attempt < 8; attempt++) {
      var offset = dataStart;
      entries.clear();
      for (var index = 0; index < expected.length; index++) {
        final entry = expected[index];
        if (entry is! Map ||
            entry['sha256'] is! String ||
            entry['size'] is! int) {
          throw const FormatException('Recovery manifest object is invalid');
        }
        final size = entry['size'] as int;
        if (size < 0 || size > maxObjectBytes) {
          throw const FormatException(
              'Recovery object exceeds the per-object limit');
        }
        final encryptedSize = size + 28;
        entries.add({
          ...Map<String, Object?>.from(entry),
          'offset': offset,
          'ciphertextLength': encryptedSize,
        });
        offset += encryptedSize;
      }
      final candidate = utf8.encode(canonicalJson({
        ...manifest,
        'objects': entries,
      }));
      final nextDataStart = _magic.length + 4 + candidate.length;
      if (nextDataStart + offset - dataStart > maxBundleBytes) {
        throw const FormatException('Recovery bundle exceeds the safety limit');
      }
      if (nextDataStart == dataStart) {
        manifestBytes = candidate;
        break;
      }
      dataStart = nextDataStart;
      if (attempt == 7) {
        throw StateError('Unable to stabilize recovery manifest offsets');
      }
    }
    final workspace = await createArchivePrivateDirectory(
      parent: destinationParent,
      prefix: '.a7-recovery-',
    );
    String? keyTarget;
    try {
      final random = Random.secure();
      final keyBytes = Uint8List.fromList(
          List<int>.generate(32, (_) => random.nextInt(256)));
      final algorithm = AesGcm.with256bits();
      final bundle = File(p.join(workspace.path, 'recovery.a7recover'));
      final handle = await bundle.open(mode: FileMode.write);
      try {
        await handle.writeFrom(_magic);
        await handle.writeFrom((ByteData(4)..setUint32(0, manifestBytes.length))
            .buffer
            .asUint8List());
        await handle.writeFrom(manifestBytes);
        for (var index = 0; index < objects.length; index++) {
          final file = objects[index];
          final type =
              await FileSystemEntity.type(file.path, followLinks: false);
          if (type != FileSystemEntityType.file) {
            throw const FileSystemException(
                'Recovery source is not a regular file');
          }
          final bytes = await file.readAsBytes();
          final entry = entries[index];
          if (bytes.length > maxObjectBytes ||
              bytes.length != entry['size'] ||
              sha256.convert(bytes).toString() != entry['sha256']) {
            throw const FormatException('Recovery source hash or size changed');
          }
          final nonce = Uint8List.fromList(
              List<int>.generate(12, (_) => random.nextInt(256)));
          final box = await algorithm.encrypt(
            bytes,
            secretKey: SecretKey(keyBytes),
            nonce: nonce,
            aad: _aad(recoveryId, index, entry['sha256'] as String),
          );
          await handle.writeFrom(nonce);
          await handle.writeFrom(box.cipherText);
          await handle.writeFrom(box.mac.bytes);
        }
        await handle.flush();
      } finally {
        await handle.close();
      }
      await syncFile(bundle);
      final encodedKey = base64.encode(keyBytes);
      keyTarget = 'archive7-recovery:$recoveryId';
      if (!await _secrets.save(keyTarget, encodedKey,
              note: 'ARCHIVE 7 physical disposition recovery key') ||
          await _secrets.lookup(keyTarget) != encodedKey) {
        throw StateError('Unable to persist recovery key in system keyring');
      }
      final destination =
          File(p.join(destinationParent.path, '$recoveryId.a7recover'));
      await bundle.rename(destination.path);
      await syncDirectory(destination.parent);
      return ArchiveRecoveryBundle(
        path: destination.path,
        sha256: (await sha256.bind(destination.openRead()).single).toString(),
        keyTarget: keyTarget,
        manifest: Map.unmodifiable({...manifest, 'objects': entries}),
      );
    } catch (_) {
      if (keyTarget != null) await _secrets.remove(keyTarget);
      await deleteArchiveDirectoryNoFollow(workspace);
      rethrow;
    }
  }

  Future<Map<String, Object?>> restore({
    required ArchiveRecoveryBundle bundle,
    required Directory destination,
  }) async {
    final encoded = await _secrets.lookup(bundle.keyTarget);
    if (encoded == null || encoded.isEmpty) {
      throw StateError('Recovery key is unavailable');
    }
    final file = File(bundle.path);
    if ((await sha256.bind(file.openRead()).single).toString() !=
        bundle.sha256) {
      throw const FormatException('Recovery bundle hash mismatch');
    }
    final key = base64.decode(encoded);
    if (key.length != 32) {
      throw const FormatException('Recovery key is invalid');
    }
    final handle = await file.open();
    try {
      final magic = await handle.read(_magic.length);
      if (!_equal(magic, _magic)) {
        throw const FormatException('Recovery bundle magic is invalid');
      }
      final lengthBytes = await handle.read(4);
      if (lengthBytes.length != 4) {
        throw const FormatException('Recovery bundle header is truncated');
      }
      final length = ByteData.sublistView(lengthBytes).getUint32(0);
      if (length > 16 * 1024 * 1024) {
        throw const FormatException(
            'Recovery manifest exceeds the safety limit');
      }
      final manifestBytes = await handle.read(length);
      if (manifestBytes.length != length) {
        throw const FormatException('Recovery bundle manifest is truncated');
      }
      final manifest = jsonDecode(utf8.decode(manifestBytes));
      if (manifest is! Map<String, Object?>) {
        throw const FormatException('Recovery manifest is invalid');
      }
      final objects = manifest['objects'];
      if (objects is! List) {
        throw const FormatException('Recovery objects are missing');
      }
      final destinationType =
          await FileSystemEntity.type(destination.path, followLinks: false);
      if (destinationType == FileSystemEntityType.notFound) {
        await destination.create(recursive: true);
      } else if (destinationType != FileSystemEntityType.directory) {
        throw const FileSystemException(
            'Recovery destination is not a directory');
      }
      protectPrivatePathSync(destination);
      for (var index = 0; index < objects.length; index++) {
        final entry = objects[index];
        if (entry is! Map ||
            entry['sha256'] is! String ||
            entry['size'] is! int ||
            entry['offset'] is! int ||
            entry['ciphertextLength'] is! int) {
          throw const FormatException('Recovery object entry is invalid');
        }
        final size = entry['size'] as int;
        final offset = entry['offset'] as int;
        final ciphertextLength = entry['ciphertextLength'] as int;
        if (size < 0 ||
            size > maxObjectBytes ||
            ciphertextLength != size + 28) {
          throw const FormatException('Recovery object length is invalid');
        }
        await handle.setPosition(offset);
        final nonce = await handle.read(12);
        final ciphertext = await handle.read(ciphertextLength - 28);
        final macBytes = await handle.read(16);
        if (nonce.length != 12 ||
            ciphertext.length != ciphertextLength - 28 ||
            macBytes.length != 16) {
          throw const FormatException('Recovery object bytes are truncated');
        }
        final plaintext = await AesGcm.with256bits().decrypt(
          SecretBox(ciphertext, nonce: nonce, mac: Mac(macBytes)),
          secretKey: SecretKey(key),
          aad: _aad(bundle.keyTarget.split(':').last, index,
              entry['sha256'] as String),
        );
        if (plaintext.length != size ||
            sha256.convert(plaintext).toString() != entry['sha256']) {
          throw const FormatException('Recovery object hash mismatch');
        }
        final target =
            File(pathWithin(destination, 'objects/${entry['sha256']}'));
        await target.parent.create(recursive: true);
        await target.writeAsBytes(plaintext, flush: true);
      }
      final finalPosition = await handle.position();
      final fileLength = await handle.length();
      final expectedEnd = objects.isEmpty
          ? _magic.length + 4 + length
          : ((objects.last as Map)['offset'] as int) +
              ((objects.last as Map)['ciphertextLength'] as int);
      if (finalPosition != expectedEnd || expectedEnd != fileLength) {
        throw const FormatException('Recovery bundle has trailing bytes');
      }
      return manifest;
    } finally {
      await handle.close();
    }
  }

  Future<bool> hasKey(String target) async =>
      (await _secrets.lookup(target))?.isNotEmpty == true;

  Future<bool> destroy(ArchiveRecoveryBundle bundle) async {
    final file = File(bundle.path);
    if (await file.exists()) await file.delete();
    if (await _secrets.remove(bundle.keyTarget)) return true;
    return (await _secrets.lookup(bundle.keyTarget)) == null;
  }

  static List<int> _aad(String recoveryId, int index, String sha) {
    final value = utf8.encode('A7RECOVERY1:$recoveryId:$index:$sha');
    return [..._version, ...value];
  }

  static bool _equal(List<int> first, List<int> second) {
    if (first.length != second.length) return false;
    for (var index = 0; index < first.length; index++) {
      if (first[index] != second[index]) return false;
    }
    return true;
  }
}
