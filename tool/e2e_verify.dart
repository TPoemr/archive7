// 自建服务器连接器端到端验证：连真实 HTTP 服务端跑完整文件流程。
//
// 用法：
//   A7_WEBDAV_URL=http://127.0.0.1:8085 A7_S3_URL=http://127.0.0.1:9002 \
//     dart run tool/e2e_verify.dart [all|webdav|s3]
//
// 凭据全部从环境变量读取，默认值只适用于本机测试服务端：
//   A7_WEBDAV_USER        WebDAV 用户名（默认 admin）
//   A7_WEBDAV_PASS        WebDAV 密码（默认 password）
//   A7_WEBDAV_REMOTE_DIR  WebDAV 测试目录（默认 /archive7）
//   A7_S3_ACCESS_KEY      S3 AccessKeyId（默认 test）
//   A7_S3_SECRET_KEY      S3 SecretAccessKey（默认 test）
//   A7_S3_REGION          S3 区域（默认 us-east-1；R2 用 auto）
//   A7_S3_BUCKET          S3 桶名（默认 archive7-e2e）
//   A7_NEXTCLOUD_URL      Nextcloud 站点根（如 https://cloud.example.com）
//   A7_NEXTCLOUD_USER     用户名
//   A7_NEXTCLOUD_PASS     密码 / 应用密码（推荐用应用密码）
//   A7_NEXTCLOUD_DAV      WebDAV 根（默认 /remote.php/dav/files/<user>）
//
// 真实 NAS / MinIO / R2 / Nextcloud 请用环境变量传入凭据，
// 不要把任何真实密钥写进仓库或提交记录。
// 本机回环必须清除代理：unset http_proxy https_proxy HTTP_PROXY HTTPS_PROXY ...

import 'dart:convert';
import 'dart:io';

import 'package:archive7/core/remote/models.dart';
import 'package:archive7/core/remote/nextcloud_storage.dart';
import 'package:archive7/core/remote/s3_storage.dart';
import 'package:archive7/core/remote/webdav_storage.dart';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

int _failures = 0;

String _env(String key, String fallback) =>
    Platform.environment[key] ?? fallback;

void _check(String name, bool ok, [String detail = '']) {
  stdout.writeln(
    '${ok ? 'PASS' : 'FAIL'}  $name${detail.isEmpty ? '' : '  ::  $detail'}',
  );
  if (!ok) _failures++;
}

