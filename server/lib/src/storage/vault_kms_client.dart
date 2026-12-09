import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'envelope_cipher.dart';

class VaultKmsConfig {
  const VaultKmsConfig({
    required this.address,
    required this.token,
    this.mount = 'transit',
  });

  final String address;
  final String token;
  final String mount;
}

class VaultKmsClient implements KmsClient {
  VaultKmsClient(this.config, {http.Client? client})
      : _client = client ?? http.Client();

  final VaultKmsConfig config;
  final http.Client _client;

  @override
  Future<GeneratedDataKey> generateDataKey(
    String keyId, {
    Map<String, String> encryptionContext = const {},
  }) async {
    final response = await _post(
      'datakey/plaintext',
      keyId,
      {
        'context': _context(encryptionContext),
      },
    );
    final plaintext = _decode(response['plaintext'], 'plaintext');
    final ciphertext = response['ciphertext'];
    if (ciphertext is! String || ciphertext.isEmpty) {
      throw const FormatException('Vault KMS response is missing ciphertext');
    }
    return GeneratedDataKey(
      plaintext: plaintext,
      wrapped: utf8.encode(ciphertext),
      keyId: keyId,
    );
  }

  @override
  Future<Uint8List> decryptDataKey({
    required String keyId,
    required Uint8List wrapped,
    Map<String, String> encryptionContext = const {},
  }) async {
    final response = await _post(
      'decrypt',
      keyId,
      {
        'ciphertext': utf8.decode(wrapped),
        'context': _context(encryptionContext),
      },
    );
    return _decode(response['plaintext'], 'plaintext');
  }

  Future<Map<String, dynamic>> _post(
      String operation, String keyId, Map<String, Object?> body) async {
    final address = Uri.parse(config.address);
    if (address.scheme != 'https' &&
        !(address.scheme == 'http' &&
            (address.host == '127.0.0.1' || address.host == 'localhost'))) {
      throw const FormatException('Vault KMS requires HTTPS outside loopback');
    }
    if (!RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(keyId)) {
      throw const FormatException('Invalid Vault transit key name');
    }
    final mount = config.mount.replaceAll(RegExp(r'^/|/$'), '');
    final uri = address.replace(
      path:
          '${address.path.replaceFirst(RegExp(r'/$'), '')}/v1/$mount/$operation/$keyId',
    );
    final request = http.Request('POST', uri)
      ..headers.addAll({
        'content-type': 'application/json',
        'x-vault-token': config.token,
      })
      ..body = jsonEncode(body);
    final response = await _client.send(request);
    final responseBody = await http.Response.fromStream(response);
    if (response.statusCode != 200) {
      throw http.ClientException(
          'Vault KMS request failed: ${response.statusCode}', uri);
    }
    final decoded = jsonDecode(responseBody.body);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('Invalid Vault KMS response');
    }
    final data = decoded['data'];
    return data is Map<String, dynamic> ? data : decoded;
  }

  String _context(Map<String, String> context) {
    final entries = context.entries.toList()
      ..sort((a, b) => a.key.compareTo(b.key));
    return base64.encode(utf8.encode(
        jsonEncode(entries.map((entry) => [entry.key, entry.value]).toList())));
  }

  Uint8List _decode(Object? value, String field) {
    if (value is! String || value.isEmpty) {
      throw FormatException('Vault KMS response is missing $field');
    }
    return base64.decode(base64.normalize(value));
  }
}
