import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'archive_database.dart';
import 'archive_models.dart';
import 'archive_support.dart';

class ArchiveGovernanceService {
  ArchiveGovernanceService({
    required this.root,
    required this.database,
    required this.actor,
  });

  final Directory root;
  final ArchiveDatabase database;
  final String Function() actor;

  List<ArchiveOperator> operators() => database.operators();

  ArchiveOperator currentOperator() {
    final id = database.getSetting('governance.currentOperatorId');
    final all = database.operators().where((item) => item.active).toList();
    if (id != null) {
      final matches = all.where((item) => item.id == id);
      if (matches.isNotEmpty) return matches.single;
    }
    if (all.isEmpty) {
      throw StateError('No active governance operator is configured');
    }
    return all.first;
  }

  Future<void> ensureDefaultOperators() async {
    database.ensureOperator('管理员', ArchiveRole.admin);
    database.ensureOperator('档案员', ArchiveRole.archivist);
    if (database.getSetting('governance.currentOperatorId') == null) {
      final admin = database
          .operators()
          .where((item) => item.role == ArchiveRole.admin && item.active)
          .first;
      database.setSetting('governance.currentOperatorId', admin.id);
    }
  }

  Future<ArchiveOperator> createOperator(String name, ArchiveRole role) async {
    final normalized = name.trim();
    if (normalized.isEmpty) {
      throw const FormatException('Operator name is required');
    }
    final operator = database.ensureOperator(normalized, role);
    database.appendAudit(
      actor: actor(),
      action: 'governance.operator_create',
      subjectType: 'operator',
      subjectId: operator.id,
      payload: {
        'name': normalized,
        'role': role.name,
        'attestation': 'local-only',
      },
    );
    return operator;
  }

  Future<void> setOperatorActive(String id, bool active) async {
    final previousActor = currentOperator().name;
    final wasCurrent =
        database.getSetting('governance.currentOperatorId') == id;
    database.setOperatorActive(id, active);
    if (wasCurrent && !active) {
      final fallback = database
          .operators()
          .where((item) => item.active && item.id != id)
          .firstOrNull;
      if (fallback != null) {
        database.setSetting('governance.currentOperatorId', fallback.id);
      }
    }
    database.appendAudit(
      actor: previousActor,
      action: 'governance.operator_toggle',
      subjectType: 'operator',
      subjectId: id,
      payload: {'active': active},
    );
  }

  Future<void> setCurrentOperator(String id) async {
    final operator =
        database.operators().where((item) => item.id == id).firstOrNull;
    if (operator == null || !operator.active) {
      throw const FormatException('Operator is not active');
    }
    final previousActor = currentOperator().name;
    database.setSetting('governance.currentOperatorId', id);
    database.appendAudit(
      actor: previousActor,
      action: 'governance.operator_select',
      subjectType: 'operator',
      subjectId: id,
      payload: {'name': operator.name},
    );
  }

  List<RetentionPolicy> policies() => database.retentionPolicies();

  RetentionAssignment? assignmentForUnit(String unitId) =>
      database.assignmentForUnit(unitId);

  Future<RetentionPolicy> createPolicy({
    required String code,
    required String name,
    required RetentionTrigger trigger,
    required int years,
    required bool permanent,
  }) async {
    final normalizedCode = code.trim();
    final normalizedName = name.trim();
    if (normalizedCode.isEmpty || normalizedName.isEmpty) {
      throw const FormatException('Policy code and name are required');
    }
    if (years < 0 || years > 1000) {
      throw const FormatException('Retention years must be 0..1000');
    }
    if (permanent && trigger != RetentionTrigger.permanent) {
      throw const FormatException(
          'Permanent policy must use permanent trigger');
    }
    if (!permanent && trigger == RetentionTrigger.permanent) {
      throw const FormatException(
          'Permanent trigger requires permanent policy');
    }
    final policy = RetentionPolicy(
      id: newArchiveId('retention-policy'),
      code: normalizedCode,
      name: normalizedName,
      trigger: trigger,
      years: years,
      permanent: permanent,
      createdAt: DateTime.now().toUtc(),
    );
    database.insertRetentionPolicy(policy);
    database.appendAudit(
      actor: actor(),
      action: 'governance.policy_create',
      subjectType: 'retention_policy',
      subjectId: policy.id,
      payload: {
        'code': policy.code,
        'trigger': policy.trigger.name,
        'years': policy.years,
        'permanent': policy.permanent,
      },
    );
    return policy;
  }

