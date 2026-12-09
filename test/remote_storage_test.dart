import 'dart:convert';
import 'dart:io';

import 'package:archive7/core/remote/models.dart';
import 'package:archive7/core/remote/nextcloud_storage.dart';
import 'package:archive7/core/remote/remote_registry.dart';
import 'package:archive7/core/remote/remote_upload_service.dart';
import 'package:archive7/core/remote/s3_storage.dart';
import 'package:archive7/core/remote/webdav_storage.dart';
import 'package:archive7/core/state/preferences_service.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

/// 自建服务器（BYOS）后端测试。
///
/// 全部使用假 HTTP 客户端，不访问真实网络、不触碰系统密钥环。
void main() {
  late _FakeClient client;

  setUp(() {
    client = _FakeClient((req) async {
      final method = req.method;
      if (method == 'PROPFIND') {
        return _stream(
          req,
          207,
          body: _webdavXml,
          headers: {'content-type': 'application/xml'},
        );
      }
      if (method == 'PUT' || method == 'MKCOL' || method == 'DELETE') {
        return _stream(req, 201, body: '');
      }
      if (method == 'POST') {
        return _stream(
          req,
          201,
          body: _ocsXml,
          headers: {'content-type': 'application/xml'},
        );
      }
      return _stream(req, 200, body: _s3ListXml);
    });
  });

  test('配置往返：不含凭据，非法地址被拒绝', () {
    const c = RemoteServerConfig(
      id: 'srv-1',
      name: '我的 NAS',
      kind: RemoteKind.webdav,
      baseUrl: 'https://nas.example.com:5005/webdav',
      username: 'alice',
    );
    final map = c.toMap();
    expect(map['password'], isNull);
    expect(map['secret'], isNull);
    final restored = RemoteServerConfig.fromMap(map)!;
    expect(restored.id, 'srv-1');
    expect(restored.kind, RemoteKind.webdav);
    expect(restored.baseUrl, c.baseUrl);
    expect(
      const RemoteServerConfig(
        id: 'x',
        name: 'x',
        kind: RemoteKind.webdav,
        baseUrl: 'not a url',
      ).isValid,
      isFalse,
    );
  });

  test('WebDAV：解析 PROPFIND，区分目录与文件、大小与时间', () async {
    final storage = WebDavStorage(
      const RemoteServerConfig(
        id: 's',
        name: 'nas',
        kind: RemoteKind.webdav,
        baseUrl: 'https://nas.example.com/webdav',
        remoteDir: '/archive7',
      ),
      client: client,
    );
    final result = await storage.list('');
    expect(result.ok, isTrue, reason: result.error);
    final names = result.data.map((e) => e.name).toList();
    expect(names, contains('sub'));
    expect(names, contains('report final.7z'));
    final file = result.data.firstWhere((e) => e.name == 'report final.7z');
    expect(file.size, 2048);
    expect(file.isDirectory, isFalse);
    expect(file.modified, isNotNull);
    expect(result.data.firstWhere((e) => e.name == 'sub').isDirectory, isTrue);
    storage.close();
  });

  test('WebDAV：HTTP 失败返回明确错误，不伪装成空目录', () async {
    final failing = _FakeClient(
      (req) async => _stream(req, 401, body: 'Unauthorized'),
    );
    final storage = WebDavStorage(
      const RemoteServerConfig(
        id: 's',
        name: 'nas',
        kind: RemoteKind.webdav,
        baseUrl: 'https://nas.example.com/webdav',
      ),
      client: failing,
    );
    final result = await storage.list('');
    expect(result.failed, isTrue);
    expect(result.error, contains('HTTP 401'));
    expect(result.data, isEmpty);
    storage.close();
  });

  test('WebDAV：路径含空格与中文时正确编码', () async {
    Uri? captured;
    final capturing = _FakeClient((req) async {
      captured = req.url;
      return _stream(req, 201, body: '');
    });
    final storage = WebDavStorage(
      const RemoteServerConfig(
        id: 's',
        name: 'nas',
        kind: RemoteKind.webdav,
        baseUrl: 'https://nas.example.com/webdav',
        remoteDir: '/归档',
      ),
      client: capturing,
    );
    final result = await storage.createDirectory('我的 文件夹');
    expect(result.ok, isTrue, reason: result.error);
    expect(captured!.path, contains('webdav'));
    expect(captured!.path, contains('%E5%BD%92%E6%A1%A3'));
    expect(captured!.path, contains('%E6%88%91%E7%9A%84'));
    storage.close();
  });

  test('WebDAV：不支持分享时明确失败', () async {
    final storage = WebDavStorage(
      const RemoteServerConfig(
        id: 's',
        name: 'nas',
        kind: RemoteKind.webdav,
        baseUrl: 'https://nas.example.com/webdav',
      ),
      client: client,
    );
    final result = await storage.share('a.7z');
    expect(result.failed, isTrue);
    expect(result.error, contains('不提供原生分享'));
    storage.close();
  });

  test('S3：预签名 URL 含 SigV4 参数与 64 位签名', () async {
    final storage = S3Storage(
      const RemoteServerConfig(
        id: 's3',
        name: 'minio',
        kind: RemoteKind.s3,
        baseUrl: 'http://192.168.1.10:9000',
        bucket: 'backups',
        region: 'us-east-1',
      ),
      client: client,
      now: () => DateTime.utc(2026, 11, 21, 6, 0, 0),
    );
    storage.setCredential(accessKey: 'AKIDEXAMPLE', secretKey: 'SECRET');
    final url = Uri.parse(await storage.presignedUrl('a.7z', const Duration(hours: 1)));
    expect(url.host, '192.168.1.10');
    expect(url.path, '/backups/archive7/a.7z');
    expect(url.queryParameters['X-Amz-Algorithm'], 'AWS4-HMAC-SHA256');
    expect(
      url.queryParameters['X-Amz-Credential'],
      'AKIDEXAMPLE/20261121/us-east-1/s3/aws4_request',
    );
    expect(url.queryParameters['X-Amz-Expires'], '3600');
    expect(url.queryParameters['X-Amz-Signature']?.length, 64);
    storage.close();
  });

  test('S3：SigV4 签名算法与独立计算一致', () async {
    final storage = S3Storage(
      const RemoteServerConfig(
        id: 's3',
        name: 'minio',
        kind: RemoteKind.s3,
        baseUrl: 'https://s3.example.com',
        bucket: 'backups',
        region: 'us-east-1',
      ),
      client: client,
      now: () => DateTime.utc(2026, 11, 21, 6, 0, 0),
    );
    storage.setCredential(accessKey: 'AKID', secretKey: 'SECRET');
    final url = Uri.parse(await storage.presignedUrl('x.7z', const Duration(minutes: 5)));
    final q = url.queryParameters;
    final canonicalRequest = [
      'GET',
      url.path,
      [
        'X-Amz-Algorithm=AWS4-HMAC-SHA256',
        'X-Amz-Credential=${Uri.encodeComponent(q['X-Amz-Credential']!)}',
        'X-Amz-Date=${q['X-Amz-Date']}',
        'X-Amz-Expires=300',
        'X-Amz-SignedHeaders=host',
      ].join('&'),
      'host:s3.example.com\n',
      'host',
      'UNSIGNED-PAYLOAD',
    ].join('\n');
    const scope = '20261121/us-east-1/s3/aws4_request';
    final stringToSign = [
      'AWS4-HMAC-SHA256',
      '20261121T060000Z',
      scope,
      sha256.convert(utf8.encode(canonicalRequest)).toString(),
    ].join('\n');
    List<int> hmac(List<int> key, String data) =>
        Hmac(sha256, key).convert(utf8.encode(data)).bytes;
    String hex(List<int> bytes) =>
        bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    final kDate = hmac(utf8.encode('AWS4SECRET'), '20261121');
    final kRegion = hmac(kDate, 'us-east-1');
    final kService = hmac(kRegion, 's3');
    final kSigning = hmac(kService, 'aws4_request');
    expect(hex(hmac(kSigning, stringToSign)), q['X-Amz-Signature']);
    storage.close();
  });

  test('S3：列目录解析对象与 CommonPrefixes', () async {
    final storage = S3Storage(
      const RemoteServerConfig(
        id: 's3',
        name: 'minio',
        kind: RemoteKind.s3,
        baseUrl: 'https://s3.example.com',
        bucket: 'backups',
      ),
      client: client,
      now: () => DateTime.utc(2026, 11, 21, 6, 0, 0),
    );
    storage.setCredential(accessKey: 'AKID', secretKey: 'SECRET');
    final result = await storage.list('');
    expect(result.ok, isTrue, reason: result.error);
    expect(result.data.map((e) => e.name), contains('a.7z'));
    expect(result.data.firstWhere((e) => e.name == 'sub').isDirectory, isTrue);
    storage.close();
  });

  test('Nextcloud：OCS 返回真实链接，缺失链接时失败', () async {
    final storage = NextcloudStorage(
      const RemoteServerConfig(
        id: 'nc',
        name: 'cloud',
        kind: RemoteKind.nextcloud,
        baseUrl: 'https://cloud.example.com',
        remoteDir: '/archive7',
      ),
      client: client,
    );
    storage.setCredential('alice:password');
    final result = await storage.share('a.7z');
    expect(result.ok, isTrue, reason: result.error);
    expect(result.data!.url, 'https://cloud.example.com/s/abc123');
    expect(result.data!.kind, 'ocs');

    final empty = NextcloudStorage(
      const RemoteServerConfig(
        id: 'nc',
        name: 'cloud',
        kind: RemoteKind.nextcloud,
        baseUrl: 'https://cloud.example.com',
      ),
      client: _FakeClient((req) async => _stream(req, 201, body: _ocsNoLinkXml)),
    );
    empty.setCredential('alice:password');
    final failed = await empty.share('a.7z');
    expect(failed.failed, isTrue);
    expect(failed.error, contains('不生成伪造'));
    storage.close();
    empty.close();
  });

  test('Nextcloud：OCS 分享路径剥离 WebDAV DAV 根前缀', () async {
    String? postedPath;
    final capturing = _FakeClient((req) async {
      if (req.method == 'POST' && req is http.Request) {
        postedPath = Uri.splitQueryString(req.body)['path'];
      }
      return _stream(
        req,
        201,
        body: _ocsXml,
        headers: {'content-type': 'application/xml'},
      );
    });
    final storage = NextcloudStorage(
      const RemoteServerConfig(
        id: 'nc',
        name: 'cloud',
        kind: RemoteKind.nextcloud,
        baseUrl: 'https://cloud.example.com',
        remoteDir: '/remote.php/dav/files/alice/archive7',
      ),
      client: capturing,
    );
    storage.setCredential('alice:password');
    final result = await storage.share('sub/a.7z');
    expect(result.ok, isTrue, reason: result.error);
    // OCS path 相对用户文件根，不能带 /remote.php/dav/files/<user>。
    expect(postedPath, 'archive7/sub/a.7z');
    storage.close();
    capturing.close();
  });

  test('注册表：配置落偏好，凭据不落 JSON', () async {
    final prefs = PreferencesService.memory();
    final creds = RemoteCredentialStore(persistent: false);
    final registry = RemoteRegistry(prefs: prefs, credentials: creds);
    const config = RemoteServerConfig(
      id: 'srv-2',
      name: 'cloud',
      kind: RemoteKind.nextcloud,
      baseUrl: 'https://cloud.example.com',
    );
    await registry.save(config, secret: 'super-secret');
    expect(registry.servers.length, 1);
    final saved = prefs.getMapList(RemoteRegistry.kServers).single;
    expect(saved.containsKey('secret'), isFalse);
    expect(saved.containsKey('password'), isFalse);
    expect(await creds.read(config.credentialTarget), 'super-secret');

    final storage = await registry.create('srv-2');
    expect(storage, isA<NextcloudStorage>());
    storage.close();

    await registry.remove('srv-2');
    expect(registry.servers, isEmpty);
    expect(await creds.read(config.credentialTarget), isNull);
  });

  test('能力协商：服务端不支持分享时不上传也不伪造链接', () async {
    final registry = RemoteRegistry(
      prefs: PreferencesService.memory(),
      credentials: RemoteCredentialStore(persistent: false),
      client: client,
    );
    await registry.save(
      const RemoteServerConfig(
        id: 'w',
        name: 'nas',
        kind: RemoteKind.webdav,
        baseUrl: 'https://nas.example.com/webdav',
      ),
      secret: 'pw',
    );
    final uploader = RemoteUploadService(registry);
    final result = await uploader.uploadAndShare(
      serverId: 'w',
      localPath: 'does-not-matter.7z',
      remoteName: 'x.7z',
    );
    expect(result.failed, isTrue);
    expect(result.error, contains('不支持生成分享链接'));
    expect(result.data, isNull);
  });

  test('上传编排：真实文件上传后可拿到 S3 预签名链接', () async {
    final dir = await Directory.systemTemp.createTemp('a7_remote_');
    final file = File('${dir.path}/payload.7z');
    await file.writeAsBytes(List<int>.filled(2048, 7));
    final prefs = PreferencesService.memory();
    final registry = RemoteRegistry(
      prefs: prefs,
      credentials: RemoteCredentialStore(persistent: false),
      client: client,
    );
    await registry.save(
      const RemoteServerConfig(
        id: 's3',
        name: 'minio',
        kind: RemoteKind.s3,
        baseUrl: 'https://s3.example.com',
        bucket: 'backups',
      ),
      accessKey: 'AKID',
      secretKey: 'SECRET',
    );
    final uploader = RemoteUploadService(registry);
    final result = await uploader.uploadAndShare(
      serverId: 's3',
      localPath: file.path,
      remoteName: 'payload.7z',
    );
    expect(result.ok, isTrue, reason: result.error);
    expect(result.data!.url, contains('X-Amz-Signature'));
    await dir.delete(recursive: true);
  });
}

