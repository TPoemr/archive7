import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:http/http.dart' as http;

import '../sync_backend.dart';
import 'seafile_models.dart';

class SeafileRequestControl {
  SeafileRequestControl();

  bool cancelled = false;
  final Set<http.Client> _clients = {};

  void register(http.Client client) => _clients.add(client);

  void unregister(http.Client client) {
    _clients.remove(client);
    client.close();
  }

  void cancel() {
    cancelled = true;
    for (final client in _clients.toList()) {
      unregister(client);
    }
  }

  void checkCancelled() {
    if (cancelled) {
      throw const SyncException(SyncFailureCode.cancelled, '同步已取消');
    }
  }
}

class SeafileRepositoryInfo {
  const SeafileRepositoryInfo({
    required this.id,
    required this.name,
    required this.permission,
    required this.encrypted,
    this.size = 0,
  });

  final String id;
  final String name;
  final String permission;
  final bool encrypted;
  final int size;

  SyncRepository toSyncRepository() => SyncRepository(
        id: id,
        name: name,
        permission: permission,
        encrypted: encrypted,
      );
}

class SeafileAccountInfo {
  const SeafileAccountInfo(
      {this.name = '', this.usedBytes = 0, int? quotaBytes})
      : quotaBytes = quotaBytes == null || quotaBytes < 0 ? null : quotaBytes;

  final String name;
  final int usedBytes;
  final int? quotaBytes;
}

class SeafileRemoteChild {
  const SeafileRemoteChild({
    required this.name,
    required this.kind,
    this.size = 0,
    this.hash,
    this.version,
  });

  final String name;
  final SeafileEntryKind kind;
  final int size;
  final String? hash;
  final String? version;
}

class SeafileOpenDownload {
  SeafileOpenDownload(this.response, this._close);

  final http.StreamedResponse response;
  final Future<void> Function() _close;

  Future<void> close() => _close();
}

/// Thin REST client. URLs, response bodies and credentials are never logged.
class SeafileClient {
  SeafileClient({
    required this.serverOrigin,
    required this.control,
    http.Client Function()? clientFactory,
    this.requestTimeout = const Duration(seconds: 30),
  }) : _clientFactory = clientFactory ?? http.Client.new;

  final String serverOrigin;
  final SeafileRequestControl control;
  final http.Client Function() _clientFactory;
  final Duration requestTimeout;
  String? _token;

  void setToken(String token) => _token = token;

  Uri get _base => Uri.parse(serverOrigin);

  Uri api(String path, [Map<String, String>? query]) => _base.replace(
        path: '${_base.path.replaceAll(RegExp(r'/+$'), '')}/api2/$path',
        queryParameters: query,
      );

  Future<Map<String, String>> _headers({bool authenticated = true}) async {
    control.checkCancelled();
    return {
      'accept': 'application/json',
      if (authenticated) 'Authorization': 'Token ${_token ?? ''}',
    };
  }

  Future<String> authenticate(String username, String password) async {
    final request = http.Request('POST', api('auth-token/'))
      ..bodyFields = {'username': username, 'password': password};
    final response = await _send(request, authenticated: false);
    final token = _decodeObject(response)['token']?.toString() ?? '';
    if (token.isEmpty) {
      throw const SyncException(SyncFailureCode.authRequired, '认证响应缺少 token');
    }
    return token;
  }

  Future<void> ping() => _json('auth/ping/');

  Future<SeafileAccountInfo> accountInfo() async {
    final json = await _json('account/info/');
    return SeafileAccountInfo(
      name: '${json['name'] ?? json['email'] ?? json['username'] ?? ''}',
      usedBytes:
          _int(json['usage'] ?? json['used_bytes'] ?? json['space_used']),
      quotaBytes: _nullablePositiveInt(
          json['total'] ?? json['quota'] ?? json['quota_total']),
    );
  }

  Future<List<SeafileRepositoryInfo>> repositories() async {
    final decoded = await _json('repos/');
    final values = decoded is List
        ? decoded
        : (decoded is Map ? decoded['repos'] ?? decoded['libraries'] : null);
    if (values is! List) {
      throw const SyncException(SyncFailureCode.protocol, '仓库列表响应格式无效');
    }
    return values
        .whereType<Map>()
        .map((value) {
          final json = Map<String, dynamic>.from(value);
          return SeafileRepositoryInfo(
            id: '${json['id'] ?? json['repo_id'] ?? ''}',
            name: '${json['name'] ?? ''}',
            permission: '${json['permission'] ?? 'rw'}',
            encrypted: _bool(json['encrypted']),
            size: _int(json['size'] ?? json['repo_size']),
          );
        })
        .where((repo) => _validRepoId(repo.id))
        .toList(growable: false);
  }

