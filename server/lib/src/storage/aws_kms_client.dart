import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

import 'envelope_cipher.dart';

class AwsKmsConfig {
  const AwsKmsConfig({
    required this.region,
    required this.accessKey,
    required this.secretKey,
    this.sessionToken,
    this.endpoint,
  });

  final String region;
  final String accessKey;
  final String secretKey;
  final String? sessionToken;
  final String? endpoint;
}

class AwsKmsClient implements KmsClient {
  AwsKmsClient(this.config, {http.Client? client, DateTime Function()? now})
      : _client = client ?? http.Client(),
        _now = now ?? DateTime.now {
    if (config.region.isEmpty) {
      throw ArgumentError('KMS region is required');
    }
  }

  final AwsKmsConfig config;
  final http.Client _client;
  final DateTime Function() _now;

  @override
  Future<GeneratedDataKey> generateDataKey(
    String keyId, {
    Map<String, String> encryptionContext = const {},
  }) async {
    final response = await _send('TrentService.GenerateDataKey', {
      'KeyId': keyId,
      'KeySpec': 'AES_256',
      'EncryptionContext': encryptionContext,
    });
    final plaintext = _decode(response['Plaintext'], 'Plaintext');
    if (plaintext.length != 32) {
      throw const FormatException('KMS returned an invalid data key');
    }
    return GeneratedDataKey(
      plaintext: plaintext,
      wrapped: _decode(response['CiphertextBlob'], 'CiphertextBlob'),
      keyId: keyId,
    );
  }

  @override
  Future<Uint8List> decryptDataKey({
    required String keyId,
    required Uint8List wrapped,
    Map<String, String> encryptionContext = const {},
  }) async {
    final response = await _send('TrentService.Decrypt', {
      'CiphertextBlob': base64.encode(wrapped),
      'KeyId': keyId,
      'EncryptionContext': encryptionContext,
    });
    final plaintext = _decode(response['Plaintext'], 'Plaintext');
    if (plaintext.length != 32) {
      throw const FormatException('KMS returned an invalid data key');
    }
    return plaintext;
  }

  Future<Map<String, dynamic>> _send(
      String target, Map<String, Object?> payload) async {
    final endpoint = Uri.parse(
        config.endpoint ?? 'https://kms.${config.region}.amazonaws.com');
    if (endpoint.scheme != 'https' &&
        !(endpoint.scheme == 'http' &&
            (endpoint.host == '127.0.0.1' || endpoint.host == 'localhost'))) {
      throw const FormatException('AWS KMS requires HTTPS outside loopback');
    }
    final body = utf8.encode(jsonEncode(payload));
    final now = _now().toUtc();
    final amzDate = _amzDate(now);
    final dateStamp = amzDate.substring(0, 8);
    final payloadHash = sha256.convert(body).toString();
    final host =
        endpoint.hasPort ? '${endpoint.host}:${endpoint.port}' : endpoint.host;
    final headers = <String, String>{
      'content-type': 'application/x-amz-json-1.1',
      'host': host,
      'x-amz-content-sha256': payloadHash,
      'x-amz-date': amzDate,
      'x-amz-target': target,
      if (config.sessionToken != null)
        'x-amz-security-token': config.sessionToken!,
    };
    final names = headers.keys.toList()..sort();
    final canonicalHeaders =
        names.map((name) => '$name:${headers[name]}\n').join();
    final canonicalRequest = [
      'POST',
      endpoint.path.isEmpty ? '/' : endpoint.path,
      _canonicalQuery(endpoint.queryParameters),
      canonicalHeaders,
      names.join(';'),
      payloadHash,
    ].join('\n');
    final scope = '$dateStamp/${config.region}/kms/aws4_request';
    final stringToSign = [
      'AWS4-HMAC-SHA256',
      amzDate,
      scope,
      sha256.convert(utf8.encode(canonicalRequest)).toString(),
    ].join('\n');
    final signature = hexEncode(Hmac(sha256, _signingKey(dateStamp))
        .convert(utf8.encode(stringToSign))
        .bytes);
    final request = http.Request('POST', endpoint)
      ..headers.addAll({
        ...headers,
        'authorization':
            'AWS4-HMAC-SHA256 Credential=${config.accessKey}/$scope, '
                'SignedHeaders=${names.join(';')}, Signature=$signature',
      })
      ..bodyBytes = body;
    final response = await _client.send(request);
    final responseBody = await http.Response.fromStream(response);
    if (response.statusCode != 200) {
      throw http.ClientException(
          'AWS KMS request failed: ${response.statusCode}', endpoint);
    }
    final decoded = jsonDecode(responseBody.body);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('Invalid AWS KMS response');
    }
    return decoded;
  }

  Uint8List _decode(Object? value, String field) {
    if (value is! String || value.isEmpty) {
      throw FormatException('AWS KMS response is missing $field');
    }
    return base64.decode(base64.normalize(value));
  }

  List<int> _signingKey(String dateStamp) {
    final kDate = Hmac(sha256, utf8.encode('AWS4${config.secretKey}'))
        .convert(utf8.encode(dateStamp))
        .bytes;
    final kRegion =
        Hmac(sha256, kDate).convert(utf8.encode(config.region)).bytes;
    final kService = Hmac(sha256, kRegion).convert(utf8.encode('kms')).bytes;
    return Hmac(sha256, kService).convert(utf8.encode('aws4_request')).bytes;
  }

  String _canonicalQuery(Map<String, String> query) {
    final entries = query.entries.toList()
      ..sort((a, b) => a.key.compareTo(b.key));
    return entries
        .map((entry) =>
            '${Uri.encodeComponent(entry.key)}=${Uri.encodeComponent(entry.value)}')
        .join('&');
  }

  String _amzDate(DateTime time) => '${time.year.toString().padLeft(4, '0')}'
      '${time.month.toString().padLeft(2, '0')}'
      '${time.day.toString().padLeft(2, '0')}T'
      '${time.hour.toString().padLeft(2, '0')}'
      '${time.minute.toString().padLeft(2, '0')}'
      '${time.second.toString().padLeft(2, '0')}Z';

  String hexEncode(List<int> bytes) =>
      bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
}