class _FakeClient extends http.BaseClient {
  _FakeClient(this._handler);

  final Future<http.StreamedResponse> Function(http.BaseRequest) _handler;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    // 真实 Client.send 会在底层建立传输并消费 StreamedRequest 的 body；
    // 这里必须模拟该行为，否则 upload() 中的 pipe(req.sink) 会永久挂起。
    if (request is http.StreamedRequest) {
      final body = request.finalize();
      await body.drain<void>();
    }
    return _handler(request);
  }
}

http.StreamedResponse _stream(
  http.BaseRequest request,
  int status, {
  required String body,
  Map<String, String> headers = const {},
}) =>
    http.StreamedResponse(
      Stream<List<int>>.value(utf8.encode(body)),
      status,
      headers: headers,
      request: request,
    );

const _webdavXml = '''<?xml version="1.0" encoding="utf-8"?>
<D:multistatus xmlns:D="DAV:">
  <D:response>
    <D:href>/webdav/archive7/</D:href>
    <D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop></D:propstat>
  </D:response>
  <D:response>
    <D:href>/webdav/archive7/sub/</D:href>
    <D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop></D:propstat>
  </D:response>
  <D:response>
    <D:href>/webdav/archive7/report%20final.7z</D:href>
    <D:propstat><D:prop>
      <D:resourcetype/>
      <D:getcontentlength>2048</D:getcontentlength>
      <D:getlastmodified>Mon, 21 Nov 2026 10:00:00 GMT</D:getlastmodified>
      <D:displayname>report final.7z</D:displayname>
    </D:prop></D:propstat>
  </D:response>
</D:multistatus>''';

const _s3ListXml = '''<?xml version="1.0" encoding="UTF-8"?>
<ListBucketResult>
  <Name>backups</Name>
  <Contents>
    <Key>archive7/a.7z</Key><Size>1234</Size>
    <LastModified>2026-11-21T06:00:00.000Z</LastModified>
  </Contents>
  <CommonPrefixes><Prefix>archive7/sub/</Prefix></CommonPrefixes>
</ListBucketResult>''';

const _ocsXml = '''<?xml version="1.0"?>
<ocs>
  <meta><statuscode>200</statuscode><message>OK</message></meta>
  <data><url>https://cloud.example.com/s/abc123</url><token>abc123</token></data>
</ocs>''';

const _ocsNoLinkXml = '''<?xml version="1.0"?>
<ocs><meta><statuscode>200</statuscode><message>OK</message></meta><data/></ocs>''';