  Future<RetentionAssignment> assignPolicy(
    String unitId,
    String policyId, {
    DateTime? triggerDate,
  }) async {
    final unit = database.unitById(unitId, includeDisposed: true);
    if (unit.disposedAt != null) {
      throw StateError('Disposed unit cannot be reassigned');
    }
    final policy = database.policyById(policyId);
    final effectiveTrigger = triggerDate ??
        (policy.trigger == RetentionTrigger.creation ? unit.createdAt : null);
    final dueAt = _dueAt(policy, effectiveTrigger);
    final holds = _activeHoldsForUnit(unitId);
    final status = holds.isNotEmpty
        ? RetentionStatus.onHold
        : dueAt == null && !policy.permanent
            ? RetentionStatus.pendingTrigger
            : dueAt != null && !dueAt.isAfter(DateTime.now())
                ? RetentionStatus.eligible
                : RetentionStatus.retained;
    final assignment = RetentionAssignment(
      unitId: unitId,
      policyId: policyId,
      triggerDate: effectiveTrigger,
      dueAt: dueAt,
      status: status,
      assignedBy: actor(),
      assignedAt: DateTime.now().toUtc(),
    );
    database.upsertRetentionAssignment(assignment);
    database.appendAudit(
      actor: actor(),
      action: 'governance.retention_assign',
      subjectType: 'unit',
      subjectId: unitId,
      payload: {'policyId': policyId, 'dueAt': dueAt?.toIso8601String()},
    );
    return assignment;
  }

  Future<RetentionEvent> recordEvent(
    String unitId,
    String eventType,
    DateTime occurredAt, {
    Map<String, Object?> details = const {},
  }) async {
    final type = eventType.trim() == 'closure' ? 'closed' : eventType.trim();
    if (type.isEmpty) {
      throw const FormatException('Retention event type is required');
    }
    final unit = database.unitById(unitId, includeDisposed: true);
    if (unit.disposedAt != null) {
      throw StateError('Disposed unit cannot receive events');
    }
    final event = RetentionEvent(
      id: newArchiveId('retention-event'),
      unitId: unitId,
      eventType: type,
      occurredAt: occurredAt.toUtc(),
      actor: actor(),
      detailsJson: canonicalJson(details),
    );
    database.insertRetentionEvent(event);
    final assignment = database.assignmentForUnit(unitId);
    if (assignment != null) {
      final policy = database.policyById(assignment.policyId);
      if (policy.trigger == RetentionTrigger.event ||
          (policy.trigger == RetentionTrigger.closure && type == 'closed')) {
        final dueAt = _dueAt(policy, occurredAt.toUtc());
        final holds = _activeHoldsForUnit(unitId);
        database.upsertRetentionAssignment(RetentionAssignment(
          unitId: unitId,
          policyId: policy.id,
          triggerDate: occurredAt.toUtc(),
          dueAt: dueAt,
          status: holds.isNotEmpty
              ? RetentionStatus.onHold
              : dueAt != null && !dueAt.isAfter(DateTime.now())
                  ? RetentionStatus.eligible
                  : RetentionStatus.retained,
          assignedBy: assignment.assignedBy,
          assignedAt: assignment.assignedAt,
        ));
      }
    }
    database.appendAudit(
      actor: actor(),
      action: 'governance.retention_event',
      subjectType: 'unit',
      subjectId: unitId,
      payload: {'eventType': type, 'occurredAt': occurredAt.toIso8601String()},
    );
    return event;
  }

  List<RetentionEvent> eventsForUnit(String unitId) =>
      database.retentionEventsForUnit(unitId);

  List<LegalHold> holdsForUnit(String unitId) => database.holdsForUnit(unitId);