bool _same(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

String _hex(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

List<int> _hmacSha256(List<int> key, String data) =>
    Hmac(sha256, key).convert(utf8.encode(data)).bytes;

// CreateBucket 的独立 SigV4 签名：验证脚本不复用 S3Storage 的私有实现，
// 因此对 moto 与真实 MinIO/R2 都自包含可用。
Future<void> _createBucket(
  String url,
  String bucket,
  String ak,
  String sk,
  String region,
) async {
  final uri = Uri.parse('$url/$bucket');
  final now = DateTime.now().toUtc();
  String p2(int n) => n.toString().padLeft(2, '0');
  final amzDate =
      '${now.year}${p2(now.month)}${p2(now.day)}T${p2(now.hour)}${p2(now.minute)}${p2(now.second)}Z';
  final dateStamp = amzDate.substring(0, 8);
  final host = uri.host + (uri.hasPort ? ':${uri.port}' : '');
  final payloadHash = _hex(sha256.convert(const <int>[]).bytes);
  final canonicalHeaders =
      'host:$host\nx-amz-content-sha256:$payloadHash\nx-amz-date:$amzDate\n';
  const signedHeaders = 'host;x-amz-content-sha256;x-amz-date';
  final canonicalRequest =
      'PUT\n${uri.path}\n\n$canonicalHeaders\n$signedHeaders\n$payloadHash';
  final scope = '$dateStamp/$region/s3/aws4_request';
  final stringToSign = 'AWS4-HMAC-SHA256\n$amzDate\n$scope\n'
      '${_hex(sha256.convert(utf8.encode(canonicalRequest)).bytes)}';

  List<int> key = utf8.encode('AWS4$sk');
  key = _hmacSha256(key, dateStamp);
  key = _hmacSha256(key, region);
  key = _hmacSha256(key, 's3');
  key = _hmacSha256(key, 'aws4_request');
  final signature = _hex(_hmacSha256(key, stringToSign));

  final req = http.Request('PUT', uri)
    ..headers['Authorization'] =
        'AWS4-HMAC-SHA256 Credential=$ak/$scope, '
        'SignedHeaders=$signedHeaders, Signature=$signature'
    ..headers['x-amz-content-sha256'] = payloadHash
    ..headers['x-amz-date'] = amzDate;
  final resp = await http.Client().send(req);
  await resp.stream.drain<void>();
  final ok = resp.statusCode == 200 || resp.statusCode == 409;
  _check('S3/create bucket', ok, 'HTTP ${resp.statusCode}');
}

Future<void> _mkcol(String url, String path, String user, String pass) async {
  final req = http.Request('MKCOL', Uri.parse('$url$path'))
    ..headers['Authorization'] =
        'Basic ${base64.encode(utf8.encode('$user:$pass'))}';
  final resp = await http.Client().send(req);
  await resp.stream.drain<void>();
}

Future<void> main(List<String> args) async {
  final mode = args.isEmpty ? 'all' : args.first;
  final webdavUrl =
      Platform.environment['A7_WEBDAV_URL'] ?? 'http://127.0.0.1:8080';
  final s3Url = Platform.environment['A7_S3_URL'] ?? 'http://127.0.0.1:5000';

  final davUser = _env('A7_WEBDAV_USER', 'admin');
  final davPass = _env('A7_WEBDAV_PASS', 'password');
  final davDir = _env('A7_WEBDAV_REMOTE_DIR', '/archive7');
  final s3Ak = _env('A7_S3_ACCESS_KEY', 'test');
  final s3Sk = _env('A7_S3_SECRET_KEY', 'test');
  final s3Region = _env('A7_S3_REGION', 'us-east-1');
  final s3Bucket = _env('A7_S3_BUCKET', 'archive7-e2e');
  final ncUrl = _env('A7_NEXTCLOUD_URL', '');
  final ncUser = _env('A7_NEXTCLOUD_USER', '');
  final ncPass = _env('A7_NEXTCLOUD_PASS', '');
  final ncDav = _env('A7_NEXTCLOUD_DAV', '/remote.php/dav/files/$ncUser');

  final work = await Directory.systemTemp.createTemp('a7_e2e_');
  final src = File('${work.path}/payload.bin');
  final expected = List<int>.generate(4096, (i) => (i * 7) % 256);
  await src.writeAsBytes(expected);

  if (mode == 'all' || mode == 'webdav') {
    await _verifyWebDav(
      webdavUrl,
      davUser,
      davPass,
      davDir,
      src,
      expected,
      work.path,
    );
  }
  if (mode == 'all' || mode == 's3') {
    await _verifyS3(
      s3Url,
      s3Ak,
      s3Sk,
      s3Region,
      s3Bucket,
      src,
      expected,
      work.path,
    );
  }
  if (mode == 'all' || mode == 'nextcloud') {
    if (ncUrl.isNotEmpty && ncUser.isNotEmpty) {
      await _verifyNextcloud(
        ncUrl,
        ncUser,
        ncPass,
        ncDav,
        src,
        expected,
        work.path,
      );
    } else if (mode == 'nextcloud') {
      stdout.writeln('SKIP Nextcloud: 请设置 A7_NEXTCLOUD_URL 与 A7_NEXTCLOUD_USER');
    }
  }

  await work.delete(recursive: true);
  stdout.writeln(
    _failures == 0 ? 'E2E ALL PASS' : 'E2E FAILURES=$_failures',
  );
  if (_failures > 0) exitCode = 1;
}

Future<void> _verifyWebDav(
  String url,
  String user,
  String pass,
  String remoteDir,
  File src,
  List<int> expected,
  String work,
) async {
  stdout.writeln('--- WebDAV $url ---');
  // WebDAV 的 MKCOL 要求父目录存在，先建配置根（真实 NAS 需给可写目录）。
  await _mkcol(url, remoteDir, user, pass);

  final storage = WebDavStorage(
    RemoteServerConfig(
      id: 'e2e-dav',
      name: 'e2e',
      kind: RemoteKind.webdav,
      baseUrl: url,
      username: user,
      remoteDir: remoteDir,
    ),
  )..setCredential(pass);
  final probe = await storage.testConnection();
  _check('WebDAV/testConnection', probe.ok, probe.error ?? '');

  final mk = await storage.createDirectory('sub');
  _check('WebDAV/createDirectory', mk.ok, mk.error ?? '');

  final up = await storage.upload(src.path, 'sub/payload.bin');
  _check('WebDAV/upload', up.ok, up.error ?? '');

  final list = await storage.list('sub');
  _check('WebDAV/list', list.ok, list.error ?? '');
  final names = list.data.map((e) => e.name).toList();
  _check('WebDAV/list contains payload.bin', names.contains('payload.bin'),
      names.toString());

  final dlPath = '$work/dav-dl.bin';
  final dl = await storage.download('sub/payload.bin', dlPath);
  _check('WebDAV/download', dl.ok, dl.error ?? '');
  if (dl.ok) {
    final got = await File(dlPath).readAsBytes();
    _check('WebDAV/content identical', _same(got, expected), '${got.length} bytes');
  }

  final share = await storage.share('sub/payload.bin');
  _check('WebDAV/share honestly fails', share.failed, share.error ?? '');

  final del = await storage.delete('sub/payload.bin');
  _check('WebDAV/delete', del.ok, del.error ?? '');
  storage.close();
}

Future<void> _verifyS3(
  String url,
  String ak,
  String sk,
  String region,
  String bucket,
  File src,
  List<int> expected,
  String work,
) async {
  stdout.writeln('--- S3 $url ---');
  await _createBucket(url, bucket, ak, sk, region);

  final storage = S3Storage(
    RemoteServerConfig(
      id: 'e2e-s3',
      name: 'e2e',
      kind: RemoteKind.s3,
      baseUrl: url,
      bucket: bucket,
      region: region,
      remoteDir: '/archive7',
    ),
  )..setCredential(accessKey: ak, secretKey: sk);
  final probe = await storage.testConnection();
  _check('S3/testConnection', probe.ok, probe.error ?? '');

  final up = await storage.upload(src.path, 'payload.bin');
  _check('S3/upload', up.ok, up.error ?? '');

  final list = await storage.list('');
  _check('S3/list', list.ok, list.error ?? '');
  final names = list.data.map((e) => e.name).toList();
  _check('S3/list contains payload.bin', names.contains('payload.bin'),
      names.toString());

  final dlPath = '$work/s3-dl.bin';
  final dl = await storage.download('payload.bin', dlPath);
  _check('S3/download', dl.ok, dl.error ?? '');
  if (dl.ok) {
    final got = await File(dlPath).readAsBytes();
    _check('S3/content identical', _same(got, expected), '${got.length} bytes');
  }

  final share = await storage.share(
    'payload.bin',
    expires: const Duration(minutes: 5),
  );
  _check('S3/share presigned',
      share.ok && (share.data?.url.contains('X-Amz-Signature') ?? false),
      share.error ?? '');
  if (share.ok) {
    final resp = await http.get(Uri.parse(share.data!.url));
    _check('S3/presigned URL fetch', resp.statusCode == 200,
        'HTTP ${resp.statusCode}');
    if (resp.statusCode == 200) {
      _check('S3/presigned content identical', _same(resp.bodyBytes, expected),
          '${resp.bodyBytes.length} bytes');
    }
  }

  final del = await storage.delete('payload.bin');
  _check('S3/delete', del.ok, del.error ?? '');
  storage.close();
}

Future<void> _verifyNextcloud(
  String url,
  String user,
  String pass,
  String davRoot,
  File src,
  List<int> expected,
  String work,
) async {
  stdout.writeln('--- Nextcloud $url ---');
  final site = url.endsWith('/') ? url : '$url/';
  final storage = NextcloudStorage(
    RemoteServerConfig(
      id: 'e2e-nc',
      name: 'e2e',
      kind: RemoteKind.nextcloud,
      baseUrl: site,
      username: user,
      remoteDir: davRoot,
    ),
  )..setCredential(pass);

  final probe = await storage.testConnection();
  _check('Nextcloud/testConnection', probe.ok, probe.error ?? '');

  final mk = await storage.createDirectory('a7-e2e');
  _check('Nextcloud/createDirectory', mk.ok, mk.error ?? '');

  final up = await storage.upload(src.path, 'a7-e2e/payload.bin');
  _check('Nextcloud/upload', up.ok, up.error ?? '');

  final list = await storage.list('a7-e2e');
  _check('Nextcloud/list', list.ok, list.error ?? '');
  final names = list.data.map((e) => e.name).toList();
  _check('Nextcloud/list contains payload.bin', names.contains('payload.bin'),
      names.toString());

  final dlPath = '$work/nc-dl.bin';
  final dl = await storage.download('a7-e2e/payload.bin', dlPath);
  _check('Nextcloud/download', dl.ok, dl.error ?? '');
  if (dl.ok) {
    final got = await File(dlPath).readAsBytes();
    _check('Nextcloud/content identical', _same(got, expected),
        '${got.length} bytes');
  }

  // 关键项：OCS Share API 必须由服务端真实生成链接，不能伪造。
  final share = await storage.share('a7-e2e/payload.bin');
  _check('Nextcloud/share real OCS link',
      share.ok && (share.data?.url.isNotEmpty ?? false), share.error ?? '');
  if (share.ok) {
    stdout.writeln('       link=${share.data!.url}');
    final resp = await http.get(Uri.parse(share.data!.url));
    _check('Nextcloud/share link reachable', resp.statusCode == 200,
        'HTTP ${resp.statusCode}');
  }

  final del = await storage.delete('a7-e2e/payload.bin');
  _check('Nextcloud/delete', del.ok, del.error ?? '');
  storage.close();
}
