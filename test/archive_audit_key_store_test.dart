import 'dart:convert';
import 'dart:io';

import 'package:archive7/core/archive/archive_audit_key_store.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('audit signing key stays in secret store and signs deterministically',
      () async {
    final root = await Directory.systemTemp.createTemp('a7-audit-key-');
    addTearDown(() => root.delete(recursive: true));
    final secrets = _MemorySecrets();
    final store = ArchiveAuditKeyStore(root, secrets: secrets);
    final publicKey = await store.publicKeyHex();
    expect(publicKey, hasLength(64));
    expect(await store.publicKeyHex(), publicKey);
    final signature = await store.sign(utf8.encode('audit payload'));
    expect(
        await store.verify(
          message: utf8.encode('audit payload'),
          signature: signature,
        ),
        isTrue);
    expect(
        await store.verify(
          message: utf8.encode('tampered'),
          signature: signature,
        ),
        isFalse);
    expect(secrets.values.keys.single, contains('archive7-audit-ed25519'));
    expect(File('${root.path}/audit-ed25519.seed').existsSync(), isFalse);
  });

  test('concurrent stores share one cross-process signing identity', () async {
    final root = await Directory.systemTemp.createTemp('a7-audit-key-race-');
    addTearDown(() => root.deleteSync(recursive: true));
    final secrets = _DelayedMemorySecrets();
    final first = ArchiveAuditKeyStore(root, secrets: secrets);
    final second = ArchiveAuditKeyStore(root, secrets: secrets);
    final publicKeys = await Future.wait([
      for (var index = 0; index < 12; index++)
        (index.isEven ? first : second).publicKeyHex(),
    ]);
    expect(publicKeys.toSet(), hasLength(1));
    expect(secrets.saveCount, 1);
    final signature = await first.sign(utf8.encode('shared identity'));
    expect(
        await second.verify(
          message: utf8.encode('shared identity'),
          signature: signature,
          publicKey: publicKeys.first,
        ),
        isTrue);
  });

  test('signing fails closed when the system keyring cannot persist', () async {
    final root = await Directory.systemTemp.createTemp('a7-audit-key-fail-');
    addTearDown(() => root.delete(recursive: true));
    final store = ArchiveAuditKeyStore(root, secrets: _FailingSecrets());
    await expectLater(store.sign(utf8.encode('payload')), throwsStateError);
  });
}

class _MemorySecrets implements ArchiveAuditSecretStore {
  final Map<String, String> values = {};
  int saveCount = 0;

  @override
  Future<String?> lookup(String target) async => values[target];

  @override
  Future<bool> save(String target, String secret, {String note = ''}) async {
    saveCount++;
    values[target] = secret;
    return true;
  }
}

class _DelayedMemorySecrets extends _MemorySecrets {
  @override
  Future<String?> lookup(String target) async {
    await Future<void>.delayed(const Duration(milliseconds: 20));
    return values[target];
  }

  @override
  Future<bool> save(String target, String secret, {String note = ''}) async {
    await Future<void>.delayed(const Duration(milliseconds: 20));
    return super.save(target, secret, note: note);
  }
}

class _FailingSecrets implements ArchiveAuditSecretStore {
  @override
  Future<String?> lookup(String target) async => null;

  @override
  Future<bool> save(String target, String secret, {String note = ''}) async =>
      false;
}
