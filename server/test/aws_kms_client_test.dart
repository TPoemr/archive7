import 'dart:convert';
import 'dart:typed_data';

import 'package:archive7_server/src/storage/aws_kms_client.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

void main() {
  test('AWS KMS adapter signs requests and preserves encryption context',
      () async {
    final plaintext = Uint8List.fromList(List<int>.generate(32, (i) => i));
    final wrapped = Uint8List.fromList(List<int>.generate(64, (i) => 255 - i));
    final targets = <String>[];
    final bodies = <Map<String, dynamic>>[];
    final client = MockClient((request) async {
      expect(request.url.scheme, 'https');
      expect(request.headers['authorization'], startsWith('AWS4-HMAC-SHA256 '));
      expect(request.headers['authorization'], contains('/kms/aws4_request'));
      expect(request.headers['x-amz-content-sha256'], isNotEmpty);
      final target = request.headers['x-amz-target']!;
      targets.add(target);
      bodies.add(jsonDecode(request.body) as Map<String, dynamic>);
      return http.Response(
        jsonEncode(target.endsWith('GenerateDataKey')
            ? {
                'Plaintext': base64.encode(plaintext),
                'CiphertextBlob': base64.encode(wrapped),
              }
            : {'Plaintext': base64.encode(plaintext)}),
        200,
        headers: {'content-type': 'application/x-amz-json-1.1'},
      );
    });
    final kms = AwsKmsClient(
      const AwsKmsConfig(
        region: 'us-east-1',
        accessKey: 'access',
        secretKey: 'secret',
        sessionToken: 'session',
      ),
      client: client,
      now: () => DateTime.utc(2026, 11, 27, 12),
    );
    const context = {'tenantId': 'tenant-a', 'objectId': 'object-1'};
    final generated =
        await kms.generateDataKey('key-1', encryptionContext: context);
    expect(generated.plaintext, plaintext);
    expect(generated.wrapped, wrapped);
    final decrypted = await kms.decryptDataKey(
      keyId: 'key-1',
      wrapped: wrapped,
      encryptionContext: context,
    );
    expect(decrypted, plaintext);
    expect(targets, [
      'TrentService.GenerateDataKey',
      'TrentService.Decrypt',
    ]);
    expect(
        bodies.every(
            (body) => body['EncryptionContext']['tenantId'] == 'tenant-a'),
        isTrue);
    expect(bodies.last['CiphertextBlob'], base64.encode(wrapped));
  });

  test('AWS KMS adapter rejects non-HTTPS endpoints', () async {
    final kms = AwsKmsClient(const AwsKmsConfig(
      region: 'us-east-1',
      accessKey: 'access',
      secretKey: 'secret',
      endpoint: 'http://kms.example.test',
    ));
    await expectLater(kms.generateDataKey('key-1'), throwsFormatException);
  });
}
