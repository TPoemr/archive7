import 'archive_database.dart';
import 'archive_governance_service.dart';
import 'archive_maintenance_service.dart';
import 'archive_models.dart';

class ArchiveComplianceService {
  ArchiveComplianceService({
    required this.database,
    required this.governance,
    required this.maintenance,
  });

  final ArchiveDatabase database;
  final ArchiveGovernanceService governance;
  final ArchiveMaintenanceService maintenance;

  Future<Map<String, Object?>> build({DateTime? asOf}) async {
    final events = database.auditAll();
    final organization = database.organization;
    final observedAt = DateTime.now().toUtc();
    final snapshotAsOf = (asOf ?? observedAt).toUtc();
    final policies = governance.policies();
    final assignments = database.allRetentionAssignments(includeDisposed: true);
    final holds = database.allLegalHolds();
    final dispositions = governance.dispositionRequests(includeExecuted: true);
    final maintenanceStatus = await maintenance.status();
    final replicas = database.replicas();
    final dipRequests = database.dipAccessRequests(includeClosed: true);
    final packages = database.interoperabilityPackages();
    final certificateChecks = <String, bool>{};
    for (final request in dispositions) {
      if (request.certificatePath != null) {
        certificateChecks[request.id] =
            await governance.verifyCertificate(request.id);
      }
    }
    final actionCounts = <String, int>{};
    final actorCounts = <String, int>{};
    for (final event in events) {
      actionCounts[event.action] = (actionCounts[event.action] ?? 0) + 1;
      actorCounts[event.actor] = (actorCounts[event.actor] ?? 0) + 1;
    }
    final dispositionCounts = <String, int>{};
    for (final request in dispositions) {
      dispositionCounts[request.status.name] =
          (dispositionCounts[request.status.name] ?? 0) + 1;
    }
    final dipCounts = <String, int>{};
    for (final request in dipRequests) {
      dipCounts[request.status.name] =
          (dipCounts[request.status.name] ?? 0) + 1;
    }
    return {
      'schemaVersion': '1',
      'generatedAt': observedAt.toIso8601String(),
      'snapshotAsOf': snapshotAsOf.toIso8601String(),
      'evidenceModel': 'live-observation-not-historical-reconstruction',
      'organization': {'id': organization.id, 'name': organization.name},
      'audit': {
        'chainValid': database.verifyAuditChain(),
        'chainHead': events.isEmpty ? null : events.last.eventHash,
        'chainLength': events.length,
        'eventCount': events.length,
        'actionCounts': actionCounts,
        'actorCounts': actorCounts,
      },
      'archival': {
        'unitCount': database.countUnits(includeDisposed: true),
        'activeUnitCount': database.countUnits(),
        'accessionCount': database.accessionsFor(organization.id).length,
        'disposedUnitCount':
            database.countUnits(includeDisposed: true) - database.countUnits(),
      },
      'governance': {
        ...governance.report().toJson(),
        'generatedAt': observedAt.toIso8601String(),
        'dispositionCounts': dispositionCounts,
      },
      'retentionProof': {
        'policies': [
          for (final policy in policies)
            {
              'id': policy.id,
              'code': policy.code,
              'name': policy.name,
              'trigger': policy.trigger.name,
              'years': policy.years,
              'permanent': policy.permanent,
            },
        ],
        'assignments': [
          for (final assignment in assignments)
            {
              'unitId': assignment.unitId,
              'policyId': assignment.policyId,
              'triggerDate': assignment.triggerDate?.toUtc().toIso8601String(),
              'dueAt': assignment.dueAt?.toUtc().toIso8601String(),
              'status': assignment.status.name,
              'assignedBy': assignment.assignedBy,
              'assignedAt': assignment.assignedAt.toUtc().toIso8601String(),
            },
        ],
        'holds': [
          for (final hold in holds)
            {
              'id': hold.id,
              'unitId': hold.unitId,
              'reason': hold.reason,
              'createdBy': hold.createdBy,
              'createdAt': hold.createdAt.toUtc().toIso8601String(),
              'releasedBy': hold.releasedBy,
              'releasedAt': hold.releasedAt?.toUtc().toIso8601String(),
              'releaseReason': hold.releaseReason,
              'active': hold.active,
            },
        ],
        'dispositions': [
          for (final request in dispositions)
            {
              'id': request.id,
              'unitId': request.unitId,
              'status': request.status.name,
              'requestedBy': request.requestedBy,
              'requestedAt': request.requestedAt.toUtc().toIso8601String(),
              'approvedBy': [request.approval1By, request.approval2By],
              'executedBy': request.executedBy,
              'executedAt': request.executedAt?.toUtc().toIso8601String(),
              'certificatePath': request.certificatePath,
              'certificateSha256': request.certificateSha256,
              'certificateValid': certificateChecks[request.id],
            },
        ],
      },
      'preservation': {
        'fixityIntervalDays': maintenanceStatus.intervalDays,
        'nextFixityAt': maintenanceStatus.nextDueAt?.toUtc().toIso8601String(),
        'lastFixity': maintenanceStatus.lastRun == null
            ? null
            : {
                'id': maintenanceStatus.lastRun!.id,
                'status': maintenanceStatus.lastRun!.status.name,
                'checked': maintenanceStatus.lastRun!.checked,
                'damaged': maintenanceStatus.lastRun!.damaged,
                'repaired': maintenanceStatus.lastRun!.repaired,
                'failed': maintenanceStatus.lastRun!.failed,
              },
        'replicaCount': replicas.length,
        'enabledReplicaCount': replicas.where((item) => item.enabled).length,
        'replicas': [
          for (final replica in replicas)
            {
              'id': replica.id,
              'name': replica.name,
              'rootPath': replica.rootPath,
              'enabled': replica.enabled,
            },
        ],
      },
      'content': {
        'indexedObjectCount':
            database.indexedContentCount(accessLevels: AccessLevel.values),
      },
      'dipAccess': {
        'requestCount': dipRequests.length,
        'statusCounts': dipCounts,
      },
      'interoperability': {
        'packageCount': packages.length,
        'packages': [
          for (final package in packages)
            {
              'id': package.id,
              'type': package.packageType.name,
              'direction': package.direction.name,
              'status': package.status.name,
              'manifestSha256': package.manifestSha256,
              'createdAt': package.createdAt.toUtc().toIso8601String(),
            },
        ],
      },
      'attestation': {
        'operatorModel': 'local-attribution-not-authenticated-identity',
        'dispositionModel':
            'logical-sealing-plus-governed-physical-purge-with-recovery-window',
        'standardsProfile':
            'EAD2002-METS-1.12.1-PREMIS-v2.0-XSD-BagIt-0.97-when-xmllint-available',
        'legalCertification': false,
      },
    };
  }
}
