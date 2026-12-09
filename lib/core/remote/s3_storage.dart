import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:xml/xml.dart';

import 'models.dart';
import 'remote_file_entry.dart';
import 'remote_storage.dart';

/// S3 兼容对象存储后端（MinIO / Cloudflare R2 / 阿里云 OSS 等）。
///
/// 使用 SigV4 签名，**不依赖 AWS SDK**；分享通过预签名 GET URL 实现，
/// 链接由用户自己的服务端签发，应用不接触任何第三方服务。
class S3Storage extends RemoteStorage {
  S3Storage(this.config, {http.Client? client, DateTime Function()? now})
      : _client = client ?? http.Client(),
        _ownsClient = client == null,
        _now = now ?? DateTime.now;

  @override
  final RemoteServerConfig config;

  final http.Client _client;
  final bool _ownsClient;
  final DateTime Function() _now;

  String _accessKey = '';
  String _secretKey = '';

  /// 凭据由外部注入（来自系统密钥环）。
  void setCredential({required String accessKey, required String secretKey}) {
    _accessKey = accessKey;
    _secretKey = secretKey;
  }

  final RemoteCapabilities _capabilities = const RemoteCapabilities(
    canList: true,
    canUpload: true,
    canDownload: true,
    canDelete: true,
    canMkdir: true,
    canShare: true,
    shareMode: 'presigned',
  );

  @override
  RemoteCapabilities get capabilities => _capabilities;

  String _joinPath(String base, String child) {
    final parts = <String>[...base.split('/'), ...child.split('/')];
    final out = <String>[];
    for (final seg in parts) {
      if (seg.isEmpty || seg == '.') continue;
      if (seg == '..') {
        if (out.isNotEmpty) out.removeLast();
        continue;
      }
      out.add(seg);
    }
    return '/${out.join('/')}';
  }

  /// S3 object key 不以 `/` 开头；remoteDir 统一在这里拼接。
  String _key(String path) =>
      _joinPath(config.remoteDir, path).replaceAll(RegExp(r'^/+'), '');

  Uri _objectUri(String key, {Map<String, String>? query}) {
    final encodedSegments = _key(key)
        .split('/')
        .where((s) => s.isNotEmpty)
        .map(Uri.encodeComponent)
        .join('/');
    final endpoint = Uri.parse(config.baseUrl);
    final path = '/${Uri.encodeComponent(config.bucket)}'
        '${encodedSegments.isEmpty ? '' : '/$encodedSegments'}';
    return endpoint.replace(path: path, queryParameters: query);
  }

  Uri _bucketUri({Map<String, String>? query}) {
    final endpoint = Uri.parse(config.baseUrl);
    return endpoint.replace(
      path: '/${Uri.encodeComponent(config.bucket)}',
      queryParameters: query,
    );
  }

  Future<Map<String, String>> _signedHeaders(String method, Uri uri) async {
    final now = _now().toUtc();
    final amzDate = _amzDate(now);
    final dateStamp = amzDate.substring(0, 8);
    const payloadHash = 'UNSIGNED-PAYLOAD';
    final hostHeader = uri.hasPort
        ? '${uri.host}:${uri.port}'
        : uri.host;
    final headers = <String, String>{
      'host': hostHeader,
      'x-amz-content-sha256': payloadHash,
      'x-amz-date': amzDate,
    };
    final signedNames = headers.keys.toList()..sort();
    final canonicalHeaders =
        signedNames.map((k) => '$k:${headers[k]!.trim()}\n').join();
    final signedHeaders = signedNames.join(';');
    final canonicalQuery = _canonicalQuery(uri.queryParameters);
    final canonicalRequest = [
      method,
      uri.path.isEmpty ? '/' : uri.path,
      canonicalQuery,
      canonicalHeaders,
      signedHeaders,
      payloadHash,
    ].join('\n');
    final scope = '$dateStamp/${config.region}/s3/aws4_request';
    final stringToSign = [
      'AWS4-HMAC-SHA256',
      amzDate,
      scope,
      sha256.convert(utf8.encode(canonicalRequest)).toString(),
    ].join('\n');
    final signingKey = _signingKey(dateStamp);
    final signature = hexEncode(
      Hmac(sha256, signingKey).convert(utf8.encode(stringToSign)).bytes,
    );
    return {
      ...headers,
      'X-Amz-Date': amzDate,
      'X-Amz-Content-Sha256': payloadHash,
      'Authorization': 'AWS4-HMAC-SHA256 '
          'Credential=$_accessKey/$scope, '
          'SignedHeaders=$signedHeaders, '
          'Signature=$signature',
    };
  }

  List<int> _signingKey(String dateStamp) {
    final kDate = Hmac(sha256, utf8.encode('AWS4$_secretKey'))
        .convert(utf8.encode(dateStamp))
        .bytes;
    final kRegion = Hmac(sha256, kDate)
        .convert(utf8.encode(config.region))
        .bytes;
    final kService = Hmac(sha256, kRegion).convert(utf8.encode('s3')).bytes;
    return Hmac(sha256, kService)
        .convert(utf8.encode('aws4_request'))
        .bytes;
  }