  Future<LegalHold> createHold(String unitId, String reason) async {
    final normalized = reason.trim();
    if (normalized.isEmpty) {
      throw const FormatException('Hold reason is required');
    }
    final unit = database.unitById(unitId, includeDisposed: true);
    if (unit.disposedAt != null) {
      throw StateError('Disposed unit cannot be held');
    }
    final hold = LegalHold(
      id: newArchiveId('legal-hold'),
      unitId: unitId,
      reason: normalized,
      createdBy: actor(),
      createdAt: DateTime.now().toUtc(),
    );
    database.insertLegalHold(hold);
    _refreshAssignmentHoldState(unitId);
    database.appendAudit(
      actor: actor(),
      action: 'governance.hold_create',
      subjectType: 'unit',
      subjectId: unitId,
      payload: {'holdId': hold.id, 'reason': normalized},
    );
    return hold;
  }

  Future<void> releaseHold(String holdId, String reason) async {
    final normalized = reason.trim();
    if (normalized.isEmpty) {
      throw const FormatException('Release reason is required');
    }
    final hold = database
        .allLegalHolds(activeOnly: true)
        .where((item) => item.id == holdId)
        .firstOrNull;
    if (hold == null) throw StateError('Active legal hold not found');
    final releasedAt = DateTime.now().toUtc();
    database.releaseLegalHold(holdId, actor(), releasedAt, normalized);
    _refreshAssignmentHoldState(hold.unitId);
    database.appendAudit(
      actor: actor(),
      action: 'governance.hold_release',
      subjectType: 'unit',
      subjectId: hold.unitId,
      payload: {'holdId': holdId, 'reason': normalized},
    );
  }

  List<GovernanceCandidate> candidates() {
    final result = <GovernanceCandidate>[];
    for (final assignment in database.allRetentionAssignments()) {
      final unit = database.unitById(assignment.unitId, includeDisposed: true);
      final policy = database.policyById(assignment.policyId);
      if (unit.disposedAt != null || policy.permanent) continue;
      final holds = _activeHoldsForUnit(unit.id);
      final blockers = <String>[
        if (holds.isNotEmpty) 'Active legal hold',
        if (assignment.dueAt == null) 'Retention trigger has not occurred',
        if (assignment.dueAt != null &&
            assignment.dueAt!.isAfter(DateTime.now()))
          'Retention period has not expired',
      ];
      result.add(GovernanceCandidate(
        unit: unit,
        assignment: assignment,
        policy: policy,
        activeHolds: holds,
        blockers: blockers,
      ));
    }
    return result;
  }

  Future<DispositionRequest> requestDisposition(String unitId) async {
    final candidate =
        candidates().where((item) => item.unit.id == unitId).firstOrNull;
    if (candidate == null || !candidate.eligible) {
      throw StateError('Unit is not eligible for disposition');
    }
    if (database.activeDispositionForUnit(unitId) != null) {
      throw StateError('An active disposition request already exists');
    }
    _assertNoOverlappingRequest(unitId);
    final request = DispositionRequest(
      id: newArchiveId('disposition'),
      unitId: unitId,
      policySnapshotJson: canonicalJson({
        'id': candidate.policy.id,
        'code': candidate.policy.code,
        'name': candidate.policy.name,
        'trigger': candidate.policy.trigger.name,
        'years': candidate.policy.years,
        'dueAt': candidate.assignment.dueAt?.toIso8601String(),
      }),
      dueAt: candidate.assignment.dueAt!,
      requestedBy: currentOperator().id,
      requestedAt: DateTime.now().toUtc(),
      status: DispositionStatus.requested,
    );
    database.insertDispositionRequest(request);
    database.appendAudit(
      actor: actor(),
      action: 'governance.disposition_request',
      subjectType: 'unit',
      subjectId: unitId,
      payload: {
        'requestId': request.id,
        'dueAt': request.dueAt.toIso8601String()
      },
    );
    return request;
  }

