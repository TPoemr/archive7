import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive7/core/download/iso_download_service.dart';
import 'package:archive7/core/download/iso_source.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

class _FakeClient extends http.BaseClient {
  _FakeClient(this.body, {this.status = 200, this.honorRange = false});

  final List<int> body;
  final int status;
  final bool honorRange;
  final List<http.BaseRequest> requests = [];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    requests.add(request);
    await request.finalize().drain<void>();
    final range = request.headers['Range'];
    var bytes = body;
    var code = status;
    if (honorRange && range != null && range.startsWith('bytes=')) {
      final start = int.parse(range.substring(6, range.length - 1));
      bytes = body.sublist(start);
      code = 206;
    }
    return http.StreamedResponse(
      Stream<List<int>>.value(bytes),
      code,
      headers: {'content-type': 'application/octet-stream'},
      contentLength: bytes.length,
      request: request,
    );
  }
}

void main() {
  late Directory tmp;
  late Uint8List iso;
  late String digest;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('a7_iso_dl_');
    iso = Uint8List(0x8006);
    iso.setRange(0x8001, 0x8006, utf8.encode('CD001'));
    iso[0] = 0x01;
    digest = sha256.convert(iso).toString();
  });

  tearDown(() async {
    if (tmp.existsSync()) await tmp.delete(recursive: true);
  });

  IsoCandidate candidate({
    String url = 'https://releases.ubuntu.com/24.04/ubuntu-24.04.iso',
    String? sha,
  }) =>
      IsoCandidate(
        name: 'ubuntu-24.04.iso',
        url: url,
        source: IsoSourceKind.officialUrl,
        sha256: sha ?? digest,
      );

  test('HTTPS 官方源下载、校验并原子改名', () async {
    final client = _FakeClient(iso);
    final service = IsoDownloadService(client: client, downloadDir: tmp.path);
    final result = await service.download(candidate());

    expect(result.ok, isTrue, reason: result.error);
    expect(result.digest, digest);
    expect(File(result.path).readAsBytesSync(), iso);
    expect(File('${result.path}.part').existsSync(), isFalse);
    expect(client.requests.single.url.scheme, 'https');
  });

  test('校验失败保留 .part，不生成可用 ISO', () async {
    final service = IsoDownloadService(
      client: _FakeClient(iso),
      downloadDir: tmp.path,
    );
    final result = await service.download(
      candidate(sha: '0' * 64),
    );
    expect(result.ok, isFalse);
    expect(result.error, contains('校验失败'));
    expect(File('${tmp.path}/ubuntu-24.04.iso.part').existsSync(), isTrue);
    expect(File('${tmp.path}/ubuntu-24.04.iso').existsSync(), isFalse);
  });

  test('非白名单域名直接拒绝', () async {
    final service = IsoDownloadService(
      client: _FakeClient(iso),
      downloadDir: tmp.path,
    );
    final result = await service.download(
      candidate(url: 'https://evil-microsoft.com/ubuntu.iso'),
    );
    expect(result.ok, isFalse);
    expect(result.error, contains('白名单'));
  });

  test('Range 续传并校验完整文件', () async {
    final prefix = iso.sublist(0, 0x4000);
    File('${tmp.path}/ubuntu-24.04.iso.part').writeAsBytesSync(prefix);
    final service = IsoDownloadService(
      client: _FakeClient(iso, honorRange: true),
      downloadDir: tmp.path,
    );
    final result = await service.download(candidate());
    expect(result.ok, isTrue, reason: result.error);
    expect(result.resumed, isTrue);
    expect(File(result.path).readAsBytesSync(), iso);
  });

  test('非 200/206 响应直接失败', () async {
    final service = IsoDownloadService(
      client: _FakeClient(iso, status: 503),
      downloadDir: tmp.path,
    );
    final result = await service.download(candidate());
    expect(result.ok, isFalse);
    expect(result.error, contains('HTTP 503'));
  });

  test('缺少校验值时拒绝下载', () async {
    final service = IsoDownloadService(
      client: _FakeClient(iso),
      downloadDir: tmp.path,
    );
    final result = await service.download(
      const IsoCandidate(
        name: 'no-hash.iso',
        url: 'https://releases.ubuntu.com/no-hash.iso',
        source: IsoSourceKind.officialUrl,
      ),
    );
    expect(result.ok, isFalse);
    expect(result.error, contains('校验值'));
  });
}
