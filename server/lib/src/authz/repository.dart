import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:postgres/postgres.dart';
import 'package:uuid/uuid.dart';

import '../auth/token_service.dart';
import '../db/connection.dart';
import 'policy.dart';

class OrganizationUnit {
  const OrganizationUnit({
    required this.id,
    required this.tenantId,
    required this.organizationId,
    required this.repositoryId,
    required this.accessionId,
    required this.archiveNumber,
    required this.title,
    required this.description,
    required this.accessLevel,
    required this.createdAt,
  });

  final String id;
  final String tenantId;
  final String organizationId;
  final String repositoryId;
  final String accessionId;
  final String archiveNumber;
  final String title;
  final String description;
  final String accessLevel;
  final DateTime createdAt;

  ResourceRef get resource => ResourceRef(
        tenantId: tenantId,
        organizationId: organizationId,
        repositoryId: repositoryId,
        unitId: id,
      );
}

class OrganizationObject {
  const OrganizationObject({
    required this.id,
    required this.unitId,
    required this.name,
    required this.mime,
    required this.size,
    required this.sha256,
    required this.accessLevel,
    required this.objectKey,
    required this.wrappedDataKey,
    required this.kmsKeyId,
    required this.segmentsJson,
    required this.createdAt,
  });

  final String id;
  final String unitId;
  final String name;
  final String mime;
  final int size;
  final String sha256;
  final String accessLevel;
  final String? objectKey;
  final List<int>? wrappedDataKey;
  final String? kmsKeyId;
  final String segmentsJson;
  final DateTime createdAt;
}

class OrganizationSearchPage {
  const OrganizationSearchPage({required this.units, required this.nextOffset});

  final List<OrganizationUnit> units;
  final int? nextOffset;
}

class OrganizationAuditEvent {
  const OrganizationAuditEvent({
    required this.sequence,
    required this.actorId,
    required this.action,
    required this.subjectType,
    required this.subjectId,
    required this.payload,
    required this.previousHash,
    required this.eventHash,
    required this.createdAt,
  });

  final int sequence;
  final String actorId;
  final String action;
  final String subjectType;
  final String subjectId;
  final Map<String, dynamic> payload;
  final String previousHash;
  final String eventHash;
  final DateTime createdAt;
}

class OrganizationMember {
  const OrganizationMember({
    required this.identityId,
    required this.issuer,
    required this.subject,
    required this.displayName,
    required this.email,
    required this.role,
    required this.status,
    required this.createdAt,
  });

  final String identityId;
  final String issuer;
  final String subject;
  final String displayName;
  final String? email;
  final String role;
  final String status;
  final DateTime createdAt;
}

class OrganizationRepository {
  OrganizationRepository(this.database);

  final ArchiveDatabaseConnection database;
  static const _uuid = Uuid();

  Future<Result> _execute(
    TxSession session,
    String statement, {
    required List<Object?> parameters,
  }) {
    var index = 0;
    return session.execute(
      statement.replaceAllMapped('?', (_) => '\$${++index}'),
      parameters: parameters,
    );
  }

  Future<Map<String, String>> bootstrap({
    required String tenantName,
    required String organizationName,
    required String issuer,
    required String subject,
    required String displayName,
  }) async {
    final tenantId = _uuid.v4();
    final organizationId = _uuid.v4();
    final repositoryId = _uuid.v4();
    final identityId = _uuid.v4();
    return database.adminTransaction((session) async {
      await _execute(
        session,
        'INSERT INTO tenants(id, name) VALUES(?, ?)',
        parameters: [tenantId, tenantName],
      );
      await _execute(
        session,
        'INSERT INTO organizations(id, tenant_id, name) VALUES(?, ?, ?)',
        parameters: [organizationId, tenantId, organizationName],
      );
      await _execute(
        session,
        "INSERT INTO repositories(id, tenant_id, organization_id, code, name) VALUES(?, ?, ?, 'LOCAL', ?)",
        parameters: [repositoryId, tenantId, organizationId, organizationName],
      );
      await _execute(
        session,
        'INSERT INTO identities(id, tenant_id, issuer, subject, display_name) VALUES(?, ?, ?, ?, ?)',
        parameters: [identityId, tenantId, issuer, subject, displayName],
      );
      await _execute(
        session,
        "INSERT INTO memberships(id, tenant_id, identity_id, organization_id, role) VALUES(?, ?, ?, ?, 'admin')",
        parameters: [_uuid.v4(), tenantId, identityId, organizationId],
      );
      return {
        'tenantId': tenantId,
        'organizationId': organizationId,
        'repositoryId': repositoryId,
        'identityId': identityId,
      };
    });
  }