  Future<List<SeafileRemoteChild>> listDirectory(
    String repoId,
    String path,
  ) async {
    final decoded = await _json('repos/$repoId/dir/', {'p': _apiPath(path)});
    if (decoded is! List) {
      throw const SyncException(SyncFailureCode.protocol, '目录列表响应格式无效');
    }
    final result = <SeafileRemoteChild>[];
    for (final value in decoded.whereType<Map>()) {
      final json = Map<String, dynamic>.from(value);
      final name = '${json['name'] ?? ''}';
      if (!isSafeRelativeSyncPath(name) || name.contains('/')) {
        throw const SyncException(
          SyncFailureCode.invalidPath,
          '服务器返回了不安全的文件名',
        );
      }
      final type = '${json['type'] ?? 'file'}';
      if (type != 'file' && type != 'dir') {
        throw const SyncException(
          SyncFailureCode.unsupported,
          '服务器目录包含不支持的项目类型',
        );
      }
      result.add(SeafileRemoteChild(
        name: name,
        kind:
            type == 'dir' ? SeafileEntryKind.directory : SeafileEntryKind.file,
        size: _int(json['size']),
        hash: _sha256(json['sha256'] ?? json['content_hash'] ?? json['hash']),
        version: (json['id'] ?? json['version'] ?? json['mtime'])?.toString(),
      ));
    }
    return result;
  }

  Future<void> mkdir(String repoId, String parent, String name) async {
    final path = parent.isEmpty ? name : '$parent/$name';
    final request =
        http.Request('POST', api('repos/$repoId/dir/', {'p': _apiPath(path)}))
          ..headers.addAll(await _headers())
          ..bodyFields = {'operation': 'mkdir'};
    await _send(request);
  }

  Future<void> delete(String repoId, String path,
      {required bool directory}) async {
    final request = http.Request(
      'DELETE',
      api('repos/$repoId/${directory ? 'dir' : 'file'}/',
          {'p': _apiPath(path)}),
    )..headers.addAll(await _headers());
    await _send(request);
  }

  Future<Uri> uploadLink(String repoId, String parent) async {
    final decoded =
        await _json('repos/$repoId/upload-link/', {'p': _apiPath(parent)});
    final raw = decoded is String
        ? decoded
        : decoded is Map
            ? decoded['url'] ?? decoded['upload_url']
            : null;
    return _validatedLink('$raw');
  }

  Future<Uri> downloadLink(String repoId, String path) async {
    final decoded = await _json('repos/$repoId/file/', {'p': _apiPath(path)});
    final raw = decoded is String
        ? decoded
        : decoded is Map
            ? decoded['download_url'] ?? decoded['url']
            : null;
    return _validatedLink('$raw');
  }

