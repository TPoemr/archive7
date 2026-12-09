import 'dart:convert';
import 'dart:io';

import 'package:archive7/core/archive/archive_recovery_vault.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory root;
  late _MemorySecrets secrets;
  late ArchiveRecoveryVault vault;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('a7-recovery-vault-');
    secrets = _MemorySecrets();
    vault = ArchiveRecoveryVault(secrets: secrets);
  });

  tearDown(() async => root.delete(recursive: true));

  test('recovery bundle encrypts objects and restores exact bytes', () async {
    final first = File(p.join(root.path, 'first.bin'))
      ..writeAsBytesSync([1, 2, 3, 4, 5]);
    final second = File(p.join(root.path, 'second.txt'))
      ..writeAsStringSync('sensitive archival content');
    final bundle = await vault.create(
      destinationParent: root,
      recoveryId: 'recovery-test',
      manifest: {
        'schemaVersion': 'archive7.physical-recovery/1',
        'objects': [
          {
            'sha256': sha256.convert(first.readAsBytesSync()).toString(),
            'size': first.lengthSync(),
          },
          {
            'sha256': sha256.convert(second.readAsBytesSync()).toString(),
            'size': second.lengthSync(),
          },
        ],
      },
      objects: [first, second],
    );
    final bytes = await File(bundle.path).readAsBytes();
    expect(bytes, isNot(contains(utf8.encode('sensitive archival content'))));
    expect(secrets.values, contains(bundle.keyTarget));
    final destination = Directory(p.join(root.path, 'restored'));
    final manifest =
        await vault.restore(bundle: bundle, destination: destination);
    expect(manifest['schemaVersion'], 'archive7.physical-recovery/1');
    for (final source in [first, second]) {
      final hash = sha256.convert(source.readAsBytesSync()).toString();
      expect(File(p.join(destination.path, 'objects', hash)).readAsBytesSync(),
          source.readAsBytesSync());
    }
    expect(await vault.destroy(bundle), isTrue);
    expect(await vault.destroy(bundle), isTrue);
    expect(File(bundle.path).existsSync(), isFalse);
    expect(secrets.values, isEmpty);
  });

  test('tampered bundle and missing key fail closed', () async {
    final source = File(p.join(root.path, 'source.txt'))
      ..writeAsStringSync('data');
    final bundle = await vault.create(
      destinationParent: root,
      recoveryId: 'recovery-tamper',
      manifest: {
        'objects': [
          {
            'sha256': sha256.convert(source.readAsBytesSync()).toString(),
            'size': source.lengthSync(),
          },
        ],
      },
      objects: [source],
    );
    final file = File(bundle.path);
    final bytes = await file.readAsBytes();
    bytes[bytes.length - 1] ^= 1;
    await file.writeAsBytes(bytes);
    await expectLater(
      vault.restore(
          bundle: bundle,
          destination: Directory(p.join(root.path, 'restored'))),
      throwsA(isA<FormatException>()),
    );
    secrets.values.clear();
    await expectLater(
      vault.restore(
          bundle: bundle,
          destination: Directory(p.join(root.path, 'restored'))),
      throwsA(isA<StateError>()),
    );
  });
}

class _MemorySecrets implements ArchiveRecoverySecretStore {
  final Map<String, String> values = {};

  @override
  Future<String?> lookup(String target) async => values[target];

  @override
  Future<bool> save(String target, String secret, {String note = ''}) async {
    values[target] = secret;
    return true;
  }

  @override
  Future<bool> remove(String target) async => values.remove(target) != null;
}
