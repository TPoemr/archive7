import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'models.dart';
import 'oauth.dart';
import 'remote_storage.dart';

/// Google Drive 后端（Drive v3 REST API）。
///
/// 与 OneDrive 的差异都集中在 Drive 的模型上：
/// - 目录也是文件（`mimeType = application/vnd.google-apps.folder`），
///   因此「路径」必须靠名字逐级解析成 fileId 才能访问；
/// - 重名允许存在，所以按名字查找时要显式排除 `trashed` 条目并取第一个；
/// - 上传用 multipart（小文件）与 resumable（大文件）两种；
/// - 分享用 `permissions.create` 生成 anyone 链接。
///
/// 同样不内置官方 client_id / secret，由用户自带 GCP OAuth 客户端。
class GoogleDriveStorage extends RemoteStorage {
  GoogleDriveStorage(
    this.config, {
    http.Client? client,
    String apiBase = 'https://www.googleapis.com/drive/v3',
    String uploadBase = 'https://www.googleapis.com/upload/drive/v3',
    String tokenEndpoint = '',
  })  : _client = client ?? http.Client(),
        _ownsClient = client == null,
        _apiBase = apiBase,
        _uploadBase = uploadBase,
        _tokenEndpointOverride = tokenEndpoint;

  @override
  final RemoteServerConfig config;

  final http.Client _client;
  final bool _ownsClient;
  final String _apiBase;
  final String _uploadBase;
  final String _tokenEndpointOverride;

  /// 超过该体积改走 resumable 上传。
  static const int multipartLimit = 5 * 1024 * 1024;
  static const int resumableChunk = 8 * 1024 * 1024;

  /// Google 的文件夹 MIME 类型。
  static const String folderMime = 'application/vnd.google-apps.folder';

  OAuthTokens? _tokens;
  String _clientSecret = '';

  void setTokens(OAuthTokens? tokens) => _tokens = tokens;
  void setClientSecret(String secret) => _clientSecret = secret;

  OAuthTokens? get tokens => _tokens;

  Uri get tokenEndpoint => Uri.parse(
        _tokenEndpointOverride.isNotEmpty
            ? _tokenEndpointOverride
            : 'https://oauth2.googleapis.com/token',
      );

  Uri get deviceCodeEndpoint =>
      Uri.parse('https://oauth2.googleapis.com/device/code');

  /// `drive` 覆盖读写与分享；`drive.file` 只能访问本应用创建的文件，
  /// 对「管理已有归档」场景不够用，因此要求 drive。
  static const String defaultScope =
      'https://www.googleapis.com/auth/drive';

  final RemoteCapabilities _capabilities = const RemoteCapabilities(
    canList: true,
    canUpload: true,
    canDownload: true,
    canDelete: true,
    canMkdir: true,
    canShare: true,
    shareMode: 'gdrive',
    canMove: true,
    maxUploadBytes: 0,
  );

  @override
  RemoteCapabilities get capabilities => _capabilities;