  Future<DispositionRequest> approveDisposition(String requestId) async {
    final request = database.dispositionById(requestId);
    if (request.status == DispositionStatus.executed ||
        request.status == DispositionStatus.rejected ||
        request.status == DispositionStatus.approved) {
      throw StateError('Disposition request is closed');
    }
    final operator = currentOperator();
    if (operator.id == request.requestedBy) {
      throw StateError('Requester cannot approve their own disposition');
    }
    if (operator.role == ArchiveRole.reader) {
      throw StateError('Reader cannot approve disposition');
    }
    if (request.approval1By == operator.id ||
        request.approval2By == operator.id) {
      throw StateError('Operator has already approved this request');
    }
    _assertRequestCurrent(request);
    _assertNoHold(request.unitId);
    if (request.dueAt.isAfter(DateTime.now())) {
      throw StateError('Retention period has not expired');
    }
    final now = DateTime.now().toUtc();
    final DispositionRequest updated;
    if (request.approval1By == null) {
      updated = DispositionRequest(
        id: request.id,
        unitId: request.unitId,
        policySnapshotJson: request.policySnapshotJson,
        dueAt: request.dueAt,
        requestedBy: request.requestedBy,
        requestedAt: request.requestedAt,
        status: DispositionStatus.partiallyApproved,
        approval1By: operator.id,
        approval1At: now,
        approval2By: request.approval2By,
        approval2At: request.approval2At,
        executedBy: request.executedBy,
        executedAt: request.executedAt,
        certificatePath: request.certificatePath,
        certificateSha256: request.certificateSha256,
        snapshotPath: request.snapshotPath,
      );
    } else {
      if (operator.role != ArchiveRole.admin) {
        throw StateError('Second approval must be from an administrator');
      }
      updated = DispositionRequest(
        id: request.id,
        unitId: request.unitId,
        policySnapshotJson: request.policySnapshotJson,
        dueAt: request.dueAt,
        requestedBy: request.requestedBy,
        requestedAt: request.requestedAt,
        status: DispositionStatus.approved,
        approval1By: request.approval1By,
        approval1At: request.approval1At,
        approval2By: operator.id,
        approval2At: now,
        executedBy: request.executedBy,
        executedAt: request.executedAt,
        certificatePath: request.certificatePath,
        certificateSha256: request.certificateSha256,
        snapshotPath: request.snapshotPath,
      );
    }
    database.updateDispositionRequest(updated);
    database.appendAudit(
      actor: operator.name,
      action: 'governance.disposition_approve',
      subjectType: 'disposition',
      subjectId: request.id,
      payload: {'operatorId': operator.id, 'status': updated.status.name},
    );
    return updated;
  }

  Future<DispositionRequest> rejectDisposition(
      String requestId, String reason) async {
    final normalized = reason.trim();
    if (normalized.isEmpty) {
      throw const FormatException('Rejection reason is required');
    }
    final request = database.dispositionById(requestId);
    if (request.status == DispositionStatus.executed) {
      throw StateError('Executed disposition cannot be rejected');
    }
    final updated = DispositionRequest(
      id: request.id,
      unitId: request.unitId,
      policySnapshotJson: request.policySnapshotJson,
      dueAt: request.dueAt,
      requestedBy: request.requestedBy,
      requestedAt: request.requestedAt,
      status: DispositionStatus.rejected,
      approval1By: request.approval1By,
      approval1At: request.approval1At,
      approval2By: request.approval2By,
      approval2At: request.approval2At,
    );
    database.updateDispositionRequest(updated);
    database.appendAudit(
      actor: actor(),
      action: 'governance.disposition_reject',
      subjectType: 'disposition',
      subjectId: request.id,
      payload: {'reason': normalized},
    );
    return updated;
  }

