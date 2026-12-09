import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive7_server/src/api/archive_api.dart';
import 'package:archive7_server/src/auth/session_service.dart';
import 'package:archive7_server/src/auth/token_service.dart';
import 'package:archive7_server/src/authz/repository.dart';
import 'package:archive7_server/src/db/connection.dart';
import 'package:archive7_server/src/storage/encrypted_object_service.dart';
import 'package:archive7_server/src/storage/envelope_cipher.dart';
import 'package:archive7_server/src/storage/s3_store.dart';
import 'package:postgres/postgres.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';
import 'package:uuid/uuid.dart';

void main() {
  final enabled = Platform.environment['A7_TEST_POSTGRES'] == 'true';
  group('Organization HTTP API', () {
    late ArchiveDatabaseConnection database;
    late OrganizationRepository repository;
    late SessionService sessions;
    late ArchiveApi api;
    late Handler handler;
    late _MemoryS3 objectStore;
    late Map<String, String> tenant;
    late AuthenticatedIdentity admin;
    late AuthenticatedIdentity reader;

    setUpAll(() async {
      database = ArchiveDatabaseConnection(const DatabaseConfig(
        host: '127.0.0.1',
        port: 55432,
        database: 'archive7',
        username: 'archive7',
        password: 'archive7-dev-only',
        sslMode: SslMode.disable,
      ));
      await database.open();
      repository = OrganizationRepository(database);
      final suffix = const Uuid().v4();
      tenant = await repository.bootstrap(
        tenantName: 'API tenant $suffix',
        organizationName: 'API organization $suffix',
        issuer: 'local',
        subject: 'api-admin',
        displayName: 'API Admin',
      );
      admin = await repository.resolveIdentity(
        tenantId: tenant['tenantId']!,
        issuer: 'local',
        subject: 'api-admin',
        displayName: 'API Admin',
      );
      final adminContext = await repository.accessContext(admin);
      await repository.assignMember(
        adminContext,
        issuer: 'local',
        subject: 'api-reader',
        displayName: 'API Reader',
        role: 'reader',
      );
      reader = await repository.resolveIdentity(
        tenantId: tenant['tenantId']!,
        issuer: 'local',
        subject: 'api-reader',
        displayName: 'API Reader',
      );
      sessions = SessionService(
        database,
        AccessTokenService(
          signingSecret: 'api-integration-test-signing-secret-32-bytes',
          issuer: 'archive7',
          audience: 'archive7-desktop',
        ),
      );
      objectStore = _MemoryS3();
      final kms =
          LocalDevelopmentKms(Uint8List.fromList(List<int>.filled(32, 61)));
      api = ArchiveApi(
        repository: repository,
        sessions: sessions,
        authenticate: sessions.validateAccessToken,
        readiness: () async => true,
        encryptedObjects: (tenantId) => EncryptedObjectService(
          kms: kms,
          objects: objectStore,
          tenantId: tenantId,
          segmentBytes: 1024,
        ),
        tempDirectory: Directory.systemTemp,
      );
      handler = api.handler;
    });

    tearDownAll(() async => database.close());

    test('health works and protected routes require a live session', () async {
      final health =
          await handler(Request('GET', Uri.parse('http://localhost/healthz')));
      expect(health.statusCode, 200);
      final ready =
          await handler(Request('GET', Uri.parse('http://localhost/readyz')));
      expect(ready.statusCode, 200);
      final unauthorized =
          await handler(Request('GET', Uri.parse('http://localhost/v1/me')));
      expect(unauthorized.statusCode, 401);

      final issued = await sessions.create(admin);
      final me = await handler(_request('GET', '/v1/me', issued.accessToken));
      expect(me.statusCode, 200);
      expect(jsonDecode(await me.readAsString())['roles'], contains('admin'));

      await sessions.logout(
        tenantId: admin.tenantId,
        sessionId: issued.identity.sessionId!,
      );
      final revoked =
          await handler(_request('GET', '/v1/me', issued.accessToken));
      expect(revoked.statusCode, 401);
    });

    test('archive creation enforces RBAC and deny ACL filters search',
        () async {
      final adminSession = await sessions.create(admin);
      final created = await handler(_request(
        'POST',
        '/v1/archives',
        adminSession.accessToken,
        body: {
          'repositoryId': tenant['repositoryId'],
          'accessionId': 'api-accession',
          'archiveNumber': 'API-001',
          'title': 'API governed contract',
        },
      ));
      expect(created.statusCode, 201);
      final unit = jsonDecode(await created.readAsString());
      final audit =
          await handler(_request('GET', '/v1/audit', adminSession.accessToken));
      expect(audit.statusCode, 200);
      expect(jsonDecode(await audit.readAsString())['items'],
          contains(containsPair('action', 'archive.create')));

      final readerSession = await sessions.create(reader);
      final forbidden = await handler(_request(
        'POST',
        '/v1/archives',
        readerSession.accessToken,
        body: {
          'repositoryId': tenant['repositoryId'],
          'accessionId': 'reader-accession',
          'archiveNumber': 'API-002',
          'title': 'Reader cannot create',
        },
      ));
      expect(forbidden.statusCode, 403);

      final beforeDeny = await handler(_request(
          'GET', '/v1/archives?q=governed', readerSession.accessToken));
      expect(
          jsonDecode(await beforeDeny.readAsString())['items'], hasLength(1));

      final acl = await handler(_request(
        'PUT',
        '/v1/acl',
        adminSession.accessToken,
        body: {
          'resourceId': unit['id'],
          'subjectType': 'user',
          'subjectId': reader.identityId,
          'effect': 'deny',
          'permissions': ['viewArchive'],
        },
      ));
      expect(acl.statusCode, 204);
      final afterDeny = await handler(_request(
          'GET', '/v1/archives?q=governed', readerSession.accessToken));
      expect(jsonDecode(await afterDeny.readAsString())['items'], isEmpty);
    });

    test('member assignment is restricted to administrators', () async {
      final adminSession = await sessions.create(admin);
      final assigned = await handler(_request(
        'POST',
        '/v1/members',
        adminSession.accessToken,
        body: {
          'issuer': 'ldap:example.test:389',
          'subject': 'uid=archivist,ou=people,dc=example,dc=test',
          'displayName': 'Assigned Archivist',
          'role': 'archivist',
        },
      ));
      expect(assigned.statusCode, 204);
      final members = await handler(
          _request('GET', '/v1/members', adminSession.accessToken));
      expect(members.statusCode, 200);
      expect(jsonDecode(await members.readAsString())['items'],
          contains(containsPair('displayName', 'Assigned Archivist')));

      final readerSession = await sessions.create(reader);
      final forbidden = await handler(
          _request('GET', '/v1/members', readerSession.accessToken));
      expect(forbidden.statusCode, 403);
    });

    test('encrypted object download enforces confidential unit access',
        () async {
      final adminSession = await sessions.create(admin);
      final created = await handler(_request(
        'POST',
        '/v1/archives',
        adminSession.accessToken,
        body: {
          'repositoryId': tenant['repositoryId'],
          'accessionId': 'confidential-accession',
          'archiveNumber': 'API-CONF',
          'title': 'Confidential object contract',
          'accessLevel': 'confidential',
        },
      ));
      expect(created.statusCode, 201);
      final unit = jsonDecode(await created.readAsString());
      final bytes = List<int>.generate(5000, (i) => i % 251);
      final uploaded = await handler(Request(
        'POST',
        Uri.parse(
            'http://localhost/v1/archives/${unit['id']}/objects?name=secret.bin&mime=application/octet-stream'),
        headers: {'authorization': 'Bearer ${adminSession.accessToken}'},
        body: bytes,
      ));
      expect(uploaded.statusCode, 201);
      final object = jsonDecode(await uploaded.readAsString());

      final downloaded = await handler(_request(
          'GET', '/v1/objects/${object['id']}', adminSession.accessToken));
      expect(downloaded.statusCode, 200);
      expect(await downloaded.read().expand((chunk) => chunk).toList(), bytes);

      final readerSession = await sessions.create(reader);
      final forbidden = await handler(_request(
          'GET', '/v1/objects/${object['id']}', readerSession.accessToken));
      expect(forbidden.statusCode, 404);
    });

    test('refresh rotates credentials and logout invalidates the new session',
        () async {
      final issued = await sessions.create(admin);
      final refreshed = await handler(Request(
        'POST',
        Uri.parse('http://localhost/v1/auth/refresh'),
        headers: const {'content-type': 'application/json'},
        body: jsonEncode({
          'tenantId': admin.tenantId,
          'refreshToken': issued.refreshToken,
        }),
      ));
      expect(refreshed.statusCode, 200);
      final tokens = jsonDecode(await refreshed.readAsString());
      expect(tokens['refreshToken'], isNot(issued.refreshToken));
      final oldAccess =
          await handler(_request('GET', '/v1/me', issued.accessToken));
      expect(oldAccess.statusCode, 401);

      final logout = await handler(
          _request('POST', '/v1/auth/logout', tokens['accessToken'] as String));
      expect(logout.statusCode, 200);
      final revoked = await handler(
          _request('GET', '/v1/me', tokens['accessToken'] as String));
      expect(revoked.statusCode, 401);
    });
  },
      skip: !enabled
          ? 'Set A7_TEST_POSTGRES=true to run integration tests'
          : false);
}

class _MemoryS3 extends S3ObjectStore {
  _MemoryS3()
      : super(const S3Config(
          endpoint: 'https://s3.example.test',
          bucket: 'bucket',
          region: 'us-east-1',
          accessKey: 'access',
          secretKey: 'secret',
        ));

  final values = <String, List<int>>{};

  @override
  Future<void> putObject(String key, List<int> bytes) async =>
      values[key] = bytes;

  @override
  Future<List<int>> getObject(String key) async => values[key]!;

  @override
  Future<void> deleteObject(String key) async => values.remove(key);
}

Request _request(String method, String path, String token,
    {Map<String, Object?>? body}) {
  return Request(
    method,
    Uri.parse('http://localhost$path'),
    headers: {
      'authorization': 'Bearer $token',
      if (body != null) 'content-type': 'application/json',
    },
    body: body == null ? null : jsonEncode(body),
  );
}