  Future<void> upload({
    required String repoId,
    required String remotePath,
    required String filePath,
    required int size,
    required Stream<List<int>> body,
    required void Function(int bytes, int bytesPerSecond) onProgress,
    bool replace = true,
  }) async {
    final parent = parentRemotePath(remotePath);
    final name = baseRemotePath(remotePath);
    final link = await uploadLink(repoId, parent);
    control.checkCancelled();
    final boundary =
        'qzip-${DateTime.now().microsecondsSinceEpoch}-${identityHashCode(this)}';
    final parentField = parent.isEmpty ? '/' : '/$parent/';
    final fields = <String, String>{
      'parent_dir': parentField,
      'replace': replace ? '1' : '0',
    };
    final retJson = link
        .replace(queryParameters: {...link.queryParameters, 'ret-json': '1'});
    final prefix = <int>[];
    for (final field in fields.entries) {
      prefix.addAll(utf8.encode(
        '--$boundary\r\nContent-Disposition: form-data; name="${field.key}"\r\n\r\n${field.value}\r\n',
      ));
    }
    prefix.addAll(utf8.encode(
      '--$boundary\r\nContent-Disposition: form-data; name="file"; filename="${_headerName(name)}"\r\n'
      'Content-Type: application/octet-stream\r\n\r\n',
    ));
    final suffix = utf8.encode('\r\n--$boundary--\r\n');
    final request = http.StreamedRequest('POST', retJson)
      ..headers['content-type'] = 'multipart/form-data; boundary=$boundary'
      ..contentLength = prefix.length + size + suffix.length;
    final stopwatch = Stopwatch()..start();
    var transferred = 0;
    Stream<List<int>> counted() async* {
      await for (final chunk in body) {
        control.checkCancelled();
        if (chunk.isEmpty) continue;
        transferred += chunk.length;
        final elapsed = stopwatch.elapsedMilliseconds;
        final speed = elapsed <= 0 ? 0 : (transferred * 1000 ~/ elapsed);
        onProgress(transferred, speed);
        yield chunk;
      }
    }

    final bodyDone = _writeMultipartBody(
      request.sink,
      prefix,
      counted(),
      suffix,
    );
    // Temporary upload URLs are self-contained. Never forward the API token,
    // including when the link happens to be on the same origin.
    try {
      late http.Response response;
      await Future.wait([
        _send(request, authenticated: false).then((value) {
          response = value;
          return value;
        }),
        bodyDone,
      ]);
      if (!replace) {
        final decoded = _decodeObject(response);
        if (decoded is List && decoded.isNotEmpty) {
          final uploaded = decoded.first;
          final actualName =
              uploaded is Map ? uploaded['name']?.toString() : null;
          if (actualName != null && actualName != name) {
            throw const SyncException(
              SyncFailureCode.conflict,
              '上传期间服务器出现同名文件，已保留服务器版本，请处理冲突',
            );
          }
        }
      }
    } catch (_) {
      // Closing the socket during cancellation can fail either the request or
      // the multipart writer. Preserve cancellation instead of mapping the
      // resulting transport/sink error to a sync failure.
      control.checkCancelled();
      rethrow;
    }
  }

  Future<void> _writeMultipartBody(
    StreamSink<List<int>> sink,
    List<int> prefix,
    Stream<List<int>> body,
    List<int> suffix,
  ) async {
    sink.add(prefix);
    await sink.addStream(body);
    sink.add(suffix);
    await sink.close();
  }

  Future<SeafileOpenDownload> openDownload(String repoId, String path) async {
    final link = await downloadLink(repoId, path);
    control.checkCancelled();
    final request = http.Request('GET', link);
    return _open(request, authenticated: false);
  }

  Future<String> hashRemoteFile(String repoId, String path) async {
    final download = await openDownload(repoId, path);
    final digest = _Sha256Digest();
    try {
      await for (final chunk
          in download.response.stream.timeout(requestTimeout)) {
        control.checkCancelled();
        digest.add(chunk);
      }
      return digest.finish();
    } catch (_) {
      control.checkCancelled();
      rethrow;
    } finally {
      await download.close();
    }
  }

  String _apiPath(String path) {
    final normalized = normalizeRemotePath(path);
    return normalized.isEmpty ? '/' : '/$normalized';
  }