  Future<AuthenticatedIdentity> resolveIdentity({
    required String tenantId,
    required String issuer,
    required String subject,
    required String displayName,
    String? email,
  }) async {
    return database.withTenant(tenantId, (session) async {
      final existing = await _execute(
        session,
        'SELECT id FROM identities WHERE tenant_id = ? AND issuer = ? AND subject = ?',
        parameters: [tenantId, issuer, subject],
      );
      if (existing.isEmpty) {
        throw StateError('Organization membership required');
      }
      final identityId = existing.first.single.toString();
      await _execute(
        session,
        'UPDATE identities SET display_name = ?, email = ? WHERE id = ?',
        parameters: [displayName, email, identityId],
      );
      final memberships = await _execute(
        session,
        "SELECT organization_id, role FROM memberships WHERE tenant_id = ? AND identity_id = ? AND status = 'active'",
        parameters: [tenantId, identityId],
      );
      if (memberships.isEmpty) {
        throw StateError('Organization membership required');
      }
      return _identity(
          session, tenantId, identityId, issuer, subject, displayName, email);
    });
  }

  Future<AuthenticatedIdentity> _identity(
    TxSession session,
    String tenantId,
    String identityId,
    String issuer,
    String subject,
    String displayName,
    String? email,
  ) async {
    final rows = await _execute(
      session,
      "SELECT organization_id, role FROM memberships WHERE tenant_id = ? AND identity_id = ? AND status = 'active'",
      parameters: [tenantId, identityId],
    );
    if (rows.isEmpty) throw StateError('Organization membership required');
    final organizationId = rows.first.first.toString();
    final roles = rows.map((row) => row.last.toString()).toSet();
    return AuthenticatedIdentity(
      tenantId: tenantId,
      organizationId: organizationId,
      identityId: identityId,
      issuer: issuer,
      subject: subject,
      displayName: displayName,
      email: email,
      roles: roles,
    );
  }

  Future<AccessContext> accessContext(AuthenticatedIdentity identity) =>
      database.withTenant(identity.tenantId, (session) async {
        final rows = await _execute(
          session,
          'SELECT resource_id, subject_type, subject_id, effect, permissions::text FROM acl_entries WHERE organization_id = ?',
          parameters: [identity.organizationId],
        );
        return AccessContext(
          tenantId: identity.tenantId,
          userId: identity.identityId,
          organizationId: identity.organizationId,
          roles: identity.roles
              .map((role) => ArchiveRole.values.byName(role))
              .toSet(),
          acl: rows
              .map((row) => AclEntry(
                    resourceId: row[0].toString(),
                    subjectType:
                        AclSubjectType.values.byName(row[1].toString()),
                    subjectId: row[2].toString(),
                    effect: AclEffect.values.byName(row[3].toString()),
                    permissions: (jsonDecode(row[4].toString()) as List)
                        .map((name) =>
                            ArchivePermission.values.byName(name as String))
                        .toSet(),
                  ))
              .toList(growable: false),
        );
      });

