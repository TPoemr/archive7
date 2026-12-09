import 'dart:convert';
import 'dart:io';

import 'package:archive7_server/src/storage/vault_kms_client.dart';

Future<void> main() async {
  final keyId = Platform.environment['A7_KMS_DATA_KEY_ID'] ??
      'archive7-platform-data-key';
  final client = VaultKmsClient(VaultKmsConfig(
    address: Platform.environment['A7_VAULT_ADDR'] ?? 'http://127.0.0.1:18200',
    token: Platform.environment['A7_VAULT_TOKEN'] ??
        File('.runtime/services/vault/token').readAsStringSync().trim(),
    mount: Platform.environment['A7_VAULT_KMS_MOUNT'] ?? 'transit',
  ));
  const context = {'tenantId': 'health-check', 'purpose': 'vault-kms-check'};
  final generated =
      await client.generateDataKey(keyId, encryptionContext: context);
  final decrypted = await client.decryptDataKey(
    keyId: keyId,
    wrapped: generated.wrapped,
    encryptionContext: context,
  );
  if (decrypted.length != 32 ||
      !List.generate(32, (i) => decrypted[i] == generated.plaintext[i])
          .every((matches) => matches)) {
    throw StateError('Vault data-key round-trip failed');
  }
  stdout.writeln(jsonEncode({
    'status': 'passed',
    'provider': 'vault-transit',
    'keyId': keyId,
    'dataKeyBytes': decrypted.length,
  }));
}