  Uri _validatedLink(String raw) {
    final uri = Uri.tryParse(raw.trim());
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        !uri.hasAuthority ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty) {
      throw const SyncException(
        SyncFailureCode.protocol,
        '服务器返回了不安全的临时链接',
      );
    }
    return uri;
  }

  static bool _validRepoId(String value) =>
      RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(value);

  static String? _sha256(Object? value) {
    final raw = value?.toString().trim().toLowerCase() ?? '';
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(raw)) return null;
    return raw;
  }

  static int _int(Object? value) =>
      value is num ? value.toInt() : int.tryParse('$value') ?? 0;

  static int? _nullablePositiveInt(Object? value) {
    final parsed = _int(value);
    return parsed > 0 ? parsed : null;
  }

  static bool _bool(Object? value) =>
      value == true || value == 1 || value == '1' || value == 'true';

  static String _headerName(String value) =>
      value.replaceAll('\\', '\\\\').replaceAll('"', '\\"');

  Future<dynamic> _json(String path, [Map<String, String>? query]) async {
    final request = http.Request('GET', api(path, query))
      ..headers.addAll(await _headers());
    final response = await _send(request);
    if (response.body.trim().isEmpty) return <String, dynamic>{};
    return _decodeObject(response);
  }

  dynamic _decodeObject(http.Response response) {
    try {
      return jsonDecode(utf8.decode(response.bodyBytes));
    } on FormatException {
      throw const SyncException(SyncFailureCode.protocol, '服务器 JSON 响应无效');
    }
  }

  Future<http.Response> _send(
    http.BaseRequest request, {
    bool authenticated = true,
  }) async {
    if (authenticated) request.headers.addAll(await _headers());
    final response = await _withClient((client) => client.send(request).then(
          (streamed) => http.Response.fromStream(streamed),
        ));
    _checkStatus(response.statusCode, response.body);
    return response;
  }

  Future<SeafileOpenDownload> _open(
    http.BaseRequest request, {
    bool authenticated = true,
  }) async {
    if (authenticated) request.headers.addAll(await _headers());
    final client = _clientFactory();
    control.register(client);
    try {
      final response = await client.send(request).timeout(requestTimeout);
      if (response.statusCode < 200 || response.statusCode >= 300) {
        final bytes = await response.stream.toBytes().timeout(requestTimeout);
        _checkStatus(
            response.statusCode, utf8.decode(bytes, allowMalformed: true));
      }
      return SeafileOpenDownload(
        response,
        () async => control.unregister(client),
      );
    } catch (_) {
      control.unregister(client);
      control.checkCancelled();
      rethrow;
    }
  }

  Future<T> _withClient<T>(
      Future<T> Function(http.Client client) action) async {
    control.checkCancelled();
    final client = _clientFactory();
    control.register(client);
    try {
      return await action(client).timeout(requestTimeout);
    } catch (error) {
      // A cancelled request often surfaces as a socket/stream error first.
      control.checkCancelled();
      if (error is SyncException) rethrow;
      if (error is TimeoutException) {
        throw const SyncException(SyncFailureCode.timeout, 'Seafile 请求超时',
            retryable: true);
      }
      if (error is HandshakeException) {
        throw const SyncException(SyncFailureCode.tls, 'Seafile TLS 握手失败',
            retryable: true);
      }
      if (error is SocketException) {
        throw const SyncException(SyncFailureCode.network, '无法连接 Seafile 服务器',
            retryable: true);
      }
      if (error is http.ClientException) {
        throw const SyncException(SyncFailureCode.network, 'Seafile 网络请求失败',
            retryable: true);
      }
      if (error is FileSystemException) {
        throw _fileError(error);
      }
      throw const SyncException(SyncFailureCode.protocol, 'Seafile 请求处理失败');
    } finally {
      control.unregister(client);
    }
  }

  void _checkStatus(int status, String body) {
    final lowerBody = body.toLowerCase();
    SyncException? failure;
    if (status == 401 || status == 403) {
      failure =
          const SyncException(SyncFailureCode.authRequired, 'Seafile 认证或授权失效');
    } else if (status == 440 || status == 441) {
      failure =
          const SyncException(SyncFailureCode.encryptedRepository, '加密资料库需要密码');
    } else if (status == 404) {
      failure = const SyncException(SyncFailureCode.notFound, 'Seafile 路径不存在');
    } else if (status == 409) {
      failure = const SyncException(SyncFailureCode.conflict, 'Seafile 报告路径冲突');
    } else if (status == 507 ||
        status == 443 ||
        status == 413 ||
        ((status == 500 || status == 400) &&
            (lowerBody.contains('quota') || lowerBody.contains('space')))) {
      failure = const SyncException(
          SyncFailureCode.quotaExceeded, 'Seafile 存储配额不足',
          retryable: false);
    } else if (status == 400 || status == 422 || status == 440) {
      failure =
          const SyncException(SyncFailureCode.invalidPath, 'Seafile 拒绝了路径或文件名');
    } else if (status == 429 || status >= 500) {
      failure = const SyncException(SyncFailureCode.network, 'Seafile 服务器暂时不可用',
          retryable: true);
    } else if (status < 200 || status >= 300) {
      failure = SyncException(
          SyncFailureCode.protocol, 'Seafile 返回意外 HTTP 状态 $status');
    }
    if (failure != null) throw failure;
  }

  static SyncException _fileError(FileSystemException error) {
    if (error.osError?.errorCode == 28) {
      return const SyncException(SyncFailureCode.diskSpace, '本地磁盘空间不足');
    }
    return const SyncException(SyncFailureCode.unknown, '本地文件读写失败');
  }
}

// Kept private so callers cannot accidentally substitute a non-cryptographic
// digest for content equality.
class _Sha256Digest {
  final _DigestCollector _collector = _DigestCollector();
  late final ByteConversionSink _sink;

  _Sha256Digest() {
    _sink = crypto.sha256.startChunkedConversion(_collector);
  }

  void add(List<int> bytes) => _sink.add(bytes);

  String finish() {
    _sink.close();
    return _collector.value.toString();
  }
}

class _DigestCollector implements Sink<crypto.Digest> {
  crypto.Digest? value;

  @override
  void add(crypto.Digest digest) => value = digest;

  @override
  void close() {}
}
