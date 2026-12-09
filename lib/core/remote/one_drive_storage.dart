import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import 'models.dart';
import 'oauth.dart';
import 'remote_storage.dart';

/// OneDrive 后端（Microsoft Graph API）。
///
/// 走标准 Graph REST：
/// - 列目录 `GET /me/drive/root:/<path>:/children`
/// - 上传 `PUT /me/drive/root:/<path>:/content`（≤4 MiB 直传）
/// - 大文件走 upload session（`createUploadSession` + 分段 PUT）
/// - 下载 `GET /me/drive/root:/<path>:/content`
/// - 删除 `DELETE /me/drive/items/<id>`
/// - 分享 `POST /me/drive/items/<id>/createLink`
///
/// 不内置官方 client_id：由用户自带 Azure 应用注册（BYO client），
/// 客户端密钥与 refresh token 只进系统密钥环。
class OneDriveStorage extends RemoteStorage {
  OneDriveStorage(
    this.config, {
    http.Client? client,
    String graphBase = 'https://graph.microsoft.com/v1.0',
    String tokenEndpoint = '',
  })  : _client = client ?? http.Client(),
        _ownsClient = client == null,
        _graphBase = graphBase,
        _tokenEndpointOverride = tokenEndpoint;

  @override
  final RemoteServerConfig config;

  final http.Client _client;
  final bool _ownsClient;
  final String _graphBase;
  final String _tokenEndpointOverride;

  /// 直传上限；超过则走 upload session。Graph 的硬限制是 4 MiB。
  static const int simpleUploadLimit = 4 * 1024 * 1024;

  /// upload session 单段大小必须是 320 KiB 的整数倍。
  static const int chunkSize = 320 * 1024 * 10;

  OAuthTokens? _tokens;
  String _clientSecret = '';

  /// 凭据由外部注入（来自系统密钥环）。
  void setTokens(OAuthTokens? tokens) => _tokens = tokens;

  void setClientSecret(String secret) => _clientSecret = secret;

  OAuthTokens? get tokens => _tokens;

  /// Azure AD 令牌端点；租户来自配置，默认 `common`。
  Uri get tokenEndpoint {
    if (_tokenEndpointOverride.isNotEmpty) {
      return Uri.parse(_tokenEndpointOverride);
    }
    final tenant = config.oauthTenant.trim().isEmpty
        ? 'common'
        : config.oauthTenant.trim();
    return Uri.parse('https://login.microsoftonline.com/$tenant/oauth2/v2.0/token');
  }

  Uri get deviceCodeEndpoint => Uri.parse(
        'https://login.microsoftonline.com/'
        '${config.oauthTenant.trim().isEmpty ? 'common' : config.oauthTenant.trim()}'
        '/oauth2/v2.0/devicecode',
      );

  /// Graph 需要的权限：读写文件 + 创建分享链接。
  static const String defaultScope =
      'offline_access Files.ReadWrite.All';

  final RemoteCapabilities _capabilities = const RemoteCapabilities(
    canList: true,
    canUpload: true,
    canDownload: true,
    canDelete: true,
    canMkdir: true,
    canShare: true,
    shareMode: 'graph',
    canMove: true,
    maxUploadBytes: 0,
  );

  @override
  RemoteCapabilities get capabilities => _capabilities;

  /// 把接口路径映射成 Graph 的 `root:/a/b:` 形式。
  String _graphPath(String path) {
    final base = config.remoteDir.replaceAll(RegExp(r'^/+|/+$'), '');
    final child = path.replaceAll(RegExp(r'^/+'), '');
    final joined = [base, child].where((s) => s.isNotEmpty).join('/');
    if (joined.isEmpty) return '';
    // 路径里的每一段都要单独编码，但 `/` 与 `:` 保持原样。
    return joined.split('/').map(Uri.encodeComponent).join('/');
  }

