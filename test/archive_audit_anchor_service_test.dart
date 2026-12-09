import 'dart:convert';
import 'dart:io';

import 'package:archive7/core/archive/archive_audit_anchor_service.dart';
import 'package:archive7/core/archive/archive_audit_key_store.dart';
import 'package:archive7/core/archive/archive_database.dart';
import 'package:archive7/core/archive/archive_models.dart';
import 'package:archive7/core/archive/archive_support.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

const _head =
    '1111111111111111111111111111111111111111111111111111111111111111';
const _otherHead =
    '2222222222222222222222222222222222222222222222222222222222222222';
const _token = 'anchor-test-secret-never-persist';

void main() {
  late Directory temporary;
  late Directory archiveRoot;
  late ArchiveDatabase database;
  late ArchiveAuditKeyStore keys;
  late ArchiveAuditAnchorService service;
  late String organizationId;

  setUp(() async {
    temporary = await Directory.systemTemp.createTemp('a7-anchor-test-');
    archiveRoot = await Directory(p.join(temporary.path, 'archive')).create();
    database = ArchiveDatabase(Directory(p.join(temporary.path, 'data')));
    await database.open();
    organizationId = database.ensureOrganization('Anchor test').id;
    keys = ArchiveAuditKeyStore(
      Directory(p.join(temporary.path, 'keys')),
      secrets: _MemorySecretStore(),
    );
    await keys.publicKeyHex();
    service = ArchiveAuditAnchorService(
      root: archiveRoot,
      database: database,
      keyStore: keys,
      environment: const {},
    );
  });

  tearDown(() async {
    await service.close();
    await database.close();
    await temporary.delete(recursive: true);
  });

  group('file anchors', () {
    test('appends one canonical signed line and independently verifies it',
        () async {
      final file = File(p.join(temporary.path, 'outside', 'anchors.jsonl'));
      final record = await service.anchorFile(
        organizationId: organizationId,
        chainHead: _head,
        chainLength: 7,
        anchorFile: file,
      );

      final line = (await file.readAsLines()).single;
      final payload = jsonDecode(line) as Map<String, dynamic>;
      expect(line, canonicalJson(payload));
      expect(
          payload.keys,
          containsAll([
            'schemaVersion',
            'anchorId',
            'organizationId',
            'chainHead',
            'chainLength',
            'anchoredAt',
            'keyId',
            'publicKey',
            'signature',
          ]));
      expect(payload['anchorId'], record.id);
      expect(payload['organizationId'], organizationId);
      expect(payload['chainHead'], _head);
      expect(payload['chainLength'], 7);
      expect(payload['keyId'], await keys.keyId());
      expect(payload['publicKey'], await keys.publicKeyHex());
      final signature = payload.remove('signature') as String;
      expect(
          await keys.verify(
            message: utf8.encode(canonicalJson(payload)),
            signature: signature,
            publicKey: payload['publicKey'] as String,
          ),
          isTrue);
      expect(record.receiptJson, line);
      expect(
          record.receiptSha256, sha256.convert(utf8.encode(line)).toString());
      expect(database.auditAnchorById(record.id)?.status,
          AuditRecordStatus.completed);

      expect(await service.verifyAnchor(record), isTrue);
      expect(database.auditAnchorById(record.id)?.status,
          AuditRecordStatus.verified);
    });

    test('tampering with the external line fails verification and is recorded',
        () async {
      final file = File(p.join(temporary.path, 'anchors.jsonl'));
      final record = await service.anchorFile(
        organizationId: organizationId,
        chainHead: _head,
        chainLength: 3,
        anchorFile: file,
      );
      final tampered =
          (await file.readAsString()).replaceFirst(_head, _otherHead);
      await file.writeAsString(tampered);

      expect(await service.verifyAnchor(record), isFalse);
      final stored = database.auditAnchorById(record.id)!;
      expect(stored.status, AuditRecordStatus.failed);
      expect(stored.receiptJson, record.receiptJson,
          reason: 'Verification must preserve the original receipt evidence');
      expect(stored.receiptSha256, record.receiptSha256);
    });

    test('rejects archive-root paths and symlinks', () async {
      await expectLater(
        service.anchorFile(
          organizationId: organizationId,
          chainHead: _head,
          chainLength: 0,
          anchorFile: File(p.join(archiveRoot.path, 'anchors.jsonl')),
        ),
        throwsA(isA<FormatException>()),
      );
      if (!Platform.isWindows) {
        final linkedDirectory = Link(p.join(temporary.path, 'linked-root'));
        await linkedDirectory.create(archiveRoot.path);
        await expectLater(
          service.anchorFile(
            organizationId: organizationId,
            chainHead: _head,
            chainLength: 0,
            anchorFile: File(p.join(linkedDirectory.path, 'anchors.jsonl')),
          ),
          throwsA(isA<FormatException>()),
        );
        final target = File(p.join(temporary.path, 'real.jsonl'));
        final link = Link(p.join(temporary.path, 'link.jsonl'));
        await target.writeAsString('');
        await link.create(target.path);
        await expectLater(
          service.anchorFile(
            organizationId: organizationId,
            chainHead: _head,
            chainLength: 0,
            anchorFile: File(link.path),
          ),
          throwsA(isA<FileSystemException>()),
        );
        expect(await target.readAsString(), isEmpty);
      }
    });

    test('repeated appends create distinct records without losing either line',
        () async {
      final file = File(p.join(temporary.path, 'repeat.jsonl'));
      Future<AuditAnchorRecord> anchor() => service.anchorFile(
            organizationId: organizationId,
            chainHead: _head,
            chainLength: 9,
            anchorFile: file,
          );
      final records = await Future.wait([anchor(), anchor()]);

      final lines = await file.readAsLines();
      expect(lines, hasLength(2));
      expect(records.map((record) => record.id).toSet(), hasLength(2));
      expect(database.auditAnchors(), hasLength(2));
      for (final record in records) {
        expect(await service.verifyAnchor(record), isTrue);
      }
      expect(lines.every((line) => line.endsWith('}')), isTrue);
    });
  });

  group('HTTPS anchors', () {
    late Directory certificateDirectory;
    late File certificate;
    late File privateKey;
    late _AnchorServer server;
    late http.Client client;

    setUpAll(() async {
      certificateDirectory =
          await Directory.systemTemp.createTemp('a7-anchor-tls-');
      certificate = File(p.join(certificateDirectory.path, 'cert.pem'));
      privateKey = File(p.join(certificateDirectory.path, 'key.pem'));
      final result = await Process.run('openssl', [
        'req',
        '-x509',
        '-newkey',
        'rsa:2048',
        '-nodes',
        '-days',
        '1',
        '-subj',
        '/CN=localhost',
        '-addext',
        'subjectAltName=DNS:localhost,IP:127.0.0.1',
        '-keyout',
        privateKey.path,
        '-out',
        certificate.path,
      ]);
      expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
    });

    tearDownAll(() async {
      await certificateDirectory.delete(recursive: true);
    });

    setUp(() async {
      final context = SecurityContext()
        ..useCertificateChain(certificate.path)
        ..usePrivateKey(privateKey.path);
      server = _AnchorServer(context);
      await server.start();
      HttpOverrides.runWithHttpOverrides(
        () => client = http.Client(),
        _LoopbackTlsOverrides(),
      );
      await service.close();
      service = ArchiveAuditAnchorService(
        root: archiveRoot,
        database: database,
        keyStore: keys,
        client: client,
        environment: const {},
      );
    });

    tearDown(() async {
      client.close();
      await server.close();
    });

    test('POST receipt and GET evidence verify hash, signature, head and key',
        () async {
      final record = await service.anchorHttps(
        organizationId: organizationId,
        chainHead: _head,
        chainLength: 11,
        url: server.url,
      );
      expect(server.posts, hasLength(1));
      expect(server.gets, isEmpty);
      expect(record.targetUri, server.url);
      expect(record.status, AuditRecordStatus.completed);
      expect(record.receiptSha256,
          sha256.convert(utf8.encode(record.receiptJson)).toString());

      expect(await service.verifyAnchor(record), isTrue);
      expect(server.gets.single.uri.queryParameters['id'], record.id);
      expect(database.auditAnchorById(record.id)?.status,
          AuditRecordStatus.verified);
    });

    test('receipt mismatch is rejected without inserting an anchor', () async {
      server.mismatchReceipt = true;
      await expectLater(
        service.anchorHttps(
          organizationId: organizationId,
          chainHead: _head,
          chainLength: 11,
          url: server.url,
        ),
        throwsA(isA<FormatException>()),
      );
      expect(database.auditAnchors(), isEmpty);
    });

    test('remote tampering marks the persisted HTTPS anchor failed', () async {
      final record = await service.anchorHttps(
        organizationId: organizationId,
        chainHead: _head,
        chainLength: 11,
        url: server.url,
      );
      expect(await service.verifyAnchor(record), isTrue);
      server.tamperReceipt = true;

      expect(await service.verifyAnchor(record), isFalse);
      expect(database.auditAnchorById(record.id)?.status,
          AuditRecordStatus.failed);
    });

    test('a bad signature with a matching receipt hash is still rejected',
        () async {
      final record = await service.anchorHttps(
        organizationId: organizationId,
        chainHead: _head,
        chainLength: 11,
        url: server.url,
      );
      final receipt = jsonDecode(record.receiptJson) as Map<String, dynamic>;
      final payload = receipt['payload'] as Map<String, dynamic>;
      payload['signature'] = base64.encode(List<int>.filled(64, 0));
      final forgedJson = canonicalJson(receipt);
      final forged = AuditAnchorRecord(
        id: record.id,
        targetType: record.targetType,
        targetUri: record.targetUri,
        chainHead: record.chainHead,
        chainLength: record.chainLength,
        anchoredAt: record.anchoredAt,
        receiptJson: forgedJson,
        receiptSha256: sha256.convert(utf8.encode(forgedJson)).toString(),
        signature: payload['signature'] as String,
        status: AuditRecordStatus.completed,
      );
      server.receipt = receipt;

      expect(await service.verifyAnchor(forged), isFalse);
      expect(database.auditAnchorById(record.id)?.status,
          AuditRecordStatus.failed);
    });

    test(
        'argument and environment tokens authorize requests but are not stored',
        () async {
      final fromArgument = await service.anchorHttps(
        organizationId: organizationId,
        chainHead: _head,
        chainLength: 1,
        url: server.url,
        token: _token,
      );
      expect(server.authorizations, ['Bearer $_token']);
      expect(await service.verifyAnchor(fromArgument, token: _token), isTrue);
      expect(server.authorizations.last, 'Bearer $_token');
      for (final value in [
        fromArgument.targetUri,
        fromArgument.receiptJson,
        fromArgument.receiptSha256,
        fromArgument.signature,
      ]) {
        expect(value.contains(_token), isFalse);
      }

      await service.close();
      service = ArchiveAuditAnchorService(
        root: archiveRoot,
        database: database,
        keyStore: keys,
        client: client,
        environment: const {'ARCHIVE7_AUDIT_ANCHOR_TOKEN': _token},
      );
      final fromEnvironment = await service.anchorHttps(
        organizationId: organizationId,
        chainHead: _head,
        chainLength: 2,
        url: server.url,
      );
      expect(await service.verifyAnchor(fromEnvironment), isTrue);
      expect(server.authorizations.every((value) => value == 'Bearer $_token'),
          isTrue);
      expect(
          database.auditAnchors().any((record) =>
              '${record.targetUri}${record.receiptJson}${record.signature}'
                  .contains(_token)),
          isFalse);
    });

    test('a receipt echoing credentials is rejected', () async {
      server.echoAuthorization = true;
      await expectLater(
        service.anchorHttps(
          organizationId: organizationId,
          chainHead: _head,
          chainLength: 1,
          url: server.url,
          token: _token,
        ),
        throwsA(isA<FormatException>()),
      );
      expect(database.auditAnchors(), isEmpty);
    });
  });

  test('insecure HTTP is rejected unless explicitly enabled for loopback tests',
      () async {
    final plain = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(plain.close);
    final url = 'http://127.0.0.1:${plain.port}/anchor';
    plain.listen((request) async {
      request.response.statusCode = 500;
      await request.response.close();
    });
    await expectLater(
      service.anchorHttps(
        organizationId: organizationId,
        chainHead: _head,
        chainLength: 0,
        url: url,
      ),
      throwsA(isA<FormatException>()),
    );
    await service.close();
    service = ArchiveAuditAnchorService(
      root: archiveRoot,
      database: database,
      keyStore: keys,
      allowInsecureHttpForTesting: true,
      environment: const {},
    );
    await expectLater(
      service.anchorHttps(
        organizationId: organizationId,
        chainHead: _head,
        chainLength: 0,
        url: url,
      ),
      throwsA(isA<http.ClientException>()),
    );
  });
}