  Future<DispositionRequest> executeDisposition(String requestId) async {
    final request = database.dispositionById(requestId);
    if (request.status != DispositionStatus.approved) {
      throw StateError('Disposition requires two distinct approvals');
    }
    if (request.approval1By == null ||
        request.approval2By == null ||
        request.approval1By == request.approval2By) {
      throw StateError('Disposition approvals are invalid');
    }
    final operator = currentOperator();
    if (operator.role != ArchiveRole.admin ||
        operator.id == request.requestedBy) {
      throw StateError(
          'Execution requires an administrator other than requester');
    }
    _assertRequestCurrent(request);
    _assertNoHold(request.unitId);
    if (request.dueAt.isAfter(DateTime.now())) {
      throw StateError('Retention period has not expired');
    }
    final scope = _scope(request.unitId);
    if (scope.any((unit) => unit.disposedAt != null)) {
      throw StateError('Disposition scope contains a disposed unit');
    }
    final directory =
        Directory(p.join(root.path, 'governance', 'dispositions', request.id));
    final relativeSnapshot =
        p.posix.join('governance', 'dispositions', request.id, 'snapshot.json');
    final relativeCertificate = p.posix
        .join('governance', 'dispositions', request.id, 'certificate.json');
    final snapshotFile = File(pathWithin(root, relativeSnapshot));
    final certificateFile = File(pathWithin(root, relativeCertificate));
    final fingerprint = _scopeFingerprint(scope);
    final snapshot = <String, Object?>{
      'schemaVersion': '1',
      'requestId': request.id,
      'unitId': request.unitId,
      'scopeFingerprint': fingerprint,
      'capturedAt': DateTime.now().toUtc().toIso8601String(),
      'auditChainHead': database.getSetting('audit.chainHead'),
      'units': [for (final unit in scope) _unitSnapshot(unit)],
    };
    await writeJsonAtomic(snapshotFile, snapshot);
    final snapshotHash =
        sha256.convert(await snapshotFile.readAsBytes()).toString();
    final certificate = <String, Object?>{
      'schemaVersion': '1',
      'certificateType': 'logical-disposition',
      'requestId': request.id,
      'unitId': request.unitId,
      'scopeFingerprint': fingerprint,
      'issuedAt': DateTime.now().toUtc().toIso8601String(),
      'issuedBy': operator.name,
      'operatorId': operator.id,
      'requestedBy': request.requestedBy,
      'approvedBy': [request.approval1By, request.approval2By],
      'approvals': [
        for (final entry in [
          (request.approval1By, request.approval1At),
          (request.approval2By, request.approval2At),
        ])
          if (entry.$1 != null && entry.$2 != null)
            {
              'operatorId': entry.$1,
              'name': database
                  .operators()
                  .where((item) => item.id == entry.$1)
                  .map((item) => item.name)
                  .firstOrNull,
              'role': database
                  .operators()
                  .where((item) => item.id == entry.$1)
                  .map((item) => item.role.name)
                  .firstOrNull,
              'approvedAt': entry.$2!.toIso8601String(),
            },
      ],
      'policy': jsonDecode(request.policySnapshotJson),
      'dueAt': request.dueAt.toIso8601String(),
      'snapshotPath': relativeSnapshot,
      'snapshotSha256': snapshotHash,
      'auditChainHead': database.getSetting('audit.chainHead'),
      'effect': 'Active access withdrawn; archival bytes retained for evidence',
      'sourceOriginals': 'Not modified or deleted',
    };
    await writeJsonAtomic(certificateFile, certificate);
    final certificateHash =
        sha256.convert(await certificateFile.readAsBytes()).toString();
    try {
      database.transaction(() {
        final lockedRequest = database.dispositionById(requestId);
        if (lockedRequest.status != DispositionStatus.approved ||
            lockedRequest.approval1By == null ||
            lockedRequest.approval2By == null ||
            lockedRequest.approval1By == lockedRequest.approval2By) {
          throw StateError('Disposition approvals changed before execution');
        }
        final lockedOperator = currentOperator();
        if (lockedOperator.role != ArchiveRole.admin ||
            lockedOperator.id != operator.id ||
            lockedOperator.id == lockedRequest.requestedBy) {
          throw StateError('Execution operator is no longer authorized');
        }
        _assertRequestCurrent(lockedRequest);
        _assertNoHold(lockedRequest.unitId);
        if (_scopeFingerprint(scope) != fingerprint) {
          throw StateError('Disposition scope changed before execution');
        }
        if (lockedRequest.dueAt.isAfter(DateTime.now())) {
          throw StateError('Retention period has not expired');
        }
        for (final other in database.dispositionRequests()) {
          if (other.id != request.id &&
              (other.status == DispositionStatus.requested ||
                  other.status == DispositionStatus.partiallyApproved ||
                  other.status == DispositionStatus.approved) &&
              _scopesOverlap(other.unitId, request.unitId)) {
            database.updateDispositionRequest(DispositionRequest(
              id: other.id,
              unitId: other.unitId,
              policySnapshotJson: other.policySnapshotJson,
              dueAt: other.dueAt,
              requestedBy: other.requestedBy,
              requestedAt: other.requestedAt,
              status: DispositionStatus.rejected,
              approval1By: other.approval1By,
              approval1At: other.approval1At,
              approval2By: other.approval2By,
              approval2At: other.approval2At,
            ));
          }
        }
        for (final unit in scope) {
          database.markUnitDisposed(
              unit.id, request.id, DateTime.now().toUtc());
          final assignment = database.assignmentForUnit(unit.id);
          if (assignment != null) {
            database.upsertRetentionAssignment(RetentionAssignment(
              unitId: unit.id,
              policyId: assignment.policyId,
              triggerDate: assignment.triggerDate,
              dueAt: assignment.dueAt,
              status: RetentionStatus.disposed,
              assignedBy: assignment.assignedBy,
              assignedAt: assignment.assignedAt,
            ));
          }
        }
        database.updateDispositionRequest(DispositionRequest(
          id: request.id,
          unitId: request.unitId,
          policySnapshotJson: request.policySnapshotJson,
          dueAt: request.dueAt,
          requestedBy: request.requestedBy,
          requestedAt: request.requestedAt,
          status: DispositionStatus.executed,
          approval1By: request.approval1By,
          approval1At: request.approval1At,
          approval2By: request.approval2By,
          approval2At: request.approval2At,
          executedBy: operator.name,
          executedAt: DateTime.now().toUtc(),
          certificatePath: relativeCertificate,
          certificateSha256: certificateHash,
          snapshotPath: relativeSnapshot,
        ));
        database.appendAudit(
          actor: operator.name,
          action: 'governance.disposition_execute',
          subjectType: 'disposition',
          subjectId: request.id,
          payload: {
            'unitId': request.unitId,
            'certificatePath': relativeCertificate,
            'certificateSha256': certificateHash,
            'effect': 'logical-disposition',
          },
        );
      });
    } catch (_) {
      if (await directory.exists()) await directory.delete(recursive: true);
      rethrow;
    }
    return database.dispositionById(requestId);
  }