  String _canonicalQuery(Map<String, String> query) {
    final entries = query.entries.toList()
      ..sort((a, b) => a.key.compareTo(b.key));
    return entries
        .map((e) =>
            '${Uri.encodeComponent(e.key)}=${Uri.encodeComponent(e.value)}')
        .join('&');
  }

  String _amzDate(DateTime t) =>
      '${t.year.toString().padLeft(4, '0')}'
      '${t.month.toString().padLeft(2, '0')}'
      '${t.day.toString().padLeft(2, '0')}T'
      '${t.hour.toString().padLeft(2, '0')}'
      '${t.minute.toString().padLeft(2, '0')}'
      '${t.second.toString().padLeft(2, '0')}Z';

  String hexEncode(List<int> bytes) =>
      bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

  Future<http.StreamedResponse> _send(
    String method,
    Uri uri, {
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final headers = await _signedHeaders(method, uri);
    final req = http.Request(method, uri)..headers.addAll(headers);
    return _client.send(req).timeout(timeout);
  }

  @override
  Future<RemoteQuery<List<RemoteEntry>>> list(String path) async {
    try {
      final prefix = _key(path);
      final uri = _bucketUri(query: {
        'list-type': '2',
        'prefix': '$prefix/',
        'delimiter': '/',
        'max-keys': '1000',
      });
      final resp = await _send('GET', uri);
      final body = await _bodyOf(resp);
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        return RemoteQuery.fail(
          const [],
          _httpError('列目录', resp.statusCode, body),
        );
      }
      final doc = XmlDocument.parse(body);
      final base = '$prefix/';
      final entries = <RemoteEntry>[];
      for (final node in doc.findAllElements('Contents', namespace: '*')) {
        final key = node
                .findElements('Key', namespace: '*')
                .firstOrNull
                ?.innerText ??
            '';
        if (key.isEmpty || key.endsWith('/')) continue;
        final name = key.startsWith(base) ? key.substring(base.length) : key;
        if (name.isEmpty || name.contains('/')) continue;
        entries.add(RemoteEntry(
          name: name.split('/').last,
          path: name,
          size: int.tryParse(node
                  .findElements('Size', namespace: '*')
                  .firstOrNull
                  ?.innerText ??
              '') ??
              0,
          modified: DateTime.tryParse(node
                  .findElements('LastModified', namespace: '*')
                  .firstOrNull
                  ?.innerText ??
              ''),
        ));
      }
      for (final node in doc.findAllElements('CommonPrefixes', namespace: '*')) {
        final key = node
                .findElements('Prefix', namespace: '*')
                .firstOrNull
                ?.innerText ??
            '';
        if (key.isEmpty || !key.startsWith(base)) continue;
        final rest = key.substring(base.length);
        final name = rest.replaceAll(RegExp(r'/$'), '');
        if (name.isEmpty || name.contains('/')) continue;
        entries.add(RemoteEntry(
          name: name,
          path: name,
          isDirectory: true,
        ));
      }
      return RemoteQuery.ok(entries);
    } catch (e) {
      return RemoteQuery.fail(const [], _describe(e));
    }
  }