  Future<OrganizationSearchPage> search(
    AccessContext context, {
    required String query,
    int limit = 50,
    int offset = 0,
  }) async {
    if (limit < 1 || limit > 200 || offset < 0) {
      throw const FormatException('Invalid pagination');
    }
    final roles = context.roles.isEmpty ? {ArchiveRole.reader} : context.roles;
    final roleNames = roles.map((role) => role.name).toList(growable: false);
    final rolePlaceholders = roleNames.map((_) => '?').join(',');
    final normalizedQuery = query.trim();
    final queryCondition = normalizedQuery.isEmpty
        ? 'TRUE'
        : "search_vector @@ plainto_tsquery('simple', ?)";
    final accessCondition = roles.contains(ArchiveRole.reader)
        ? "access_level IN ('internal','public')"
        : 'TRUE';
    return database.withTenant(context.tenantId, (session) async {
      await session.execute("SET LOCAL statement_timeout = '800ms'");
      final rows = await _execute(session, '''
        SELECT id, tenant_id, organization_id, repository_id, accession_id,
               archive_number, title, description, access_level, created_at
          FROM archival_units
         WHERE organization_id = ? AND disposed_at IS NULL
           AND ($accessCondition)
           AND NOT EXISTS (
             SELECT 1 FROM acl_entries d
              WHERE d.organization_id = archival_units.organization_id
                AND d.resource_id IN (archival_units.organization_id::text,
                                      archival_units.repository_id::text,
                                      archival_units.id::text)
                AND d.effect = 'deny'
                AND ((d.subject_type = 'user' AND d.subject_id = ?)
                  OR (d.subject_type = 'role' AND d.subject_id IN ($rolePlaceholders)))
                AND d.permissions @> '["viewArchive"]'::jsonb)
           AND ($queryCondition)
         ORDER BY created_at DESC, id DESC
         LIMIT ? OFFSET ?
      ''', parameters: [
        context.organizationId,
        context.userId,
        ...roleNames,
        if (normalizedQuery.isNotEmpty) normalizedQuery,
        limit + 1,
        offset,
      ]);
      final units = <OrganizationUnit>[];
      for (final row in rows) {
        final unit = _unit(row);
        if (_canViewUnit(context, unit)) {
          units.add(unit);
          if (units.length == limit) break;
        }
      }
      final hasMore = rows.length > limit;
      return OrganizationSearchPage(
        units: List.unmodifiable(units),
        nextOffset: hasMore ? offset + units.length : null,
      );
    });
  }

  Future<OrganizationUnit?> unit(
    AccessContext context,
    String unitId,
  ) async {
    final result = await database.withTenant(context.tenantId, (session) async {
      final rows = await _execute(
        session,
        'SELECT id, tenant_id, organization_id, repository_id, accession_id, archive_number, title, description, access_level, created_at FROM archival_units WHERE organization_id = ? AND id = ? AND disposed_at IS NULL',
        parameters: [context.organizationId, unitId],
      );
      return rows.isEmpty ? null : _unit(rows.first);
    });
    if (result == null || !_canViewUnit(context, result)) return null;
    return result;
  }

  bool _canViewUnit(AccessContext context, OrganizationUnit unit) {
    if (!const ArchivePolicy()
        .can(context, ArchivePermission.viewArchive, resource: unit.resource)) {
      return false;
    }
    final restrictedReader = context.roles.contains(ArchiveRole.reader) &&
        !context.roles.any((role) =>
            role == ArchiveRole.admin || role == ArchiveRole.archivist);
    if (unit.accessLevel != 'confidential' || !restrictedReader) return true;
    return context.acl.any((entry) =>
        entry.effect == AclEffect.allow &&
        entry.permissions.contains(ArchivePermission.viewArchive) &&
        unit.resource.chain.contains(entry.resourceId) &&
        (entry.subjectType == AclSubjectType.user
            ? entry.subjectId == context.userId
            : context.roles.any((role) => role.name == entry.subjectId)));
  }

  Future<OrganizationUnit> createUnit(
    AccessContext context, {
    required String repositoryId,
    required String accessionId,
    required String archiveNumber,
    required String title,
    String description = '',
    String accessLevel = 'internal',
  }) async {
    if (!const ArchivePolicy().can(context, ArchivePermission.createArchive,
        resource: ResourceRef(
          tenantId: context.tenantId,
          organizationId: context.organizationId,
          repositoryId: repositoryId,
        ))) {
      throw StateError('Archive creation denied');
    }
    final id = _uuid.v4();
    return database.withTenant(context.tenantId, (session) async {
      await _execute(session, '''
        INSERT INTO archival_units(
          id, tenant_id, organization_id, repository_id, accession_id,
          archive_number, title, description, access_level
        ) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?)
      ''', parameters: [
        id,
        context.tenantId,
        context.organizationId,
        repositoryId,
        accessionId,
        archiveNumber,
        title,
        description,
        accessLevel,
      ]);
      final rows = await _execute(
        session,
        'SELECT id, tenant_id, organization_id, repository_id, accession_id, archive_number, title, description, access_level, created_at FROM archival_units WHERE id = ?',
        parameters: [id],
      );
      return _unit(rows.single);
    });
  }

