import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:xml/xml.dart';

import 'models.dart';
import 'remote_file_entry.dart';
import 'remote_storage.dart';

/// WebDAV 后端。
///
/// 只使用 WebDAV 标准方法（PROPFIND / MKCOL / PUT / GET / DELETE），
/// 因此可对接群晖、Nextcloud、ownCloud、nginx(WebDAV)、Apache mod_dav 等
/// 用户自建服务，**不需要任何官方服务端**。
class WebDavStorage extends RemoteStorage {
  WebDavStorage(this.config, {http.Client? client})
      : _client = client ?? http.Client(),
        _ownsClient = client == null;

  @override
  final RemoteServerConfig config;

  final http.Client _client;
  final bool _ownsClient;

  RemoteCapabilities _capabilities = const RemoteCapabilities();

  @override
  RemoteCapabilities get capabilities => _capabilities;

  Map<String, String> get _headers {
    final h = <String, String>{
      'Accept': 'application/xml, text/xml, */*',
    };
    if (config.username.isNotEmpty) {
      final token = base64.encode(
        utf8.encode('${config.username}:${_secret.isEmpty ? '' : _secret}'),
      );
      h['Authorization'] = 'Basic $token';
    }
    return h;
  }

  /// 凭据由外部注入（来自系统密钥环）；不写进配置、不落盘。
  String _secret = '';

  void setCredential(String secret) => _secret = secret;

  /// 供子类（如 Nextcloud OCS）复用同一套鉴权头。
  Map<String, String> get authHeaders => _headers;

  /// 供子类复用 HTTP 客户端。
  http.Client get client => _client;

  Uri _uri(String path) {
    final baseUri = Uri.parse(config.baseUrl);
    final full = _joinPath(_joinPath(baseUri.path, config.remoteDir), path);
    final encoded = full
        .split('/')
        .where((s) => s.isNotEmpty)
        .map(Uri.encodeComponent)
        .join('/');
    return baseUri.replace(
      path: '/$encoded',
      query: '',
      fragment: '',
    );
  }

  /// 以 remoteDir 为根拼接并规范化，拒绝 `..` 穿越。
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

  Future<http.StreamedResponse> _send(
    String method,
    Uri uri, {
    Map<String, String>? extra,
    Object? body,
    Duration timeout = const Duration(seconds: 30),
  }) {
    final req = http.Request(method, uri)..headers.addAll(_headers);
    if (extra != null) req.headers.addAll(extra);
    if (body is String) req.body = body;
    if (body is List<int>) req.bodyBytes = body;
    return _client.send(req).timeout(timeout);
  }

