import 'package:archive7_server/src/authz/policy.dart';
import 'package:test/test.dart';

void main() {
  const policy = ArchivePolicy();
  const resource = ResourceRef(
    tenantId: 'tenant-a',
    organizationId: 'org-a',
    repositoryId: 'repo-a',
    unitId: 'unit-a',
  );

  test('cross-tenant and cross-organization access is denied', () {
    const context = AccessContext(
      tenantId: 'tenant-b',
      userId: 'user-1',
      organizationId: 'org-a',
      roles: {ArchiveRole.admin},
    );
    expect(
        policy.can(context, ArchivePermission.viewArchive, resource: resource),
        isFalse);
  });

  test('explicit deny overrides administrator role and inherited allow', () {
    const context = AccessContext(
      tenantId: 'tenant-a',
      userId: 'user-1',
      organizationId: 'org-a',
      roles: {ArchiveRole.admin},
      acl: [
        AclEntry(
          resourceId: 'org-a',
          subjectType: AclSubjectType.role,
          subjectId: 'admin',
          effect: AclEffect.allow,
          permissions: {ArchivePermission.viewArchive},
        ),
        AclEntry(
          resourceId: 'unit-a',
          subjectType: AclSubjectType.user,
          subjectId: 'user-1',
          effect: AclEffect.deny,
          permissions: {ArchivePermission.viewArchive},
        ),
      ],
    );
    expect(
        policy.can(context, ArchivePermission.viewArchive, resource: resource),
        isFalse);
  });

  test('archivist cannot manage members or restore backups', () {
    const context = AccessContext(
      tenantId: 'tenant-a',
      userId: 'user-1',
      organizationId: 'org-a',
      roles: {ArchiveRole.archivist},
    );
    expect(
        policy.can(context, ArchivePermission.createArchive,
            resource: resource),
        isTrue);
    expect(
        policy.can(context, ArchivePermission.manageMembers,
            resource: resource),
        isFalse);
    expect(
        policy.can(context, ArchivePermission.restoreBackup,
            resource: resource),
        isFalse);
  });

  test('reader can receive an explicit unit-level allow', () {
    const context = AccessContext(
      tenantId: 'tenant-a',
      userId: 'user-1',
      organizationId: 'org-a',
      roles: {ArchiveRole.reader},
      acl: [
        AclEntry(
          resourceId: 'unit-a',
          subjectType: AclSubjectType.user,
          subjectId: 'user-1',
          effect: AclEffect.allow,
          permissions: {ArchivePermission.exportArchive},
        ),
      ],
    );
    expect(
        policy.can(context, ArchivePermission.exportArchive,
            resource: resource),
        isTrue);
  });
}
