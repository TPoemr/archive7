import 'dart:convert';

import 'package:archive7_server/src/storage/vault_kms_client.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

void main() {
  test('Vault transit adapter generates and decrypts contextual data keys',
      () async {
    final plaintext = base64.encode(List<int>.generate(32, (i) => i));
    final requests = <http.Request>[];
    final client = MockClient((request) async {
      requests.add(request);
      expect(request.headers['x-vault-token'], 'integration-token');
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      expect(body['context'], isNotEmpty);
      if (request.url.path.endsWith('/datakey/plaintext/key-1')) {
        return http.Response(
            jsonEncode({
              'data': {
                'plaintext': plaintext,
                'ciphertext': 'vault:v1:ciphertext',
              },
            }),
            200);
      }
      if (request.url.path.endsWith('/decrypt/key-1')) {
        expect(body['ciphertext'], 'vault:v1:ciphertext');
        return http.Response(
            jsonEncode({
              'data': {'plaintext': plaintext}
            }),
            200);
      }
      return http.Response('', 404);
    });
    final kms = VaultKmsClient(
      const VaultKmsConfig(
        address: 'http://127.0.0.1:18200',
        token: 'integration-token',
      ),
      client: client,
    );
    const context = {'tenantId': 'tenant-a', 'objectId': 'object-1'};
    final generated =
        await kms.generateDataKey('key-1', encryptionContext: context);
    expect(generated.plaintext, List<int>.generate(32, (i) => i));
    expect(utf8.decode(generated.wrapped), 'vault:v1:ciphertext');
    final decrypted = await kms.decryptDataKey(
      keyId: 'key-1',
      wrapped: generated.wrapped,
      encryptionContext: context,
    );
    expect(decrypted, generated.plaintext);
    expect(requests, hasLength(2));
  });

  test('Vault adapter rejects non-loopback HTTP endpoints', () async {
    final kms = VaultKmsClient(const VaultKmsConfig(
      address: 'http://vault.example.com',
      token: 'token',
    ));
    await expectLater(kms.generateDataKey('key-1'), throwsFormatException);
  });
}
