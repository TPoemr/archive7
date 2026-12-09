import 'dart:io';

import 'package:archive7_server/src/auth/oidc_login_store.dart';
import 'package:archive7_server/src/auth/session_service.dart';
import 'package:archive7_server/src/auth/token_service.dart';
import 'package:archive7_server/src/authz/policy.dart';
import 'package:archive7_server/src/authz/repository.dart';
import 'package:archive7_server/src/db/connection.dart';
import 'package:postgres/postgres.dart';
import 'package:test/test.dart';
import 'package:uuid/uuid.dart';

void main() {
  final enabled = Platform.environment['A7_TEST_POSTGRES'] == 'true';
  group('PostgreSQL tenant isolation', () {
    late ArchiveDatabaseConnection database;
    late OrganizationRepository repository;
    late Map<String, String> tenantA;
    late Map<String, String> tenantB;
    late AuthenticatedIdentity adminA;
    late AuthenticatedIdentity adminB;
    late AccessContext contextA;
    late AccessContext contextB;
    late SessionService sessions;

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
      tenantA = await repository.bootstrap(
        tenantName: 'Tenant A $suffix',
        organizationName: 'Organization A $suffix',
        issuer: 'local',
        subject: 'admin-a',
        displayName: 'Admin A',
      );
      tenantB = await repository.bootstrap(
        tenantName: 'Tenant B $suffix',
        organizationName: 'Organization B $suffix',
        issuer: 'local',
        subject: 'admin-b',
        displayName: 'Admin B',
      );
      adminA = await repository.resolveIdentity(
        tenantId: tenantA['tenantId']!,
        issuer: 'local',
        subject: 'admin-a',
        displayName: 'Admin A',
      );
      adminB = await repository.resolveIdentity(
        tenantId: tenantB['tenantId']!,
        issuer: 'local',
        subject: 'admin-b',
        displayName: 'Admin B',
      );
      contextA = await repository.accessContext(adminA);
      contextB = await repository.accessContext(adminB);
      sessions = SessionService(
        database,
        AccessTokenService(
          signingSecret: 'integration-test-signing-secret-32-bytes',
          issuer: 'archive7',
          audience: 'archive7-desktop',
        ),
      );
    });

    tearDownAll(() async => database.close());

    test('tenant-scoped search and direct SQL cannot cross tenant boundaries',
        () async {
      final unitA = await repository.createUnit(
        contextA,
        repositoryId: tenantA['repositoryId']!,
        accessionId: 'accession-a',
        archiveNumber: 'A-001',
        title: 'Tenant A contract',
      );
      await repository.createUnit(
        contextB,
        repositoryId: tenantB['repositoryId']!,
        accessionId: 'accession-b',
        archiveNumber: 'B-001',
        title: 'Tenant B contract',
      );
      final searchA =
          await repository.search(contextA, query: 'contract', limit: 20);
      expect(searchA.units.map((unit) => unit.id), [unitA.id]);
      final crossTenant =
          await database.withTenant(tenantA['tenantId']!, (session) async {
        final rows = await session.execute(
          'SELECT count(*) FROM archival_units WHERE organization_id = \$1',
          parameters: [tenantB['organizationId']],
        );
        return rows.single.single as int;
      });
      expect(crossTenant, 0);
      await expectLater(
        database.withTenant(tenantA['tenantId']!, (session) async {
          await session.execute('''
          INSERT INTO archival_units(
            id, tenant_id, organization_id, repository_id, accession_id,
            archive_number, title, description, access_level
          ) VALUES(\$1, \$2, \$3, \$4, \$5, \$6, \$7, \$8, \$9)
        ''', parameters: [
            const Uuid().v4(),
            tenantA['tenantId'],
            tenantB['organizationId'],
            tenantB['repositoryId'],
            'accession-b',
            'B-002',
            'cross tenant insert',
            '',
            'internal',
          ]);
        }),
        throwsA(anything),
      );
    });

    test('deny ACL wins and reader cannot see confidential units', () async {
      final confidential = await repository.createUnit(
        contextA,
        repositoryId: tenantA['repositoryId']!,
        accessionId: 'accession-a',
        archiveNumber: 'A-002',
        title: 'Confidential personnel file',
        accessLevel: 'confidential',
      );
      final reader = AccessContext(
        tenantId: contextA.tenantId,
        userId: 'reader-user',
        organizationId: contextA.organizationId,
        roles: const {ArchiveRole.reader},
      );
      expect(
          (await repository.search(reader, query: 'personnel')).units, isEmpty);
      expect(await repository.unit(reader, confidential.id), isNull);
      final allowedReader = AccessContext(
        tenantId: contextA.tenantId,
        userId: 'reader-user',
        organizationId: contextA.organizationId,
        roles: const {ArchiveRole.reader},
        acl: [
          AclEntry(
            resourceId: confidential.id,
            subjectType: AclSubjectType.user,
            subjectId: 'reader-user',
            effect: AclEffect.allow,
            permissions: const {ArchivePermission.viewArchive},
          ),
        ],
      );
      expect(await repository.unit(allowedReader, confidential.id), isNotNull);
      await database.withTenant(tenantA['tenantId']!, (session) async {
        await session.execute('''
        INSERT INTO acl_entries(
          id, tenant_id, organization_id, resource_id, subject_type,
          subject_id, effect, permissions
        ) VALUES(\$1, \$2, \$3, \$4, 'user', \$5, 'deny', '["viewArchive"]')
      ''', parameters: [
          const Uuid().v4(),
          tenantA['tenantId'],
          tenantA['organizationId'],
          confidential.id,
          adminA.identityId,
        ]);
      });
      final denied = await repository.accessContext(adminA);
      expect(await repository.unit(denied, confidential.id), isNull);
    });

    test('repository foreign keys prevent cross-organization attachment',
        () async {
      final organizationId = const Uuid().v4();
      final repositoryId = const Uuid().v4();
      await database.adminTransaction((session) async {
        await session.execute(
          'INSERT INTO organizations(id, tenant_id, name) VALUES(\$1, \$2, \$3)',
          parameters: [
            organizationId,
            tenantA['tenantId'],
            'Other organization'
          ],
        );
        await session.execute('''
          INSERT INTO repositories(id, tenant_id, organization_id, code, name)
          VALUES(\$1, \$2, \$3, 'OTHER', 'Other repository')
        ''', parameters: [repositoryId, tenantA['tenantId'], organizationId]);
      });
      try {
        await expectLater(
          repository.createUnit(
            contextA,
            repositoryId: repositoryId,
            accessionId: 'cross-org',
            archiveNumber: 'CROSS-ORG',
            title: 'Cross organization attachment',
          ),
          throwsA(anything),
        );
      } finally {
        await database.adminTransaction((session) async {
          await session.execute('DELETE FROM repositories WHERE id = \$1',
              parameters: [repositoryId]);
          await session.execute('DELETE FROM organizations WHERE id = \$1',
              parameters: [organizationId]);
        });
      }
    });

    test('SSO identities require an existing organization membership',
        () async {
      await expectLater(
        repository.resolveIdentity(
          tenantId: tenantA['tenantId']!,
          issuer: 'oidc:issuer',
          subject: 'uninvited-user',
          displayName: 'Uninvited User',
        ),
        throwsA(anything),
      );
      await repository.assignMember(
        contextA,
        issuer: 'oidc:issuer',
        subject: 'invited-user',
        displayName: 'Invited User',
        role: 'reader',
      );
      final identity = await repository.resolveIdentity(
        tenantId: tenantA['tenantId']!,
        issuer: 'oidc:issuer',
        subject: 'invited-user',
        displayName: 'Invited User',
      );
      expect(identity.roles, {'reader'});
    });

    test('OIDC state is single-use and expires server-side', () async {
      final store = OidcLoginStore(database);
      await store.save(
        state: 'single-use-state',
        nonce: 'nonce',
        codeVerifier: 'verifier',
        tenantId: tenantA['tenantId']!,
        expiresAt: DateTime.now().toUtc().add(const Duration(minutes: 5)),
      );
      final pending = await store.consume('single-use-state');
      expect(pending?.nonce, 'nonce');
      expect(pending?.codeVerifier, 'verifier');
      expect(pending?.tenantId, tenantA['tenantId']);
      expect(await store.consume('single-use-state'), isNull);
      await store.save(
        state: 'expired-state',
        nonce: 'nonce',
        codeVerifier: 'verifier',
        tenantId: tenantA['tenantId']!,
        expiresAt: DateTime.now().toUtc().subtract(const Duration(seconds: 1)),
      );
      expect(await store.consume('expired-state'), isNull);
    });

    test('wrapped data keys round-trip as bytea without text coercion',
        () async {
      final unit = await repository.createUnit(
        contextA,
        repositoryId: tenantA['repositoryId']!,
        accessionId: 'bytea-accession',
        archiveNumber: 'A-003',
        title: 'Bytea key verification',
      );
      final wrapped = List<int>.generate(60, (i) => (i * 37) % 256);
      final stored = await repository.createObject(
        contextA,
        unitId: unit.id,
        name: 'key.bin',
        mime: 'application/octet-stream',
        size: 1,
        sha256: '0' * 64,
        objectKey: 'tenants/${contextA.tenantId}/objects/object-1/segments',
        wrappedDataKey: wrapped,
        kmsKeyId: 'key-1',
        segmentsJson: '{}',
      );
      expect(stored.wrappedDataKey, wrapped);
    });

    test('refresh rotation detects replay and logout revokes access', () async {
      final issued = await sessions.create(adminA);
      final validated = await sessions.validateAccessToken(issued.accessToken);
      expect(validated?.identityId, adminA.identityId);
      expect(validated?.sessionId, issued.identity.sessionId);

      final rotated = await sessions.refresh(
        tenantId: adminA.tenantId,
        refreshToken: issued.refreshToken,
      );
      expect(rotated, isNotNull);
      expect(rotated!.refreshToken, isNot(issued.refreshToken));
      expect(await sessions.validateAccessToken(issued.accessToken), isNull);

      final replay = await sessions.refresh(
        tenantId: adminA.tenantId,
        refreshToken: issued.refreshToken,
      );
      expect(replay, isNull);
      expect(
          await sessions.refresh(
            tenantId: adminA.tenantId,
            refreshToken: rotated.refreshToken,
          ),
          isNull);

      final second = await sessions.create(adminA);
      await sessions.logout(
        tenantId: adminA.tenantId,
        sessionId: second.identity.sessionId!,
      );
      expect(await sessions.validateAccessToken(second.accessToken), isNull);
    });
  },
      skip: !enabled
          ? 'Set A7_TEST_POSTGRES=true to run integration tests'
          : false);
}