  @override
  Future<RemoteQuery<List<RemoteEntry>>> list(String path) async {
    try {
      final resp = await _send(
        'PROPFIND',
        _uri(path),
        extra: {
          'Depth': '1',
          'Content-Type': 'application/xml; charset=utf-8',
        },
        body: '<?xml version="1.0" encoding="utf-8"?>'
            '<D:propfind xmlns:D="DAV:"><D:allprop/></D:propfind>',
      );
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        return RemoteQuery.fail(
          const [],
          _httpError('列目录', resp.statusCode, await _bodyOf(resp)),
        );
      }
      final doc = XmlDocument.parse(await _bodyOf(resp));
      final basePath = Uri.parse(config.baseUrl).path;
      final entries = <RemoteEntry>[];
      // xml 包默认按「完整限定名」匹配；WebDAV 普遍使用 D: 前缀，
      // 必须传 namespace: '*' 才能按 local name 命中。
      for (final node in doc.findAllElements('response', namespace: '*')) {
        final href = node
                .findElements('href', namespace: '*')
                .firstOrNull
                ?.innerText ??
            '';
        if (href.isEmpty) continue;
        Uri parsed;
        try {
          parsed = Uri.parse(href);
        } catch (_) {
          continue;
        }
        var remotePath = parsed.path;
        if (basePath.isNotEmpty && remotePath.startsWith(basePath)) {
          remotePath = remotePath.substring(basePath.length);
        }
        remotePath = Uri.decodeComponent(remotePath);
        final dirPrefix = '${config.remoteDir}/';
        if (remotePath == config.remoteDir) continue;
        if (remotePath.startsWith(dirPrefix)) {
          remotePath = remotePath.substring(dirPrefix.length);
        } else if (remotePath.startsWith('${config.remoteDir.substring(1)}/')) {
          remotePath = remotePath.substring(config.remoteDir.length);
        } else if (remotePath.startsWith('/')) {
          remotePath = remotePath.substring(1);
        }
        final cleanPath = remotePath.replaceAll(RegExp(r'/$'), '');
        if (cleanPath.isEmpty) continue;
        // DAV 属性嵌在 response/propstat/prop 内，属于后代节点，
        // 必须用 findAllElements 而不是 findElements（后者只看直接子元素）。
        final isDir = node
            .findAllElements('resourcetype', namespace: '*')
            .any((e) => e.findElements('collection', namespace: '*').isNotEmpty);
        final displayName = node
                .findAllElements('displayname', namespace: '*')
                .firstOrNull
                ?.innerText.trim() ??
            '';
        final name = displayName.isEmpty
            ? cleanPath.split('/').last
            : displayName;
        entries.add(RemoteEntry(
          name: name,
          path: cleanPath,
          size: int.tryParse(node
                  .findAllElements('getcontentlength', namespace: '*')
                  .firstOrNull
                  ?.innerText ??
              '') ??
              0,
          modified: _parseHttpDate(node
                  .findAllElements('getlastmodified', namespace: '*')
                  .firstOrNull
                  ?.innerText ??
              ''),
          isDirectory: isDir,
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
      final uri = _uri(remotePath);
      final req = http.StreamedRequest('PUT', uri)
        ..headers.addAll(_headers)
        ..contentLength = total;
      var done = 0;
      final counted = readRemoteFile(localPath).map((chunk) {
        done += chunk.length;
        onProgress?.call(done, total);
        return chunk;
      });
      final sending = _client.send(req).timeout(
            const Duration(minutes: 10),
          );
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
        _uri(remotePath),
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
      final counted = resp.stream.map((chunk) {
        done += chunk.length;
        onProgress?.call(done, total);
        return chunk;
      });
      await writeRemoteFile(localPath, counted);
      return const RemoteQuery.ok(true);
    } catch (e) {
      return RemoteQuery.fail(false, _describe(e));
    }
  }

  @override
  Future<RemoteQuery<bool>> delete(String path) async {
    try {
      final resp = await _send('DELETE', _uri(path));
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
      final segments = path.split('/').where((s) => s.isNotEmpty).toList();
      var current = '';
      for (final seg in segments) {
        current = '$current/$seg';
        final resp = await _send('MKCOL', _uri(current));
        // 405 表示目录已存在，视为成功。
        if (resp.statusCode >= 400 && resp.statusCode != 405) {
          return RemoteQuery.fail(
            false,
            _httpError('创建目录', resp.statusCode, await _bodyOf(resp)),
          );
        }
        await resp.stream.drain<void>();
      }
      return const RemoteQuery.ok(true);
    } catch (e) {
      return RemoteQuery.fail(false, _describe(e));
    }
  }

  @override
  Future<RemoteQuery<RemoteShare?>> share(
    String path, {
    Duration expires = const Duration(days: 7),
  }) async {
    return const RemoteQuery.fail(
      null,
      'WebDAV 服务端不提供原生分享链接 API；请改用 S3 兼容或 Nextcloud 类型。',
    );
  }

  @override
  Future<RemoteQuery<RemoteCapabilities>> testConnection() async {
    try {
      final resp = await _send(
        'PROPFIND',
        _uri(''),
        extra: {
          'Depth': '0',
          'Content-Type': 'application/xml; charset=utf-8',
        },
        body: '<?xml version="1.0" encoding="utf-8"?>'
            '<D:propfind xmlns:D="DAV:"><D:propname/></D:propfind>',
        timeout: const Duration(seconds: 12),
      );
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        return RemoteQuery.fail(
          _capabilities,
          _httpError('连接测试', resp.statusCode, await _bodyOf(resp)),
        );
      }
      await resp.stream.drain<void>();
      _capabilities = const RemoteCapabilities(
        canList: true,
        canUpload: true,
        canDownload: true,
        canDelete: true,
        canMkdir: true,
        canShare: false,
      );
      return RemoteQuery.ok(_capabilities);
    } catch (e) {
      return RemoteQuery.fail(_capabilities, _describe(e));
    }
  }

  /// WebDAV 的 getlastmodified 是 HTTP 日期（RFC 1123），DateTime.parse 不支持。
  DateTime? _parseHttpDate(String raw) {
    final value = raw.trim();
    if (value.isEmpty) return null;
    final iso = DateTime.tryParse(value);
    if (iso != null) return iso;
    final match = RegExp(
      r'^\w{3},\s+(\d{1,2})\s+(\w{3})\s+(\d{4})\s+(\d{2}):(\d{2}):(\d{2})\s+GMT$',
    ).firstMatch(value);
    if (match == null) return null;
    const months = [
      'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
      'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
    ];
    final month = months.indexOf(match.group(2)!) + 1;
    if (month == 0) return null;
    return DateTime.utc(
      int.parse(match.group(3)!),
      month,
      int.parse(match.group(1)!),
      int.parse(match.group(4)!),
      int.parse(match.group(5)!),
      int.parse(match.group(6)!),
    );
  }

  Future<String> _bodyOf(http.StreamedResponse resp) async {
    final response = await http.Response.fromStream(resp);
    return utf8.decode(response.bodyBytes, allowMalformed: true).trim();
  }

  String _httpError(String action, int code, String body) {
    final brief = body.length > 200 ? body.substring(0, 200) : body;
    return '$action失败：HTTP $code${brief.isEmpty ? '' : ' · $brief'}';
  }

  String _describe(Object e) {
    final raw = e.toString();
    return raw.replaceFirst(RegExp(r'^[A-Za-z]+Exception:\s*'), '');
  }

  @override
  void close() {
    if (_ownsClient) _client.close();
  }
}