  Future<OrganizationObject> createObject(
    AccessContext context, {
    required String unitId,
    required String name,
    required String mime,
    required int size,
    required String sha256,
    required String objectKey,
    required List<int> wrappedDataKey,
    required String kmsKeyId,
    required String segmentsJson,
  }) async {
    final parent = await unit(context, unitId);
    if (parent == null ||
        !const ArchivePolicy().can(context, ArchivePermission.createArchive,
            resource: parent.resource)) {
      throw StateError('Object creation denied');
    }
    final id = _uuid.v4();
    await database.withTenant(context.tenantId, (session) async {
      await _execute(session, '''
        INSERT INTO content_objects(
          id, tenant_id, organization_id, unit_id, name, mime, size, sha256,
          object_key, wrapped_data_key, kms_key_id, segments_json
        ) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      ''', parameters: [
        id,
        context.tenantId,
        context.organizationId,
        unitId,
        name,
        mime,
        size,
        sha256,
        objectKey,
        TypedValue(Type.byteArray, wrappedDataKey),
        kmsKeyId,
        segmentsJson,
      ]);
    });
    return (await object(context, id))!;
  }

  Future<OrganizationObject?> object(
      AccessContext context, String objectId) async {
    final result = await database.withTenant(context.tenantId, (session) async {
      final rows = await _execute(session, '''
        SELECT o.id, o.unit_id, o.name, o.mime, o.size, o.sha256,
               o.access_level, o.object_key, o.wrapped_data_key, o.kms_key_id,
               o.segments_json, o.created_at
          FROM content_objects o
          JOIN archival_units u ON u.id = o.unit_id
         WHERE o.organization_id = ? AND o.id = ?
      ''', parameters: [context.organizationId, objectId]);
      return rows.isEmpty ? null : _object(rows.single);
    });
    if (result == null) return null;
    final loadedUnit = await unit(context, result.unitId);
    if (loadedUnit == null ||
        !const ArchivePolicy().can(context, ArchivePermission.viewArchive,
            resource: loadedUnit.resource)) {
      return null;
    }
    return result;
  }

  Future<List<OrganizationAuditEvent>> auditEvents(
    AccessContext context, {
    int limit = 100,
    int offset = 0,
  }) async {
    if (!const ArchivePolicy().can(context, ArchivePermission.readAudit,
        resource: ResourceRef(
          tenantId: context.tenantId,
          organizationId: context.organizationId,
        ))) {
      throw StateError('Audit access denied');
    }
    if (limit < 1 || limit > 500 || offset < 0) {
      throw const FormatException('Invalid pagination');
    }
    return database.withTenant(context.tenantId, (session) async {
      final rows = await _execute(
        session,
        '''SELECT sequence, actor_id, action, subject_type, subject_id,
                  payload::text, previous_hash, event_hash, created_at
             FROM audit_events WHERE organization_id = ?
            ORDER BY sequence DESC LIMIT ? OFFSET ?''',
        parameters: [context.organizationId, limit, offset],
      );
      return rows
          .map((row) => OrganizationAuditEvent(
                sequence: row[0] as int,
                actorId: row[1].toString(),
                action: row[2].toString(),
                subjectType: row[3].toString(),
                subjectId: row[4].toString(),
                payload: jsonDecode(row[5].toString()) as Map<String, dynamic>,
                previousHash: row[6].toString(),
                eventHash: row[7].toString(),
                createdAt: DateTime.parse(row[8].toString()).toUtc(),
              ))
          .toList(growable: false);
    });
  }

  Future<List<OrganizationMember>> members(AccessContext context) async {
    if (!const ArchivePolicy().can(context, ArchivePermission.manageMembers,
        resource: ResourceRef(
          tenantId: context.tenantId,
          organizationId: context.organizationId,
        ))) {
      throw StateError('Member management denied');
    }
    return database.withTenant(context.tenantId, (session) async {
      final rows = await _execute(
        session,
        '''SELECT i.id, i.issuer, i.subject, i.display_name, i.email,
                  m.role, m.status, m.created_at
             FROM memberships m
             JOIN identities i ON i.id = m.identity_id
            WHERE m.tenant_id = ? AND m.organization_id = ?
            ORDER BY i.display_name, i.id''',
        parameters: [context.tenantId, context.organizationId],
      );
      return rows
          .map((row) => OrganizationMember(
                identityId: row[0].toString(),
                issuer: row[1].toString(),
                subject: row[2].toString(),
                displayName: row[3].toString(),
                email: row[4]?.toString(),
                role: row[5].toString(),
                status: row[6].toString(),
                createdAt: DateTime.parse(row[7].toString()).toUtc(),
              ))
          .toList(growable: false);
    });
  }