  Future<RemoteQuery<String>> _accessToken() async {
    final t = _tokens;
    if (t == null || t.accessToken.isEmpty) {
      return const RemoteQuery.fail('', '尚未授权：请先完成 Google 登录');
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

  static String _gError(int status, String body) {
    String message = '';
    try {
      final data = jsonDecode(body);
      if (data is Map) {
        final err = data['error'];
        if (err is Map) message = err['message']?.toString() ?? '';
      }
    } catch (_) {}
    final reason = switch (status) {
      401 => '授权无效或已过期，请重新登录',
      403 => '权限不足或触发配额限制',
      404 => '目标不存在',
      429 => '请求过于频繁，请稍后重试',
      507 => 'Google Drive 存储空间不足',
      _ => 'Drive 请求失败（HTTP $status）',
    };
    return message.isEmpty ? reason : '$reason：$message';
  }

  /// 把 `/a/b` 逐级解析成 fileId。`root` 表示「我的云端硬盘」根。
  ///
  /// 任一层级找不到就返回明确失败，而不是当成空目录。
  Future<RemoteQuery<String>> _resolveId(String path, String token) async {
    final segments = path
        .replaceAll(RegExp(r'^/+|/+$'), '')
        .split('/')
        .where((s) => s.isNotEmpty)
        .toList();
    var currentId = 'root';
    if (segments.isEmpty) return RemoteQuery.ok(currentId);
    for (final seg in segments) {
      // Drive 查询串用单引号界定字面量，反斜杠是其唯一转义符。
      // 必须**先**转义反斜杠再转义单引号，否则文件名里的 `\` 会把
      // 紧随其后的 `\'` 二次转义掉，构造出截断或非法的查询。
      final escaped =
          seg.replaceAll(r'\', r'\\').replaceAll("'", r"\'");
      final query =
          "name = '$escaped' and '$currentId' in parents and trashed = false";
      final uri = Uri.parse('$_apiBase/files').replace(queryParameters: {
        'q': query,
        'fields': 'files(id,name,mimeType)',
        'pageSize': '10',
        'supportsAllDrives': 'true',
        'includeItemsFromAllDrives': 'true',
      });
      try {
        final response = await _client
            .get(uri, headers: _headers(token))
            .timeout(const Duration(seconds: 25));
        if (response.statusCode < 200 || response.statusCode >= 300) {
          return _fail('', _gError(response.statusCode, response.body));
        }
        final data = jsonDecode(response.body);
        final files = data is Map ? data['files'] : null;
        if (files is! List || files.isEmpty) {
          return _fail('', '路径不存在：$path（找不到「$seg」）');
        }
        final first = files.first;
        currentId = first is Map ? first['id']?.toString() ?? '' : '';
        if (currentId.isEmpty) return _fail('', 'Drive 返回的条目缺少 id');
      } on TimeoutException {
        return _fail('', '解析路径超时：$path');
      } catch (e) {
        return _fail('', '解析路径失败：$e');
      }
    }
    return RemoteQuery.ok(currentId);
  }

  @override
  Future<RemoteQuery<RemoteCapabilities>> testConnection() async {
    if (config.oauthClientId.trim().isEmpty) {
      return _fail(
        const RemoteCapabilities(canDelete: false),
        '请先填写 Google OAuth 客户端 ID',
      );
    }
    final token = await _accessToken();
    if (token.failed) {
      return _fail(const RemoteCapabilities(canDelete: false), token.error!);
    }
    final uri = Uri.parse('$_apiBase/about').replace(
      queryParameters: const {'fields': 'user,storageQuota'},
    );
    try {
      final response = await _client
          .get(uri, headers: _headers(token.data))
          .timeout(const Duration(seconds: 20));
      if (response.statusCode < 200 || response.statusCode >= 300) {
        return _fail(
          const RemoteCapabilities(canDelete: false),
          _gError(response.statusCode, response.body),
        );
      }
      String label = 'Google Drive';
      try {
        final data = jsonDecode(response.body);
        if (data is Map) {
          final user = data['user'];
          final email = user is Map ? user['emailAddress']?.toString() ?? '' : '';
          if (email.isNotEmpty) label = 'Google Drive（$email）';
        }
      } catch (_) {}
      return RemoteQuery.ok(
        RemoteCapabilities(
          canDelete: true,
          shareMode: 'gdrive',
          canMove: true,
          backendLabel: label,
        ),
      );
    } on TimeoutException {
      return _fail(const RemoteCapabilities(canDelete: false), '连接 Drive 超时');
    } catch (e) {
      return _fail(const RemoteCapabilities(canDelete: false), '连接 Drive 失败：$e');
    }
  }

  @override
  Future<RemoteQuery<List<RemoteEntry>>> list(String path) async {
    final token = await _accessToken();
    if (token.failed) return _fail(const <RemoteEntry>[], token.error!);
    // 列目录时把 remoteDir 作为基准。
    final base = config.remoteDir.replaceAll(RegExp(r'^/+|/+$'), '');
    final full = [base, path.replaceAll(RegExp(r'^/+'), '')]
        .where((s) => s.isNotEmpty)
        .join('/');
    final id = await _resolveId(full, token.data);
    if (id.failed) return _fail(const <RemoteEntry>[], id.error!);

    final uri = Uri.parse('$_apiBase/files').replace(queryParameters: {
      'q': "'${id.data}' in parents and trashed = false",
      'fields': 'files(id,name,size,modifiedTime,mimeType)',
      'pageSize': '200',
      'orderBy': 'folder,name',
      'supportsAllDrives': 'true',
      'includeItemsFromAllDrives': 'true',
    });
    try {
      final response = await _client
          .get(uri, headers: _headers(token.data))
          .timeout(const Duration(seconds: 25));
      if (response.statusCode < 200 || response.statusCode >= 300) {
        return _fail(
          const <RemoteEntry>[],
          _gError(response.statusCode, response.body),
        );
      }
      final data = jsonDecode(response.body);
      final files = data is Map ? data['files'] : null;
      if (files is! List) {
        return _fail(const <RemoteEntry>[], 'Drive 返回结构异常：缺少 files 数组');
      }
      final out = <RemoteEntry>[];
      for (final item in files) {
        if (item is! Map) continue;
        final name = item['name']?.toString() ?? '';
        if (name.isEmpty) continue;
        final isDir = item['mimeType']?.toString() == folderMime;
        out.add(RemoteEntry(
          name: name,
          path: path.isEmpty ? name : '$path/$name',
          size: int.tryParse('${item['size'] ?? 0}') ?? 0,
          modified: DateTime.tryParse(item['modifiedTime']?.toString() ?? ''),
          isDirectory: isDir,
        ));
      }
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

    final normalized = remotePath.replaceAll(RegExp(r'^/+'), '');
    if (normalized.isEmpty) return _fail(false, '目标路径不能为空');
    final parentPath = _parentOf(normalized);
    final fileName = _basename(normalized);

    // 父目录必须存在；Drive 不会隐式创建。
    final parentId =
        await _resolveId(_joinRemote(parentPath), token.data);
    if (parentId.failed) return _fail(false, parentId.error!);

    try {
      if (total <= multipartLimit) {
        onProgress?.call(0, total);
        final boundary = 'a7boundary${DateTime.now().microsecondsSinceEpoch}';
        final bytes = await file.readAsBytes();
        final metadata = jsonEncode({
          'name': fileName,
          'parents': [parentId.data],
        });
        final body = BytesBuilder()
          ..add(utf8.encode('--$boundary\r\n'))
          ..add(utf8.encode(
            'Content-Type: application/json; charset=UTF-8\r\n\r\n',
          ))
          ..add(utf8.encode(metadata))
          ..add(utf8.encode('\r\n--$boundary\r\n'))
          ..add(utf8.encode(
            'Content-Type: application/octet-stream\r\n\r\n',
          ))
          ..add(bytes)
          ..add(utf8.encode('\r\n--$boundary--'));
        final response = await _client
            .post(
              Uri.parse('$_uploadBase/files').replace(queryParameters: {
                'uploadType': 'multipart',
                'fields': 'id,name',
                'supportsAllDrives': 'true',
              }),
              headers: {
                ..._headers(token.data),
                'Content-Type': 'multipart/related; boundary=$boundary',
              },
              body: body.toBytes(),
            )
            .timeout(const Duration(minutes: 5));
        if (response.statusCode < 200 || response.statusCode >= 300) {
          return _fail(false, _gError(response.statusCode, response.body));
        }
        onProgress?.call(total, total);
        return const RemoteQuery.ok(true);
      }
      return await _resumableUpload(
        file,
        fileName,
        parentId.data,
        total,
        token.data,
        onProgress,
      );
    } on TimeoutException {
      return _fail(false, '上传超时');
    } catch (e) {
      return _fail(false, '上传失败：$e');
    }
  }

  Future<RemoteQuery<bool>> _resumableUpload(
    File file,
    String fileName,
    String parentId,
    int total,
    String token,
    void Function(int, int)? onProgress,
  ) async {
    final init = await _client
        .post(
          Uri.parse('$_uploadBase/files').replace(queryParameters: {
            'uploadType': 'resumable',
            'supportsAllDrives': 'true',
          }),
          headers: {
            ..._headers(token),
            'Content-Type': 'application/json; charset=UTF-8',
            'X-Upload-Content-Type': 'application/octet-stream',
            'X-Upload-Content-Length': '$total',
          },
          body: jsonEncode({
            'name': fileName,
            'parents': [parentId],
          }),
        )
        .timeout(const Duration(seconds: 30));
    if (init.statusCode < 200 || init.statusCode >= 300) {
      return _fail(false, _gError(init.statusCode, init.body));
    }
    final uploadUrl = init.headers['location'] ?? init.headers['Location'] ?? '';
    if (uploadUrl.isEmpty) {
      return _fail(false, 'resumable 初始化未返回 Location');
    }

    final raf = await file.open();
    try {
      var offset = 0;
      while (offset < total) {
        final end = (offset + resumableChunk).clamp(0, total);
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
        // 308 = 继续上传；200/201 = 完成。
        if (response.statusCode != 308 &&
            response.statusCode != 200 &&
            response.statusCode != 201) {
          return _fail(false, _gError(response.statusCode, response.body));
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
    final id = await _resolveId(_joinRemote(remotePath), token.data);
    if (id.failed) return _fail(false, id.error!);
    try {
      final request = http.Request(
        'GET',
        Uri.parse('$_apiBase/files/${id.data}').replace(
          queryParameters: const {'alt': 'media', 'supportsAllDrives': 'true'},
        ),
      )..headers.addAll(_headers(token.data));
      final streamed = await _client.send(request).timeout(
            const Duration(seconds: 30),
          );
      if (streamed.statusCode < 200 || streamed.statusCode >= 300) {
        final body = await streamed.stream.bytesToString();
        return _fail(false, _gError(streamed.statusCode, body));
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
    final normalized = _joinRemote(path).replaceAll(RegExp(r'^/+|/+$'), '');
    if (normalized.isEmpty) {
      return _fail(false, '不允许删除 Drive 根目录');
    }
    final id = await _resolveId(normalized, token.data);
    if (id.failed) return _fail(false, id.error!);
    try {
      final response = await _client
          .delete(
            Uri.parse('$_apiBase/files/${id.data}').replace(
              queryParameters: const {'supportsAllDrives': 'true'},
            ),
            headers: _headers(token.data),
          )
          .timeout(const Duration(seconds: 25));
      // Drive 删除成功返回 204。
      if (response.statusCode != 204 &&
          (response.statusCode < 200 || response.statusCode >= 300)) {
        return _fail(false, _gError(response.statusCode, response.body));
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

    final segments = normalized.split('/').where((s) => s.isNotEmpty).toList();
    var parentId = 'root';
    final builder = <String>[];
    for (final seg in segments) {
      builder.add(seg);
      final current = _joinRemote(builder.join('/'));
      // 先按名字查找：Drive 允许重名，已存在时直接复用，不重复创建。
      final found = await _resolveId(current, token.data);
      if (found.ok) {
        parentId = found.data;
        continue;
      }
      try {
        final response = await _client
            .post(
              Uri.parse('$_apiBase/files').replace(
                queryParameters: const {
                  'fields': 'id',
                  'supportsAllDrives': 'true',
                },
              ),
              headers: {
                ..._headers(token.data),
                'Content-Type': 'application/json',
              },
              body: jsonEncode({
                'name': seg,
                'mimeType': folderMime,
                'parents': [parentId],
              }),
            )
            .timeout(const Duration(seconds: 25));
        if (response.statusCode < 200 || response.statusCode >= 300) {
          return _fail(false, _gError(response.statusCode, response.body));
        }
        final data = jsonDecode(response.body);
        final created = data is Map ? data['id']?.toString() ?? '' : '';
        if (created.isEmpty) {
          return _fail(false, '创建目录后未返回 id：$current');
        }
        parentId = created;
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
    final normalized = _joinRemote(path).replaceAll(RegExp(r'^/+|/+$'), '');
    if (normalized.isEmpty) {
      return _fail<RemoteShare?>(null, '不能分享根目录');
    }
    final id = await _resolveId(normalized, token.data);
    if (id.failed) return _fail<RemoteShare?>(null, id.error!);
    try {
      // 1) 授予 anyone/reader 权限。
      final perm = await _client
          .post(
            Uri.parse('$_apiBase/files/${id.data}/permissions').replace(
              queryParameters: const {
                'fields': 'id',
                'supportsAllDrives': 'true',
              },
            ),
            headers: {
              ..._headers(token.data),
              'Content-Type': 'application/json',
            },
            body: jsonEncode({
              'role': 'reader',
              'type': 'anyone',
            }),
          )
          .timeout(const Duration(seconds: 25));
      if (perm.statusCode < 200 || perm.statusCode >= 300) {
        return _fail<RemoteShare?>(
          null,
          _gError(perm.statusCode, perm.body),
        );
      }
      // 2) 取回真实链接（webViewLink 由服务端生成）。
      final meta = await _client
          .get(
            Uri.parse('$_apiBase/files/${id.data}').replace(
              queryParameters: const {
                'fields': 'webViewLink,webContentLink',
                'supportsAllDrives': 'true',
              },
            ),
            headers: _headers(token.data),
          )
          .timeout(const Duration(seconds: 25));
      if (meta.statusCode < 200 || meta.statusCode >= 300) {
        return _fail<RemoteShare?>(
          null,
          _gError(meta.statusCode, meta.body),
        );
      }
      final data = jsonDecode(meta.body);
      final view = data is Map ? data['webViewLink']?.toString() ?? '' : '';
      final direct = data is Map ? data['webContentLink']?.toString() ?? '' : '';
      final url = view.isNotEmpty ? view : direct;
      if (url.isEmpty) {
        return _fail<RemoteShare?>(
          null,
          '已授予公开读取权限，但 Drive 未返回分享链接',
        );
      }
      return RemoteQuery.ok(RemoteShare(
        url: url,
        kind: 'gdrive',
        note: 'Google Drive anyone/reader 链接',
      ));
    } catch (e) {
      return _fail<RemoteShare?>(null, '创建分享链接失败：$e');
    }
  }

  @override
  void close() {
    if (_ownsClient) _client.close();
  }

  /// remoteDir + 相对路径（都去掉首尾斜杠后拼接）。
  String _joinRemote(String path) => [
        config.remoteDir.replaceAll(RegExp(r'^/+|/+$'), ''),
        path.replaceAll(RegExp(r'^/+|/+$'), ''),
      ].where((s) => s.isNotEmpty).join('/');

  static String _parentOf(String path) {
    final idx = path.lastIndexOf('/');
    return idx <= 0 ? '' : path.substring(0, idx);
  }

  static String _basename(String path) {
    final idx = path.lastIndexOf('/');
    return idx < 0 ? path : path.substring(idx + 1);
  }
}
