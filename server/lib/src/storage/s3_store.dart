import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

class S3Config {
  const S3Config({
    required this.endpoint,
    required this.bucket,
    required this.region,
    required this.accessKey,
    required this.secretKey,
    this.sessionToken,
  });

  final String endpoint;
  final String bucket;
  final String region;
  final String accessKey;
  final String secretKey;
  final String? sessionToken;
}

class S3ObjectStore {
  S3ObjectStore(this.config, {http.Client? client, DateTime Function()? now})
      : _client = client ?? http.Client(),
        _now = now ?? DateTime.now;

  final S3Config config;
  final http.Client _client;
  final DateTime Function() _now;

  Uri objectUri(String key, {Map<String, String>? query}) {
    _validateKey(key);
    final endpoint = Uri.parse(config.endpoint);
    if (endpoint.scheme != 'https' &&
        !(endpoint.scheme == 'http' &&
            (endpoint.host == '127.0.0.1' || endpoint.host == 'localhost'))) {
      throw const FormatException('S3 storage requires HTTPS outside loopback');
    }
    final encodedKey = key.split('/').map(Uri.encodeComponent).join('/');
    return endpoint.replace(
      path: '/${Uri.encodeComponent(config.bucket)}/$encodedKey',
      queryParameters: query,
    );
  }

  Future<void> putObject(String key, List<int> bytes) async {
    final uri = objectUri(key);
    final request = http.Request('PUT', uri)
      ..headers.addAll(await _signedHeaders('PUT', uri))
      ..bodyBytes = bytes;
    final response = await _client.send(request);
    final body = await http.Response.fromStream(response);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw http.ClientException(
          'S3 PUT failed: ${response.statusCode} ${body.body}', uri);
    }
  }

  Future<List<int>> getObject(String key) async {
    final uri = objectUri(key);
    final request = http.Request('GET', uri)
      ..headers.addAll(await _signedHeaders('GET', uri));
    final response = await _client.send(request);
    final body = await http.Response.fromStream(response);
    if (response.statusCode != 200) {
      throw http.ClientException('S3 GET failed: ${response.statusCode}', uri);
    }
    return body.bodyBytes;
  }

  Future<void> deleteObject(String key) async {
    final uri = objectUri(key);
    final request = http.Request('DELETE', uri)
      ..headers.addAll(await _signedHeaders('DELETE', uri));
    final response = await _client.send(request);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw http.ClientException(
          'S3 DELETE failed: ${response.statusCode}', uri);
    }
  }

  Future<Map<String, String>> _signedHeaders(String method, Uri uri) async {
    final now = _now().toUtc();
    final amzDate = _amzDate(now);
    final dateStamp = amzDate.substring(0, 8);
    const payloadHash = 'UNSIGNED-PAYLOAD';
    final host = uri.hasPort ? '${uri.host}:${uri.port}' : uri.host;
    final headers = <String, String>{
      'host': host,
      'x-amz-content-sha256': payloadHash,
      'x-amz-date': amzDate,
      if (config.sessionToken != null)
        'x-amz-security-token': config.sessionToken!,
    };
    final names = headers.keys.toList()..sort();
    final canonicalHeaders =
        names.map((name) => '$name:${headers[name]}\n').join();
    final canonicalRequest = [
      method,
      uri.path,
      _canonicalQuery(uri.queryParameters),
      canonicalHeaders,
      names.join(';'),
      payloadHash,
    ].join('\n');
    final scope = '$dateStamp/${config.region}/s3/aws4_request';
    final stringToSign = [
      'AWS4-HMAC-SHA256',
      amzDate,
      scope,
      sha256.convert(utf8.encode(canonicalRequest)).toString(),
    ].join('\n');
    final signature = hexEncode(Hmac(sha256, _signingKey(dateStamp))
        .convert(utf8.encode(stringToSign))
        .bytes);
    return {
      ...headers,
      'Authorization':
          'AWS4-HMAC-SHA256 Credential=${config.accessKey}/$scope, '
              'SignedHeaders=${names.join(';')}, Signature=$signature',
    };
  }

  List<int> _signingKey(String dateStamp) {
    final kDate = Hmac(sha256, utf8.encode('AWS4${config.secretKey}'))
        .convert(utf8.encode(dateStamp))
        .bytes;
    final kRegion =
        Hmac(sha256, kDate).convert(utf8.encode(config.region)).bytes;
    final kService = Hmac(sha256, kRegion).convert(utf8.encode('s3')).bytes;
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

  void _validateKey(String key) {
    if (key.isEmpty ||
        key.startsWith('/') ||
        key.contains('\\') ||
        key
            .split('/')
            .any((part) => part.isEmpty || part == '.' || part == '..')) {
      throw const FormatException('Invalid S3 object key');
    }
  }

  String hexEncode(List<int> bytes) =>
      bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
}