  Future<void> assignMember(
    AccessContext context, {
    required String issuer,
    required String subject,
    required String displayName,
    String? email,
    required String role,
  }) async {
    if (!const ArchivePolicy().can(context, ArchivePermission.manageMembers,
        resource: ResourceRef(
          tenantId: context.tenantId,
          organizationId: context.organizationId,
        ))) {
      throw StateError('Member management denied');
    }
    if (!const {'admin', 'archivist', 'reader'}.contains(role)) {
      throw const FormatException('Invalid role');
    }
    await database.withTenant(context.tenantId, (session) async {
      final existing = await _execute(
        session,
        'SELECT id FROM identities WHERE tenant_id = ? AND issuer = ? AND subject = ?',
        parameters: [context.tenantId, issuer, subject],
      );
      final identityId =
          existing.isEmpty ? _uuid.v4() : existing.first.single.toString();
      if (existing.isEmpty) {
        await _execute(
          session,
          'INSERT INTO identities(id, tenant_id, issuer, subject, display_name, email) VALUES(?, ?, ?, ?, ?, ?)',
          parameters: [
            identityId,
            context.tenantId,
            issuer,
            subject,
            displayName,
            email
          ],
        );
      } else {
        await _execute(
          session,
          'UPDATE identities SET display_name = ?, email = ? WHERE id = ?',
          parameters: [displayName, email, identityId],
        );
      }
      await _execute(
        session,
        '''INSERT INTO memberships(
             id, tenant_id, identity_id, organization_id, role, status
           ) VALUES(?, ?, ?, ?, ?, 'active')
           ON CONFLICT (tenant_id, identity_id, organization_id)
           DO UPDATE SET role = EXCLUDED.role, status = 'active' ''',
        parameters: [
          _uuid.v4(),
          context.tenantId,
          identityId,
          context.organizationId,
          role
        ],
      );
    });
  }

  Future<List<AclEntry>> aclEntries(AccessContext context) async {
    if (!const ArchivePolicy().can(context, ArchivePermission.manageAcl,
        resource: ResourceRef(
          tenantId: context.tenantId,
          organizationId: context.organizationId,
        ))) {
      throw StateError('ACL management denied');
    }
    return database.withTenant(context.tenantId, (session) async {
      final rows = await _execute(
        session,
        '''SELECT resource_id, subject_type, subject_id, effect, permissions::text
             FROM acl_entries WHERE organization_id = ? ORDER BY created_at''',
        parameters: [context.organizationId],
      );
      return rows.map(_acl).toList(growable: false);
    });
  }

  Future<void> setAcl(
    AccessContext context, {
    required String resourceId,
    required String subjectType,
    required String subjectId,
    required String effect,
    required Set<ArchivePermission> permissions,
  }) async {
    if (!const ArchivePolicy().can(context, ArchivePermission.manageAcl,
        resource: ResourceRef(
          tenantId: context.tenantId,
          organizationId: context.organizationId,
          repositoryId: resourceId,
        ))) {
      throw StateError('ACL management denied');
    }
    if (!AclSubjectType.values.any((type) => type.name == subjectType) ||
        !AclEffect.values.any((value) => value.name == effect) ||
        subjectId.isEmpty ||
        permissions.isEmpty) {
      throw const FormatException('Invalid ACL entry');
    }
    await _validateAclResource(context, resourceId);
    await database.withTenant(context.tenantId, (session) async {
      await _execute(
        session,
        '''DELETE FROM acl_entries
            WHERE organization_id = ? AND resource_id = ?
              AND subject_type = ? AND subject_id = ?''',
        parameters: [
          context.organizationId,
          resourceId,
          subjectType,
          subjectId
        ],
      );
      await _execute(
        session,
        '''INSERT INTO acl_entries(
             id, tenant_id, organization_id, resource_id, subject_type,
             subject_id, effect, permissions
           ) VALUES(?, ?, ?, ?, ?, ?, ?, ?::jsonb)''',
        parameters: [
          _uuid.v4(),
          context.tenantId,
          context.organizationId,
          resourceId,
          subjectType,
          subjectId,
          effect,
          jsonEncode(permissions.map((permission) => permission.name).toList()),
        ],
      );
    });
  }