  List<DispositionRequest> dispositionRequests(
          {bool includeExecuted = false}) =>
      database.dispositionRequests(includeExecuted: includeExecuted);

  Future<bool> verifyCertificate(String requestId) async {
    final request = database.dispositionById(requestId);
    if (request.certificatePath == null || request.certificateSha256 == null) {
      return false;
    }
    final file = File(pathWithin(root, request.certificatePath!));
    if (!await file.exists()) return false;
    final bytes = await file.readAsBytes();
    if (sha256.convert(bytes).toString() != request.certificateSha256) {
      return false;
    }
    try {
      final certificate = jsonDecode(utf8.decode(bytes));
      if (certificate is! Map<String, dynamic>) return false;
      final snapshotPath = certificate['snapshotPath'];
      final expectedSnapshotHash = certificate['snapshotSha256'];
      if (snapshotPath is! String || expectedSnapshotHash is! String) {
        return false;
      }
      final snapshot = File(pathWithin(root, snapshotPath));
      if (!await snapshot.exists()) return false;
      return sha256.convert(await snapshot.readAsBytes()).toString() ==
          expectedSnapshotHash;
    } on FormatException {
      return false;
    }
  }

  GovernanceReport report() => GovernanceReport(
        generatedAt: DateTime.now().toUtc(),
        auditChainValid: database.verifyAuditChain(),
        policyCount: database.retentionPolicies().length,
        assignedUnits: database.allRetentionAssignments().length,
        activeHolds: database.allLegalHolds(activeOnly: true).length,
        eligibleCandidates:
            candidates().where((candidate) => candidate.eligible).length,
        pendingApprovals: database
            .dispositionRequests()
            .where((request) =>
                request.status == DispositionStatus.requested ||
                request.status == DispositionStatus.partiallyApproved ||
                request.status == DispositionStatus.approved)
            .length,
        executedDispositions: database
            .dispositionRequests(includeExecuted: true)
            .where((request) => request.status == DispositionStatus.executed)
            .length,
      );