  @override
  Future<RemoteQuery<bool>> upload(
    String localPath,
    String remotePath, {
    void Function(int done, int total)? onProgress,
  }) async {
    try {
      final total = remoteFileLength(localPath);
      final uri = _objectUri(remotePath);
      final headers = await _signedHeaders('PUT', uri);
      final req = http.StreamedRequest('PUT', uri)
        ..headers.addAll(headers)
        ..contentLength = total;
      var done = 0;
      final counted = readRemoteFile(localPath).map((chunk) {
        done += chunk.length;
        onProgress?.call(done, total);
        return chunk;
      });
      final sending = _client.send(req).timeout(const Duration(minutes: 10));
      await counted.pipe(req.sink);
      final resp = await sending;
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        return RemoteQuery.fail(
          false,
          _httpError('上传', resp.statusCode, await _bodyOf(resp)),
        );
      }
      return const RemoteQuery.ok(true);
    } catch (e) {
      return RemoteQuery.fail(false, _describe(e));
    }
  }

  @override
  Future<RemoteQuery<bool>> download(
    String remotePath,
    String localPath, {
    void Function(int done, int total)? onProgress,
  }) async {
    try {
      final resp = await _send(
        'GET',
        _objectUri(remotePath),
        timeout: const Duration(minutes: 10),
      );
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        return RemoteQuery.fail(
          false,
          _httpError('下载', resp.statusCode, await _bodyOf(resp)),
        );
      }
      final total = int.tryParse(resp.headers['content-length'] ?? '') ?? 0;
      var done = 0;
      await writeRemoteFile(
        localPath,
        resp.stream.map((chunk) {
          done += chunk.length;
          onProgress?.call(done, total);
          return chunk;
        }),
      );
      return const RemoteQuery.ok(true);
    } catch (e) {
      return RemoteQuery.fail(false, _describe(e));
    }
  }

  @override
  Future<RemoteQuery<bool>> delete(String path) async {
    try {
      final resp = await _send('DELETE', _objectUri(path));
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        return RemoteQuery.fail(
          false,
          _httpError('删除', resp.statusCode, await _bodyOf(resp)),
        );
      }
      return const RemoteQuery.ok(true);
    } catch (e) {
      return RemoteQuery.fail(false, _describe(e));
    }
  }

  @override
  Future<RemoteQuery<bool>> createDirectory(String path) async {
    try {
      final key = '${_key(path).replaceAll(RegExp(r'/+$'), '')}/';
      final endpoint = Uri.parse(config.baseUrl);
      final uri = endpoint.replace(
        path: '/${Uri.encodeComponent(config.bucket)}/${key.split('/').map(Uri.encodeComponent).join('/')}',
      );
      final headers = await _signedHeaders('PUT', uri);
      final req = http.Request('PUT', uri)
        ..headers.addAll(headers)
        ..bodyBytes = const [];
      final resp = await _client.send(req);
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        return RemoteQuery.fail(
          false,
          _httpError('创建目录', resp.statusCode, await _bodyOf(resp)),
        );
      }
      return const RemoteQuery.ok(true);
    } catch (e) {
      return RemoteQuery.fail(false, _describe(e));
    }
  }

  /// 生成预签名 GET URL——链接由用户自己的 S3 服务端签发。
  Future<String> presignedUrl(String path, Duration expires) async {
    final now = _now().toUtc();
    final amzDate = _amzDate(now);
    final dateStamp = amzDate.substring(0, 8);
    final scope = '$dateStamp/${config.region}/s3/aws4_request';
    final uri = _objectUri(path);
    final query = <String, String>{
      'X-Amz-Algorithm': 'AWS4-HMAC-SHA256',
      'X-Amz-Credential': '$_accessKey/$scope',
      'X-Amz-Date': amzDate,
      'X-Amz-Expires': '${expires.inSeconds}',
      'X-Amz-SignedHeaders': 'host',
    };
    final signedUri = uri.replace(queryParameters: query);
    final hostHeader = signedUri.hasPort
        ? '${signedUri.host}:${signedUri.port}'
        : signedUri.host;
    final canonicalRequest = [
      'GET',
      signedUri.path.isEmpty ? '/' : signedUri.path,
      _canonicalQuery(query),
      'host:$hostHeader\n',
      'host',
      'UNSIGNED-PAYLOAD',
    ].join('\n');
    final stringToSign = [
      'AWS4-HMAC-SHA256',
      amzDate,
      scope,
      sha256.convert(utf8.encode(canonicalRequest)).toString(),
    ].join('\n');
    final signature = hexEncode(
      Hmac(sha256, _signingKey(dateStamp))
          .convert(utf8.encode(stringToSign))
          .bytes,
    );
    query['X-Amz-Signature'] = signature;
    return uri.replace(queryParameters: query).toString();
  }

  @override
  Future<RemoteQuery<RemoteShare?>> share(
    String path, {
    Duration expires = const Duration(days: 7),
  }) async {
    try {
      final url = await presignedUrl(path, expires);
      return RemoteQuery.ok(RemoteShare(
        url: url,
        kind: 'presigned',
        expiresAt: DateTime.now().add(expires),
        note: '由你的 S3 服务端签发的临时访问链接',
      ));
    } catch (e) {
      return RemoteQuery.fail(null, _describe(e));
    }
  }

  @override
  Future<RemoteQuery<RemoteCapabilities>> testConnection() async {
    try {
      final resp = await _send(
        'GET',
        _bucketUri(query: {'list-type': '2', 'max-keys': '1'}),
        timeout: const Duration(seconds: 12),
      );
      final body = await _bodyOf(resp);
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        return RemoteQuery.fail(
          _capabilities,
          _httpError('连接测试', resp.statusCode, body),
        );
      }
      return RemoteQuery.ok(_capabilities);
    } catch (e) {
      return RemoteQuery.fail(_capabilities, _describe(e));
    }
  }

  Future<String> _bodyOf(http.StreamedResponse resp) async {
    final response = await http.Response.fromStream(resp);
    return utf8.decode(response.bodyBytes, allowMalformed: true).trim();
  }

  String _httpError(String action, int code, String body) {
    final brief = body.length > 200 ? body.substring(0, 200) : body;
    return '$action失败：HTTP $code${brief.isEmpty ? '' : ' · $brief'}';
  }

  String _describe(Object e) =>
      e.toString().replaceFirst(RegExp(r'^[A-Za-z]+Exception:\s*'), '');

  @override
  void close() {
    if (_ownsClient) _client.close();
  }
}