  /// 确保访问令牌有效；过期则先刷新。
  Future<RemoteQuery<String>> _accessToken() async {
    final t = _tokens;
    if (t == null || t.accessToken.isEmpty) {
      return const RemoteQuery.fail('', '尚未授权：请先完成 OneDrive 登录');
    }
    if (!t.isExpired) return RemoteQuery.ok(t.accessToken);
    if (t.refreshToken.isEmpty) {
      return const RemoteQuery.fail('', '访问令牌已过期且没有 refresh token，需要重新登录');
    }
    if (config.oauthClientId.trim().isEmpty) {
      return const RemoteQuery.fail('', '缺少 OAuth 客户端 ID，无法刷新令牌');
    }
    final refreshed = await OAuthRefresher(client: _client).refresh(
      tokenEndpoint: tokenEndpoint,
      clientId: config.oauthClientId.trim(),
      refreshToken: t.refreshToken,
      clientSecret: _clientSecret,
      scope: defaultScope,
    );
    if (!refreshed.ok) {
      return RemoteQuery.fail('', refreshed.error ?? '刷新令牌失败');
    }
    _tokens = refreshed.tokens;
    return RemoteQuery.ok(refreshed.tokens!.accessToken);
  }

  Map<String, String> _headers(String token) => {
        'Authorization': 'Bearer $token',
        'Accept': 'application/json',
      };

  RemoteQuery<T> _fail<T>(T empty, String message) =>
      RemoteQuery.fail(empty, message);

  /// 把 Graph 错误体翻译成可执行提示。
  static String _graphError(int status, String body) {
    String code = '';
    String message = '';
    try {
      final data = jsonDecode(body);
      if (data is Map) {
        final err = data['error'];
        if (err is Map) {
          code = err['code']?.toString() ?? '';
          message = err['message']?.toString() ?? '';
        }
      }
    } catch (_) {}
    final reason = switch (status) {
      401 => '授权无效或已过期，请重新登录',
      403 => '权限不足：请确认已同意 Files.ReadWrite.All',
      404 => '目标不存在（路径或项目 ID 错误）',
      409 => '存在同名条目冲突',
      429 => '请求过于频繁，请稍后重试',
      507 => 'OneDrive 配额不足',
      _ => 'Graph 请求失败（HTTP $status${code.isEmpty ? '' : '，$code'}）',
    };
    return message.isEmpty ? reason : '$reason：$message';
  }

  @override
  Future<RemoteQuery<RemoteCapabilities>> testConnection() async {
    if (config.oauthClientId.trim().isEmpty) {
      return _fail(
        const RemoteCapabilities(canDelete: false),
        '请先填写 Azure 应用（客户端）ID',
      );
    }
    final token = await _accessToken();
    if (token.failed) {
      return _fail(const RemoteCapabilities(canDelete: false), token.error!);
    }
    try {
      final uri = Uri.parse('$_graphBase/me/drive').replace(
        queryParameters: const {'\$select': 'driveType,quota'},
      );
      final response = await _client
          .get(uri, headers: _headers(token.data))
          .timeout(const Duration(seconds: 20));
      if (response.statusCode < 200 || response.statusCode >= 300) {
        return _fail(
          const RemoteCapabilities(canDelete: false),
          _graphError(response.statusCode, response.body),
        );
      }
      String label = 'OneDrive';
      try {
        final data = jsonDecode(response.body);
        if (data is Map) {
          final type = data['driveType']?.toString() ?? '';
          if (type.isNotEmpty) label = 'OneDrive（$type）';
        }
      } catch (_) {}
      return RemoteQuery.ok(
        RemoteCapabilities(
          canDelete: true,
          shareMode: 'graph',
          canMove: true,
          backendLabel: label,
        ),
      );
    } on TimeoutException {
      return _fail(const RemoteCapabilities(canDelete: false), '连接 Graph 超时');
    } catch (e) {
      return _fail(const RemoteCapabilities(canDelete: false), '连接 Graph 失败：$e');
    }
  }