  Future<void> applyRetentionSuggestion(String unitId, String label) async {
    final normalized = label.trim();
    if (normalized.isEmpty) return;
    final permanent = normalized == '长期保管';
    final years = switch (normalized) {
      '10 年' => 10,
      '5 年' => 5,
      '1 年' => 1,
      _ => 0,
    };
    if (!permanent && years == 0) return;
    final code = permanent ? 'A7-PERMANENT' : 'A7-YEARS-$years';
    final name = permanent ? '长期保管' : '$years 年';
    final policy = database
        .retentionPolicies()
        .where((item) => item.code == code)
        .firstOrNull;
    final effective = policy ??
        await createPolicy(
          code: code,
          name: name,
          trigger: permanent
              ? RetentionTrigger.permanent
              : RetentionTrigger.creation,
          years: years,
          permanent: permanent,
        );
    await assignPolicy(unitId, effective.id);
  }

  void _refreshAssignmentHoldState(String unitId) {
    final assignment = database.assignmentForUnit(unitId);
    if (assignment == null) return;
    final policy = database.policyById(assignment.policyId);
    final holds = _activeHoldsForUnit(unitId);
    final status = holds.isNotEmpty
        ? RetentionStatus.onHold
        : assignment.dueAt == null && !policy.permanent
            ? RetentionStatus.pendingTrigger
            : assignment.dueAt != null &&
                    !assignment.dueAt!.isAfter(DateTime.now())
                ? RetentionStatus.eligible
                : RetentionStatus.retained;
    database.upsertRetentionAssignment(RetentionAssignment(
      unitId: unitId,
      policyId: policy.id,
      triggerDate: assignment.triggerDate,
      dueAt: assignment.dueAt,
      status: status,
      assignedBy: assignment.assignedBy,
      assignedAt: assignment.assignedAt,
    ));
  }

  List<LegalHold> _activeHoldsForUnit(String unitId) {
    final scope = _scope(unitId).map((unit) => unit.id).toSet();
    return database
        .allLegalHolds(activeOnly: true)
        .where((hold) => scope.contains(hold.unitId))
        .toList(growable: false);
  }

  void _assertNoOverlappingRequest(String unitId) {
    final scope = _scope(unitId).map((unit) => unit.id).toSet();
    for (final request in database.dispositionRequests()) {
      if (request.status == DispositionStatus.requested ||
          request.status == DispositionStatus.partiallyApproved ||
          request.status == DispositionStatus.approved) {
        if (scope
            .intersection(_scope(request.unitId).map((unit) => unit.id).toSet())
            .isNotEmpty) {
          throw StateError('An overlapping disposition request already exists');
        }
      }
    }
    for (final physical in database.physicalDispositions(limit: 1000)) {
      if (_physicalActive(physical.status) &&
          _scopesOverlap(physical.unitId, unitId)) {
        throw StateError(
            'An overlapping physical disposition request already exists');
      }
    }
  }

  bool _physicalActive(PhysicalDispositionStatus status) =>
      status == PhysicalDispositionStatus.requested ||
      status == PhysicalDispositionStatus.partiallyApproved ||
      status == PhysicalDispositionStatus.approved ||
      status == PhysicalDispositionStatus.recoveryWindow ||
      status == PhysicalDispositionStatus.purging ||
      status == PhysicalDispositionStatus.failed;

  bool _scopesOverlap(String first, String second) => _scope(first)
      .map((unit) => unit.id)
      .toSet()
      .intersection(_scope(second).map((unit) => unit.id).toSet())
      .isNotEmpty;

  void _assertRequestCurrent(DispositionRequest request) {
    final candidate = candidates()
        .where((item) => item.unit.id == request.unitId)
        .firstOrNull;
    final snapshot = jsonDecode(request.policySnapshotJson);
    if (candidate == null ||
        !candidate.eligible ||
        snapshot is! Map ||
        snapshot['id'] != candidate.policy.id ||
        candidate.assignment.dueAt != request.dueAt) {
      throw StateError('Retention policy or due date changed after request');
    }
  }

  void _assertNoHold(String unitId) {
    final holds = _activeHoldsForUnit(unitId);
    if (holds.isNotEmpty) {
      throw StateError('Active legal hold blocks disposition: '
          '${holds.map((hold) => hold.reason).join('; ')}');
    }
  }

