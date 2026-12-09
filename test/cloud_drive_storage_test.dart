import 'dart:convert';
import 'dart:io';

import 'package:archive7/core/remote/google_drive_storage.dart';
import 'package:archive7/core/remote/models.dart';
import 'package:archive7/core/remote/oauth.dart';
import 'package:archive7/core/remote/one_drive_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

/// OneDrive（Graph）与 Google Drive 后端测试。
///
/// 全部走假 HTTP 客户端：不访问真实网络，也不依赖真实 OAuth 授权。
/// 重点覆盖三件容易出错的事：
/// 1. 令牌过期时必须先刷新再请求，且刷新失败要如实报错；
/// 2. Drive 的目录也是文件，路径必须逐级解析成 fileId；
/// 3. 分享必须返回服务端给的链接，缺失时明确失败。
void main() {
  group('OneDrive / Graph', () {
    test('列目录：解析 value 数组，目录排在文件前，路径正确拼接', () async {
      final client = _FakeClient((req) async {
        expect(req.url.path, contains('root:/archive7:/children'));
        expect(req.headers['Authorization'], 'Bearer AT-1');
        return _json(req, _driveListBody);
      });
      final storage = OneDriveStorage(_onedrive(), client: client)
        ..setTokens(const OAuthTokens(accessToken: 'AT-1'));
      final result = await storage.list('');
      expect(result.ok, isTrue, reason: result.error);
      expect(
        result.data.map((e) => e.name),
        ['backup', 'a.7z', 'notes.txt'],
      );
      final dir = result.data.first;
      expect(dir.isDirectory, isTrue);
      expect(
        result.data.firstWhere((e) => e.name == 'a.7z').size,
        4096,
      );
      expect(
        result.data.firstWhere((e) => e.name == 'a.7z').path,
        'a.7z',
      );
      storage.close();
    });

    test('列目录：HTTP 401 返回可执行提示，不伪装成空目录', () async {
      final client = _FakeClient(
        (req) async => _json(req, _graphErrorBody, status: 401),
      );
      final storage = OneDriveStorage(_onedrive(), client: client)
        ..setTokens(const OAuthTokens(accessToken: 'AT-bad'));
      final result = await storage.list('');
      expect(result.failed, isTrue);
      expect(result.error, contains('授权无效或已过期'));
      expect(result.data, isEmpty);
      storage.close();
    });

    test('令牌过期时先刷新，刷新响应不带 refresh_token 时沿用旧值', () async {
      final calls = <String>[];
      final client = _FakeClient((req) async {
        calls.add(req.url.host);
        if (req.url.host == 'login.example.com') {
          return _json(req, {
            'access_token': 'AT-new',
            'expires_in': 3600,
            'token_type': 'Bearer',
          });
        }
        expect(req.headers['Authorization'], 'Bearer AT-new');
        return _json(req, _driveListBody);
      });
      final storage = OneDriveStorage(
        _onedrive(),
        client: client,
        tokenEndpoint: 'https://login.example.com/common/oauth2/v2.0/token',
      )..setTokens(OAuthTokens(
          accessToken: 'AT-old',
          refreshToken: 'RT-1',
          expiresAt: DateTime.now().subtract(const Duration(minutes: 5)),
        ));
      final result = await storage.list('');
      expect(result.ok, isTrue, reason: result.error);
      expect(calls.first, 'login.example.com');
      expect(storage.tokens!.accessToken, 'AT-new');
      // 服务端未返回新的 refresh_token 时不能把它清空，否则下次无法续期。
      expect(storage.tokens!.refreshToken, 'RT-1');
      storage.close();
    });

    test('刷新返回 invalid_grant 时如实报错并要求重新登录', () async {
      final client = _FakeClient(
        (req) async => _json(
          req,
          {'error': 'invalid_grant', 'error_description': 'AADSTS70000'},
          status: 400,
        ),
      );
      final storage = OneDriveStorage(
        _onedrive(),
        client: client,
        tokenEndpoint: 'https://login.example.com/token',
      )..setTokens(OAuthTokens(
          accessToken: 'AT-old',
          refreshToken: 'RT-dead',
          expiresAt: DateTime.now().subtract(const Duration(hours: 1)),
        ));
      final result = await storage.list('');
      expect(result.failed, isTrue);
      expect(result.error, contains('授权已失效或被撤销'));
      storage.close();
    });

    test('未授权时明确提示需要登录，不发请求', () async {
      var hit = 0;
      final client = _FakeClient((req) async {
        hit++;
        return _json(req, _driveListBody);
      });
      final storage = OneDriveStorage(_onedrive(), client: client);
      final result = await storage.list('');
      expect(result.failed, isTrue);
      expect(result.error, contains('尚未授权'));
      expect(hit, 0);
      storage.close();
    });

    test('小文件直传走 PUT /content，父目录缺失时先补建', () async {
      final dir = await Directory.systemTemp.createTemp('a7_od_');
      final file = File('${dir.path}/a.7z')..writeAsBytesSync([1, 2, 3, 4]);
      final verbs = <String>[];
      final client = _FakeClient((req) async {
        verbs.add('${req.method} ${req.url.path}');
        // 父目录创建：POST .../children
        if (req.method == 'POST' && req.url.path.endsWith('/children')) {
          return _json(req, {'id': 'new-folder'}, status: 201);
        }
        return _json(req, {'id': 'file-1', 'name': 'a.7z'}, status: 201);
      });
      // remoteDir 用 '/' 隔离，便于直接断言相对路径拼接结果。
      final storage = OneDriveStorage(_onedrive(remoteDir: '/'), client: client)
        ..setTokens(const OAuthTokens(accessToken: 'AT-1'));
      final result = await storage.upload(file.path, 'sub/a.7z');
      expect(result.ok, isTrue, reason: result.error);
      expect(
        verbs.any((v) => v.startsWith('POST') && v.endsWith('/children')),
        isTrue,
        reason: 'Graph 不自动补父目录，必须先创建',
      );
      expect(
        verbs.any((v) => v.startsWith('PUT') && v.contains('root:/sub/a.7z:/content')),
        isTrue,
      );
      await dir.delete(recursive: true);
      storage.close();
    });

    test('分享返回 Graph 的真实链接；缺失链接时明确失败', () async {
      final ok = OneDriveStorage(
        _onedrive(),
        client: _FakeClient((req) async => _json(req, {
              'link': {'webUrl': 'https://1drv.ms/u/s!abc', 'type': 'view'},
            })),
      )..setTokens(const OAuthTokens(accessToken: 'AT-1'));
      final shared = await ok.share('a.7z');
      expect(shared.ok, isTrue, reason: shared.error);
      expect(shared.data!.url, 'https://1drv.ms/u/s!abc');
      expect(shared.data!.kind, 'graph');

      final empty = OneDriveStorage(
        _onedrive(),
        client: _FakeClient((req) async => _json(req, {'link': {}})),
      )..setTokens(const OAuthTokens(accessToken: 'AT-1'));
      final failed = await empty.share('a.7z');
      expect(failed.failed, isTrue);
      expect(failed.error, contains('未返回分享链接'));
      ok.close();
      empty.close();
    });

    test('删除返回 204 视为成功；根目录不允许删除', () async {
      final client = _FakeClient((req) async => _json(req, {}, status: 204));
      final storage = OneDriveStorage(
        _onedrive(remoteDir: '/'),
        client: client,
      )..setTokens(const OAuthTokens(accessToken: 'AT-1'));
      final ok = await storage.delete('a.7z');
      expect(ok.ok, isTrue, reason: ok.error);

      final root = OneDriveStorage(
        _onedrive(remoteDir: '/'),
        client: client,
      )..setTokens(const OAuthTokens(accessToken: 'AT-1'));
      final denied = await root.delete('');
      expect(denied.failed, isTrue);
      expect(denied.error, contains('不允许删除'));
      storage.close();
      root.close();
    });

    test('令牌端点随租户变化，默认 common', () {
      expect(
        OneDriveStorage(_onedrive()).tokenEndpoint.toString(),
        'https://login.microsoftonline.com/common/oauth2/v2.0/token',
      );
      expect(
        OneDriveStorage(_onedrive(tenant: 'contoso.onmicrosoft.com'))
            .tokenEndpoint
            .toString(),
        contains('contoso.onmicrosoft.com'),
      );
    });
  });

  group('Google Drive', () {
    test('路径逐级解析成 fileId，父条件用文件 ID 而非路径', () async {
      final queries = <String>[];
      final client = _FakeClient((req) async {
        if (req.url.path.endsWith('/files')) {
          final q = req.url.queryParameters['q'] ?? '';
          queries.add(q);
          // 第一层解析 `sub`；解析完成后的列目录请求带 `in parents`。
          if (q.contains("name = 'sub'")) {
            // 第一层：在 root 下按名字解析 sub。
            return _json(req, {
              'files': [
                {'id': 'id-sub', 'name': 'sub', 'mimeType': GoogleDriveStorage.folderMime},
              ],
            });
          }
          return _json(req, {
            'files': [
              {
                'id': 'id-a',
                'name': 'a.7z',
                'size': '8192',
                'modifiedTime': '2026-11-21T10:00:00.000Z',
                'mimeType': 'application/x-7z-compressed',
              },
              {
                'id': 'id-b',
                'name': 'inner',
                'mimeType': GoogleDriveStorage.folderMime,
              },
            ],
          });
        }
        return _json(req, {});
      });
      final storage = GoogleDriveStorage(
        _gdrive(remoteDir: '/'),
        client: client,
      )..setTokens(const OAuthTokens(accessToken: 'GD-1'));

      final result = await storage.list('sub');
      expect(result.error, isNull);
      // listings: [0] 按名字在 root 下解析 sub；[1] 用 id-sub 作父条件列子项。
      expect(queries.length, 2, reason: queries.join(' | '));
      expect(queries[0], contains("name = 'sub'"));
      expect(queries[0], contains("'root' in parents"));
      expect(queries[1], contains("'id-sub' in parents"));
      expect(queries[1], isNot(contains('name = ')));
      expect(result.data.map((e) => e.name), ['a.7z', 'inner']);
      // Drive 侧按服务端顺序返回，不做本地重排；
      // 目录判定靠 mimeType == folder，命名不能作为依据。
      expect(
        result.data.firstWhere((e) => e.name == 'inner').isDirectory,
        isTrue,
      );
      expect(
        result.data.firstWhere((e) => e.name == 'a.7z').isDirectory,
        isFalse,
      );
      expect(
        result.data.firstWhere((e) => e.name == 'inner').path,
        'sub/inner',
      );
      storage.close();
    });

    test('路径不存在时明确失败，不当成空目录', () async {
      final client = _FakeClient((req) async => _json(req, {'files': []}));
      final storage = GoogleDriveStorage(
        _gdrive(remoteDir: '/'),
        client: client,
      )..setTokens(const OAuthTokens(accessToken: 'GD-1'));
      final result = await storage.list('missing');
      expect(result.failed, isTrue);
      expect(result.error, contains('路径不存在'));
      expect(result.data, isEmpty);
      storage.close();
    });

    test('单引号与反斜杠被转义，避免构造出非法 Drive 查询', () async {
      final queries = <String>[];
      final client = _FakeClient((req) async {
        final q = req.url.queryParameters['q'] ?? '';
        if (q.isNotEmpty) queries.add(q);
        return _json(req, {
          'files': [
            {'id': 'id-q', 'name': "o'brien", 'mimeType': GoogleDriveStorage.folderMime},
          ],
        });
      });
      final storage = GoogleDriveStorage(
        _gdrive(remoteDir: '/'),
        client: client,
      )..setTokens(const OAuthTokens(accessToken: 'GD-1'));
      // 名字里同时含单引号与反斜杠：Drive 查询串用单引号界定字面量，
      // 两者都必须转义，否则会截断查询或触发语法错误。
      await storage.list(r"o'brien\sub");
      expect(queries.first, contains(r"o\'brien\\sub"));
      storage.close();
    });

    test('小文件用 multipart 上传，body 内含元数据与内容', () async {
      final dir = await Directory.systemTemp.createTemp('a7_gd_');
      final file = File('${dir.path}/a.7z')..writeAsBytesSync([7, 7, 7]);
      String? ctype;
      int? bodyLen;
      final client = _FakeClient((req) async {
        // 上传端点在 uploadBase（默认同为 www.googleapis.com），
        // 靠 uploadType 参数区分，不能只看主机名。
        if (req.url.queryParameters['uploadType'] == 'multipart') {
          ctype = req.headers['Content-Type'] ?? req.headers['content-type'];
          if (req is http.Request) bodyLen = req.bodyBytes.length;
          return _json(req, {'id': 'created', 'name': 'a.7z'}, status: 200);
        }
        // 其余是父目录解析请求。
        return _json(req, {
          'files': [
            {'id': 'root', 'name': 'My Drive', 'mimeType': GoogleDriveStorage.folderMime},
          ],
        });
      });
      final storage = GoogleDriveStorage(
        _gdrive(remoteDir: '/'),
        client: client,
        uploadBase: 'https://www.googleapis.com/upload/drive/v3',
      )..setTokens(const OAuthTokens(accessToken: 'GD-1'));
      final result = await storage.upload(file.path, 'a.7z');
      expect(result.ok, isTrue, reason: result.error);
      expect(ctype, contains('multipart/related; boundary='));
      expect(bodyLen, greaterThan(3));
      await dir.delete(recursive: true);
      storage.close();
    });

    test('分享先授权 anyone/reader 再取 webViewLink', () async {
      final calls = <String>[];
      final client = _FakeClient((req) async {
        calls.add('${req.method} ${req.url.path}');
        if (req.url.path.endsWith('/files')) {
          return _json(req, {
            'files': [
              {'id': 'id-a', 'name': 'a.7z', 'mimeType': 'application/x-7z-compressed'},
            ],
          });
        }
        if (req.url.path.endsWith('/permissions')) {
          final body = jsonDecode((req as http.Request).body) as Map;
          expect(body['role'], 'reader');
          expect(body['type'], 'anyone');
          return _json(req, {'id': 'perm-1'});
        }
        return _json(req, {
          'webViewLink': 'https://drive.google.com/file/d/id-a/view',
        });
      });
      final storage = GoogleDriveStorage(
        _gdrive(remoteDir: '/'),
        client: client,
      )..setTokens(const OAuthTokens(accessToken: 'GD-1'));
      final result = await storage.share('a.7z');
      expect(result.ok, isTrue, reason: result.error);
      expect(result.data!.url, 'https://drive.google.com/file/d/id-a/view');
      expect(result.data!.kind, 'gdrive');
      expect(calls.any((c) => c.contains('/permissions')), isTrue);
      storage.close();
    });

    test('创建目录时已存在则复用，不重复创建', () async {
      var created = 0;
      final client = _FakeClient((req) async {
        if (req.method == 'POST' && req.url.path.endsWith('/files')) {
          created++;
          return _json(req, {'id': 'should-not-happen'}, status: 200);
        }
        // 每次解析都命中，说明目录已存在。
        return _json(req, {
          'files': [
            {'id': 'id-existing', 'name': 'x', 'mimeType': GoogleDriveStorage.folderMime},
          ],
        });
      });
      final storage = GoogleDriveStorage(
        _gdrive(remoteDir: '/'),
        client: client,
      )..setTokens(const OAuthTokens(accessToken: 'GD-1'));
      final result = await storage.createDirectory('x');
      expect(result.ok, isTrue, reason: result.error);
      expect(created, 0);
      storage.close();
    });

    test('未授权时明确失败', () async {
      final storage = GoogleDriveStorage(_gdrive(remoteDir: '/'));
      final result = await storage.list('');
      expect(result.failed, isTrue);
      expect(result.error, contains('尚未授权'));
      storage.close();
    });
  });

  group('OAuth 令牌序列化', () {
    test('编码后可原样解码；缺 access_token 视为无效', () {
      final tokens = OAuthTokens(
        accessToken: 'AT',
        refreshToken: 'RT',
        expiresAt: DateTime.utc(2026, 12, 1, 8),
        scope: 'files',
      );
      final restored = OAuthTokens.decode(tokens.encode())!;
      expect(restored.accessToken, 'AT');
      expect(restored.refreshToken, 'RT');
      expect(restored.expiresAt, DateTime.utc(2026, 12, 1, 8));
      expect(restored.scope, 'files');

      expect(OAuthTokens.decode(''), isNull);
      expect(OAuthTokens.decode('{}'), isNull);
      expect(OAuthTokens.decode('not json'), isNull);
    });

    test('到期判断留 60 秒余量', () {
      final almost = OAuthTokens(
        accessToken: 'AT',
        expiresAt: DateTime.now().add(const Duration(seconds: 30)),
      );
      expect(almost.isExpired, isTrue);
      final plenty = OAuthTokens(
        accessToken: 'AT',
        expiresAt: DateTime.now().add(const Duration(minutes: 10)),
      );
      expect(plenty.isExpired, isFalse);
      // 服务端未给有效期时不做猜测。
      expect(const OAuthTokens(accessToken: 'AT').isExpired, isFalse);
    });
  });
}