  @override
  Future<RemoteQuery<List<RemoteEntry>>> list(String path) async {
    final token = await _accessToken();
    if (token.failed) return _fail(const <RemoteEntry>[], token.error!);
    final graphPath = _graphPath(path);
    final suffix = graphPath.isEmpty ? 'root/children' : 'root:/$graphPath:/children';
    final uri = Uri.parse(
      '$_graphBase/me/drive/$suffix'
      '?\$select=id,name,size,lastModifiedDateTime,folder,file'
      '&\$top=200',
    );
    try {
      final response = await _client
          .get(uri, headers: _headers(token.data))
          .timeout(const Duration(seconds: 25));
      if (response.statusCode < 200 || response.statusCode >= 300) {
        return _fail(
          const <RemoteEntry>[],
          _graphError(response.statusCode, response.body),
        );
      }
      final data = jsonDecode(response.body);
      final values = data is Map ? data['value'] : null;
      if (values is! List) {
        return _fail(const <RemoteEntry>[], 'Graph 返回结构异常：缺少 value 数组');
      }
      final out = <RemoteEntry>[];
      for (final item in values) {
        if (item is! Map) continue;
        final name = item['name']?.toString() ?? '';
        if (name.isEmpty) continue;
        final isDir = item['folder'] != null;
        out.add(RemoteEntry(
          name: name,
          path: path.isEmpty ? name : '$path/$name',
          size: int.tryParse('${item['size'] ?? 0}') ?? 0,
          modified: DateTime.tryParse(
            item['lastModifiedDateTime']?.toString() ?? '',
          ),
          isDirectory: isDir,
        ));
      }
      out.sort((a, b) {
        if (a.isDirectory != b.isDirectory) return a.isDirectory ? -1 : 1;
        return a.name.toLowerCase().compareTo(b.name.toLowerCase());
      });
      return RemoteQuery.ok(out);
    } on TimeoutException {
      return _fail(const <RemoteEntry>[], '列目录超时');
    } catch (e) {
      return _fail(const <RemoteEntry>[], '列目录失败：$e');
    }
  }

  @override
  Future<RemoteQuery<bool>> upload(
    String localPath,
    String remotePath, {
    void Function(int done, int total)? onProgress,
  }) async {
    final file = File(localPath);
    if (!await file.exists()) return _fail(false, '本地文件不存在：$localPath');
    final total = await file.length();
    final token = await _accessToken();
    if (token.failed) return _fail(false, token.error!);
    final graphPath = _graphPath(remotePath);
    if (graphPath.isEmpty) return _fail(false, '目标路径不能为空');

    // 先确保父目录存在，否则 Graph 会返回 404。
    final parent = _parentOf(remotePath);
    if (parent.isNotEmpty) {
      final mk = await createDirectory(parent);
      if (mk.failed) return _fail(false, mk.error!);
    }

    try {
      if (total <= simpleUploadLimit) {
        onProgress?.call(0, total);
        final response = await _client
            .put(
              Uri.parse('$_graphBase/me/drive/root:/$graphPath:/content'),
              headers: {
                ..._headers(token.data),
                'Content-Type': 'application/octet-stream',
              },
              body: await file.readAsBytes(),
            )
            .timeout(const Duration(minutes: 5));
        if (response.statusCode < 200 || response.statusCode >= 300) {
          return _fail(false, _graphError(response.statusCode, response.body));
        }
        onProgress?.call(total, total);
        return const RemoteQuery.ok(true);
      }
      return await _uploadSession(file, graphPath, total, token.data, onProgress);
    } on TimeoutException {
      return _fail(false, '上传超时');
    } catch (e) {
      return _fail(false, '上传失败：$e');
    }
  }

