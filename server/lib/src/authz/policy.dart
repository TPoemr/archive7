enum ArchivePermission {
  viewArchive,
  createArchive,
  updateMetadata,
  manageMembers,
  manageAcl,
  readAudit,
  exportArchive,
  deleteObject,
  restoreBackup,
}

enum ArchiveRole { admin, archivist, reader }

enum AclEffect { allow, deny }

enum AclSubjectType { user, role }

class ResourceRef {
  const ResourceRef({
    required this.tenantId,
    required this.organizationId,
    this.repositoryId,
    this.unitId,
  });

  final String tenantId;
  final String organizationId;
  final String? repositoryId;
  final String? unitId;

  List<String> get chain => [
        organizationId,
        if (repositoryId != null) repositoryId!,
        if (unitId != null) unitId!,
      ];
}

class AccessContext {
  const AccessContext({
    required this.tenantId,
    required this.userId,
    required this.organizationId,
    this.roles = const {},
    this.acl = const [],
  });

  final String tenantId;
  final String userId;
  final String organizationId;
  final Set<ArchiveRole> roles;
  final List<AclEntry> acl;
}

class AclEntry {
  const AclEntry({
    required this.resourceId,
    required this.subjectType,
    required this.subjectId,
    required this.effect,
    required this.permissions,
  });

  final String resourceId;
  final AclSubjectType subjectType;
  final String subjectId;
  final AclEffect effect;
  final Set<ArchivePermission> permissions;
}

class ArchivePolicy {
  const ArchivePolicy();

  bool can(
    AccessContext context,
    ArchivePermission permission, {
    required ResourceRef resource,
  }) {
    if (context.tenantId != resource.tenantId ||
        context.organizationId != resource.organizationId) {
      return false;
    }
    final roleAllowed =
        context.roles.any((role) => _roleAllows(role, permission));
    var allowed = roleAllowed;
    for (final entry in context.acl) {
      if (!resource.chain.contains(entry.resourceId)) continue;
      final applies = entry.subjectType == AclSubjectType.user
          ? entry.subjectId == context.userId
          : context.roles.any((role) => role.name == entry.subjectId);
      if (!applies || !entry.permissions.contains(permission)) continue;
      if (entry.effect == AclEffect.deny) return false;
      allowed = true;
    }
    return allowed;
  }

  bool _roleAllows(ArchiveRole role, ArchivePermission permission) =>
      switch (role) {
        ArchiveRole.admin => true,
        ArchiveRole.archivist => switch (permission) {
            ArchivePermission.manageMembers ||
            ArchivePermission.manageAcl ||
            ArchivePermission.restoreBackup =>
              false,
            _ => true,
          },
        ArchiveRole.reader => switch (permission) {
            ArchivePermission.viewArchive ||
            ArchivePermission.readAudit =>
              true,
            _ => false,
          },
      };
}