RemoteServerConfig _onedrive({
  String remoteDir = '/archive7',
  String tenant = 'common',
}) =>
    const RemoteServerConfig(
      id: 'od',
      name: 'OneDrive',
      kind: RemoteKind.oneDrive,
      baseUrl: '',
      oauthClientId: 'client-od',
    ).copyForTest(remoteDir: remoteDir, tenant: tenant);

RemoteServerConfig _gdrive({String remoteDir = '/archive7'}) =>
    RemoteServerConfig(
      id: 'gd',
      name: 'Google Drive',
      kind: RemoteKind.googleDrive,
      baseUrl: '',
      oauthClientId: 'client-gd.apps.googleusercontent.com',
      remoteDir: remoteDir,
    );

extension on RemoteServerConfig {
  RemoteServerConfig copyForTest({String? remoteDir, String? tenant}) =>
      RemoteServerConfig(
        id: id,
        name: name,
        kind: kind,
        baseUrl: baseUrl,
        username: username,
        bucket: bucket,
        region: region,
        remoteDir: remoteDir ?? this.remoteDir,
        allowInsecure: allowInsecure,
        smbShare: smbShare,
        smbDomain: smbDomain,
        oauthClientId: oauthClientId,
        oauthTenant: tenant ?? oauthTenant,
        oauthRedirectUri: oauthRedirectUri,
      );
}