  List<ArchivalUnit> _scope(String unitId) {
    final unit = database.unitById(unitId, includeDisposed: true);
    final all = database.unitsFor(database.organization.id,
        accessionId: unit.accessionId, includeDisposed: true);
    return all
        .where((candidate) =>
            candidate.id == unitId || _isDescendant(candidate, unitId, all))
        .toList(growable: false);
  }

  bool _isDescendant(
      ArchivalUnit candidate, String ancestorId, List<ArchivalUnit> allUnits) {
    final byId = {for (final unit in allUnits) unit.id: unit};
    var current = candidate;
    while (current.parentId != null) {
      if (current.parentId == ancestorId) return true;
      current = byId[current.parentId]!;
    }
    return false;
  }

  DateTime? _dueAt(RetentionPolicy policy, DateTime? trigger) {
    if (policy.permanent) return null;
    if (trigger == null) return null;
    return _addYears(trigger.toUtc(), policy.years);
  }

  DateTime _addYears(DateTime value, int years) {
    final year = value.year + years;
    final month = value.month;
    final lastDay = DateTime(year, month + 1, 0).day;
    return DateTime.utc(
        year,
        month,
        value.day > lastDay ? lastDay : value.day,
        value.hour,
        value.minute,
        value.second,
        value.millisecond,
        value.microsecond);
  }

  Map<String, Object?> _unitJson(ArchivalUnit unit) => {
        'id': unit.id,
        'archiveNumber': unit.archiveNumber,
        'title': unit.title,
        'level': unit.level.name,
        'accessLevel': unit.accessLevel.name,
        'parentId': unit.parentId,
      };

  String _scopeFingerprint(List<ArchivalUnit> scope) {
    final material = <String, Object?>{
      'units': [
        for (final unit in scope)
          {
            'id': unit.id,
            'title': unit.title,
            'accessLevel': unit.accessLevel.name,
            'metadata': [
              for (final item in database.metadataFor(
                  database.organization.id, 'unit', unit.id))
                {'key': item.key, 'value': item.value},
            ],
            'content': [
              for (final object in database.contentForUnit(unit.id))
                {
                  'id': object.id,
                  'name': object.name,
                  'sha256': object.sha256,
                  'size': object.size,
                },
            ],
            'representations': [
              for (final object in database.contentForUnit(unit.id))
                for (final representation
                    in database.representationsForContent(object.id))
                  {
                    'id': representation.id,
                    'role': representation.role.name,
                    'bitstreamId': representation.bitstreamId,
                    'format': representation.format,
                  },
            ],
            'packages': [
              for (final package in database.packagesForUnit(unit.id))
                {
                  'id': package.id,
                  'type': package.type.name,
                  'status': package.status.name,
                },
            ],
          },
      ],
    };
    return sha256.convert(utf8.encode(canonicalJson(material))).toString();
  }

  Map<String, Object?> _unitSnapshot(ArchivalUnit unit) {
    final content = database.contentForUnit(unit.id);
    return {
      ..._unitJson(unit),
      'metadata': [
        for (final item
            in database.metadataFor(database.organization.id, 'unit', unit.id))
          {'key': item.key, 'value': item.value},
      ],
      'content': [
        for (final object in content)
          {
            'id': object.id,
            'name': object.name,
            'mime': object.mime,
            'size': object.size,
            'sha256': object.sha256,
          },
      ],
      'representations': [
        for (final object in content)
          for (final representation
              in database.representationsForContent(object.id))
            {
              ..._representationJson(representation),
              'bitstreamSha256':
                  database.bitstreamById(representation.bitstreamId).sha256,
            },
      ],
      'packages': [
        for (final package in database.packagesForUnit(unit.id))
          {
            'id': package.id,
            'type': package.type.name,
            'manifestPath': package.manifestPath,
            'status': package.status.name,
          },
      ],
    };
  }

  Map<String, Object?> _representationJson(Representation representation) => {
        'id': representation.id,
        'role': representation.role.name,
        'bitstreamId': representation.bitstreamId,
        'format': representation.format,
        'sourceSha256': representation.sourceSha256,
        'validationState': representation.validationState.name,
      };
}
