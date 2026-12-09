import 'dart:io';

import 'package:archive7_server/src/storage/s3_store.dart';
import 'package:test/test.dart';

void main() {
  test('S3 store sends signed path-style requests over loopback HTTP',
      () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final captured = <HttpRequest>[];
    final bodies = <List<int>>[];
    server.forEach((request) async {
      captured.add(request);
      bodies.add(await request
          .fold<List<int>>([], (out, chunk) => out..addAll(chunk)));
      if (request.method == 'GET') {
        request.response.add([1, 2, 3, 4]);
      }
      await request.response.close();
    });
    addTearDown(() => server.close(force: true));
    final store = S3ObjectStore(S3Config(
      endpoint: 'http://127.0.0.1:${server.port}',
      bucket: 'bucket',
      region: 'us-east-1',
      accessKey: 'access',
      secretKey: 'secret',
      sessionToken: 'session-token',
    ));
    const key = 'tenants/tenant-a/objects/object-a/segments/0';
    await store.putObject(key, [5, 6, 7]);
    expect(await store.getObject(key), [1, 2, 3, 4]);
    await store.deleteObject(key);
    expect(captured.map((request) => request.method), ['PUT', 'GET', 'DELETE']);
    expect(captured.every((request) => request.uri.path == '/bucket/$key'),
        isTrue);
    expect(bodies.first, [5, 6, 7]);
    for (final request in captured) {
      expect(request.headers.value('authorization'),
          startsWith('AWS4-HMAC-SHA256 '));
      expect(request.headers.value('authorization'),
          contains('Credential=access/'));
      expect(request.headers.value('x-amz-security-token'), 'session-token');
      expect(request.headers.value('x-amz-content-sha256'), 'UNSIGNED-PAYLOAD');
    }
  });

  test('S3 store rejects non-loopback HTTP endpoints', () {
    const config = S3Config(
      endpoint: 'http://s3.example.test',
      bucket: 'bucket',
      region: 'us-east-1',
      accessKey: 'access',
      secretKey: 'secret',
    );
    final store = S3ObjectStore(config);
    expect(() => store.objectUri('object'), throwsFormatException);
  });
}