  Future<RemoteQuery<bool>> _uploadSession(
    File file,
    String graphPath,
    int total,
    String token,
    void Function(int, int)? onProgress,
  ) async {
    final create = await _client
        .post(
          Uri.parse('$_graphBase/me/drive/root:/$graphPath:/createUploadSession'),
          headers: {
            ..._headers(token),
            'Content-Type': 'application/json',
          },
          body: jsonEncode({
            'item': {
              // 覆盖同名文件，而不是报冲突。
              '@microsoft.graph.conflictBehavior': 'replace',
            },
          }),
        )
        .timeout(const Duration(seconds: 30));
    if (create.statusCode < 200 || create.statusCode >= 300) {
      return _fail(false, _graphError(create.statusCode, create.body));
    }
    final data = jsonDecode(create.body);
    final uploadUrl = data is Map ? data['uploadUrl']?.toString() ?? '' : '';
    if (uploadUrl.isEmpty) {
      return _fail(false, 'createUploadSession 未返回 uploadUrl');
    }

    final raf = await file.open();
    try {
      var offset = 0;
      while (offset < total) {
        final end = (offset + chunkSize).clamp(0, total);
        await raf.setPosition(offset);
        final chunk = await raf.read(end - offset);
        final response = await _client
            .put(
              Uri.parse(uploadUrl),
              headers: {
                'Content-Length': '${chunk.length}',
                'Content-Range': 'bytes $offset-${end - 1}/$total',
              },
              body: chunk,
            )
            .timeout(const Duration(minutes: 5));
        // 202 = 分段已接收；200/201 = 全部完成。
        if (response.statusCode != 202 &&
            response.statusCode != 200 &&
            response.statusCode != 201) {
          return _fail(false, _graphError(response.statusCode, response.body));
        }
        offset = end;
        onProgress?.call(offset, total);
        if (response.statusCode == 200 || response.statusCode == 201) break;
      }
      return const RemoteQuery.ok(true);
    } finally {
      await raf.close();
    }
  }

  @override
  Future<RemoteQuery<bool>> download(
    String remotePath,
    String localPath, {
    void Function(int done, int total)? onProgress,
  }) async {
    final token = await _accessToken();
    if (token.failed) return _fail(false, token.error!);
    final graphPath = _graphPath(remotePath);
    try {
      final request = http.Request(
        'GET',
        Uri.parse('$_graphBase/me/drive/root:/$graphPath:/content'),
      )..headers.addAll(_headers(token.data));
      final streamed = await _client.send(request).timeout(
            const Duration(seconds: 30),
          );
      if (streamed.statusCode < 200 || streamed.statusCode >= 300) {
        final body = await streamed.stream.bytesToString();
        return _fail(false, _graphError(streamed.statusCode, body));
      }
      final total = streamed.contentLength ?? 0;
      final sink = File(localPath).openWrite();
      var done = 0;
      onProgress?.call(0, total);
      try {
        await for (final chunk in streamed.stream) {
          sink.add(chunk);
          done += chunk.length;
          onProgress?.call(done, total);
        }
      } finally {
        await sink.close();
      }
      // 长度已知时校验落盘大小，避免把截断的下载当成成功。
      if (total > 0) {
        final actual = await File(localPath).length();
        if (actual != total) {
          return _fail(false, '下载不完整：期望 $total 字节，实际 $actual 字节');
        }
      }
      return const RemoteQuery.ok(true);
    } on TimeoutException {
      return _fail(false, '下载超时');
    } catch (e) {
      return _fail(false, '下载失败：$e');
    }
  }

  @override
  Future<RemoteQuery<bool>> delete(String path) async {
    final token = await _accessToken();
    if (token.failed) return _fail(false, token.error!);
    final graphPath = _graphPath(path);
    if (graphPath.isEmpty) {
      return _fail(false, '不允许删除 OneDrive 根目录');
    }
    try {
      final response = await _client
          .delete(
            Uri.parse('$_graphBase/me/drive/root:/$graphPath:'),
            headers: _headers(token.data),
          )
          .timeout(const Duration(seconds: 25));
      // Graph 删除成功返回 204。
      if (response.statusCode != 204 &&
          (response.statusCode < 200 || response.statusCode >= 300)) {
        return _fail(false, _graphError(response.statusCode, response.body));
      }
      return const RemoteQuery.ok(true);
    } catch (e) {
      return _fail(false, '删除失败：$e');
    }
  }