class _FakeClient extends http.BaseClient {
  _FakeClient(this._handler);

  final Future<http.StreamedResponse> Function(http.BaseRequest) _handler;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    // 必须先消费请求体，否则 StreamedRequest 的 sink 不会结束。
    if (request is http.Request) {
      // http.Request 已把 body 收敛成字节，无需额外处理。
    }
    return _handler(request);
  }
}

http.StreamedResponse _json(
  http.BaseRequest request,
  Object? body, {
  int status = 200,
}) =>
    http.StreamedResponse(
      Stream<List<int>>.value(utf8.encode(jsonEncode(body))),
      status,
      headers: const {'content-type': 'application/json'},
      request: request,
    );

const _driveListBody = {
  'value': [
    {
      'id': 'folder-1',
      'name': 'backup',
      'folder': {'childCount': 3},
      'lastModifiedDateTime': '2026-11-20T09:00:00Z',
    },
    {
      'id': 'file-1',
      'name': 'a.7z',
      'size': 4096,
      'file': {'mimeType': 'application/x-7z-compressed'},
      'lastModifiedDateTime': '2026-11-21T09:00:00Z',
    },
    {
      'id': 'file-2',
      'name': 'notes.txt',
      'size': 12,
      'file': {'mimeType': 'text/plain'},
    },
  ],
};

const _graphErrorBody = {
  'error': {
    'code': 'InvalidAuthenticationToken',
    'message': 'Access token has expired',
  },
};