class _MemorySecretStore implements ArchiveAuditSecretStore {
  final Map<String, String> _values = {};

  @override
  Future<String?> lookup(String target) async => _values[target];

  @override
  Future<bool> save(String target, String secret, {String note = ''}) async {
    _values[target] = secret;
    return true;
  }
}

class _LoopbackTlsOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)
        ..badCertificateCallback = (cert, host, port) => host == '127.0.0.1';
}

class _AnchorServer {
  _AnchorServer(this.context);

  final SecurityContext context;
  late final HttpServer _server;
  Map<String, dynamic>? receipt;
  bool mismatchReceipt = false;
  bool tamperReceipt = false;
  bool echoAuthorization = false;
  final List<HttpRequest> posts = [];
  final List<HttpRequest> gets = [];
  final List<String> authorizations = [];

  String get url => 'https://127.0.0.1:${_server.port}/anchor';

  Future<void> start() async {
    _server =
        await HttpServer.bindSecure(InternetAddress.loopbackIPv4, 0, context);
    _server.listen(_handle);
  }

  Future<void> _handle(HttpRequest request) async {
    final body = await utf8.decoder.bind(request).join();
    request.response.headers.contentType = ContentType.json;
    final authorization =
        request.headers.value(HttpHeaders.authorizationHeader);
    if (authorization != null) authorizations.add(authorization);
    if (request.method == 'POST') {
      posts.add(request);
      final payload = jsonDecode(body) as Map<String, dynamic>;
      receipt = {
        'anchorId': payload['anchorId'],
        'chainHead': mismatchReceipt ? _otherHead : payload['chainHead'],
        'chainLength': payload['chainLength'],
        'payload': payload,
        if (echoAuthorization) 'debugAuthorization': authorization,
      };
    } else if (request.method == 'GET') {
      gets.add(request);
    } else {
      request.response.statusCode = HttpStatus.methodNotAllowed;
    }
    if (receipt == null) {
      request.response.statusCode = HttpStatus.notFound;
    } else if (tamperReceipt) {
      final tampered =
          jsonDecode(canonicalJson(receipt)) as Map<String, dynamic>;
      (tampered['payload'] as Map<String, dynamic>)['signature'] =
          base64.encode(List<int>.filled(64, 0));
      request.response.write(canonicalJson(tampered));
    } else {
      request.response.write(canonicalJson(receipt));
    }
    await request.response.close();
  }

  Future<void> close() => _server.close(force: true);
}