  @override
  Future<RemoteQuery<bool>> createDirectory(String path) async {
    final token = await _accessToken();
    if (token.failed) return _fail(false, token.error!);
    final normalized = path.replaceAll(RegExp(r'^/+|/+$'), '');
    if (normalized.isEmpty) return const RemoteQuery.ok(true);

    // 逐级创建：Graph 不自动补父目录。
    final segments = normalized.split('/').where((s) => s.isNotEmpty).toList();
    final builder = <String>[];
    for (final seg in segments) {
      builder.add(seg);
      final current = builder.join('/');
      final parentPath = _graphPath(builder.take(builder.length - 1).join('/'));
      final uri = parentPath.isEmpty
          ? Uri.parse('$_graphBase/me/drive/root/children')
          : Uri.parse('$_graphBase/me/drive/root:/$parentPath:/children');
      try {
        final response = await _client
            .post(
              uri,
              headers: {
                ..._headers(token.data),
                'Content-Type': 'application/json',
              },
              body: jsonEncode({
                'name': seg,
                'folder': <String, dynamic>{},
                '@microsoft.graph.conflictBehavior': 'fail',
              }),
            )
            .timeout(const Duration(seconds: 25));
        if (response.statusCode >= 200 && response.statusCode < 300) continue;
        // 409 表示已存在，视为成功（幂等）。
        if (response.statusCode == 409) continue;
        if (response.statusCode == 404) {
          return _fail(false, '父目录不存在，无法创建：$current');
        }
        return _fail(false, _graphError(response.statusCode, response.body));
      } catch (e) {
        return _fail(false, '创建目录失败（$current）：$e');
      }
    }
    return const RemoteQuery.ok(true);
  }

  @override
  Future<RemoteQuery<RemoteShare?>> share(
    String path, {
    Duration expires = const Duration(days: 7),
  }) async {
    final token = await _accessToken();
    if (token.failed) return _fail<RemoteShare?>(null, token.error!);
    final graphPath = _graphPath(path);
    if (graphPath.isEmpty) {
      return _fail<RemoteShare?>(null, '不能分享根目录');
    }
    try {
      final response = await _client
          .post(
            Uri.parse('$_graphBase/me/drive/root:/$graphPath:/createLink'),
            headers: {
              ..._headers(token.data),
              'Content-Type': 'application/json',
            },
            body: jsonEncode({
              'type': 'view',
              'scope': 'anonymous',
            }),
          )
          .timeout(const Duration(seconds: 25));
      if (response.statusCode < 200 || response.statusCode >= 300) {
        return _fail<RemoteShare?>(
          null,
          _graphError(response.statusCode, response.body),
        );
      }
      final data = jsonDecode(response.body);
      // Graph 返回 { link: { webUrl, type, scope }, ... }。
      final link = data is Map ? data['link'] : null;
      final url = link is Map ? link['webUrl']?.toString() ?? '' : '';
      if (url.isEmpty) {
        return _fail<RemoteShare?>(null, 'Graph 未返回分享链接');
      }
      return RemoteQuery.ok(RemoteShare(
        url: url,
        kind: 'graph',
        note: 'OneDrive 匿名查看链接',
      ));
    } catch (e) {
      return _fail<RemoteShare?>(null, '创建分享链接失败：$e');
    }
  }

  @override
  void close() {
    if (_ownsClient) _client.close();
  }

  static String _parentOf(String path) {
    final normalized = path.replaceAll(RegExp(r'^/+'), '');
    final idx = normalized.lastIndexOf('/');
    return idx <= 0 ? '' : normalized.substring(0, idx);
  }
}