  Future<void> _validateAclResource(
      AccessContext context, String resourceId) async {
    final organization =
        await database.withTenant(context.tenantId, (session) async {
      final rows = await _execute(
        session,
        '''SELECT
             (SELECT count(*) FROM organizations WHERE id = ? AND tenant_id = ?),
             (SELECT count(*) FROM repositories WHERE id = ? AND organization_id = ?),
             (SELECT count(*) FROM archival_units WHERE id = ? AND organization_id = ?)''',
        parameters: [
          resourceId,
          context.tenantId,
          resourceId,
          context.organizationId,
          resourceId,
          context.organizationId
        ],
      );
      return rows.single;
    });
    if (organization.fold<int>(0, (sum, value) => sum + (value as int)) == 0) {
      throw const FormatException(
          'ACL resource does not exist in this organization');
    }
  }

  AclEntry _acl(ResultRow row) => AclEntry(
        resourceId: row[0].toString(),
        subjectType: AclSubjectType.values.byName(row[1].toString()),
        subjectId: row[2].toString(),
        effect: AclEffect.values.byName(row[3].toString()),
        permissions: (jsonDecode(row[4].toString()) as List)
            .map((name) => ArchivePermission.values.byName(name as String))
            .toSet(),
      );

  Future<void> appendAudit(
    AccessContext context, {
    required String action,
    required String subjectType,
    required String subjectId,
    Map<String, Object?> payload = const {},
  }) =>
      database.withTenant(context.tenantId, (session) async {
        await session.execute('SELECT pg_advisory_xact_lock(hashtext(\$1))',
            parameters: [context.organizationId]);
        final last = await _execute(
          session,
          'SELECT sequence, event_hash FROM audit_events WHERE organization_id = ? ORDER BY sequence DESC LIMIT 1',
          parameters: [context.organizationId],
        );
        final sequence = last.isEmpty ? 1 : (last.first.first as int) + 1;
        final previousHash = last.isEmpty
            ? List<String>.filled(64, '0').join()
            : last.first.last.toString();
        final createdAt = DateTime.now().toUtc();
        final eventId = _uuid.v4();
        final material = jsonEncode({
          'id': eventId,
          'sequence': sequence,
          'actorId': context.userId,
          'action': action,
          'subjectType': subjectType,
          'subjectId': subjectId,
          'payload': payload,
          'previousHash': previousHash,
          'createdAt': createdAt.toIso8601String(),
        });
        final eventHash = sha256.convert(utf8.encode(material)).toString();
        await _execute(session, '''
          INSERT INTO audit_events(
            id, tenant_id, organization_id, sequence, actor_id, action,
            subject_type, subject_id, payload, previous_hash, event_hash, created_at
          ) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ''', parameters: [
          eventId,
          context.tenantId,
          context.organizationId,
          sequence,
          context.userId,
          action,
          subjectType,
          subjectId,
          jsonEncode(payload),
          previousHash,
          eventHash,
          createdAt,
        ]);
      });

  OrganizationObject _object(ResultRow row) => OrganizationObject(
        id: row[0].toString(),
        unitId: row[1].toString(),
        name: row[2].toString(),
        mime: row[3].toString(),
        size: row[4] as int,
        sha256: row[5].toString(),
        accessLevel: row[6].toString(),
        objectKey: row[7]?.toString(),
        wrappedDataKey: row[8] == null
            ? null
            : Uint8List.fromList((row[8] as List).cast<int>()),
        kmsKeyId: row[9]?.toString(),
        segmentsJson:
            row[10] is String ? row[10].toString() : jsonEncode(row[10]),
        createdAt: DateTime.parse(row[11].toString()).toUtc(),
      );

  OrganizationUnit _unit(ResultRow row) => OrganizationUnit(
        id: row[0].toString(),
        tenantId: row[1].toString(),
        organizationId: row[2].toString(),
        repositoryId: row[3].toString(),
        accessionId: row[4].toString(),
        archiveNumber: row[5].toString(),
        title: row[6].toString(),
        description: row[7].toString(),
        accessLevel: row[8].toString(),
        createdAt: DateTime.parse(row[9].toString()).toUtc(),
      );
}
