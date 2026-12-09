import 'dart:convert';
import 'dart:io';

import '../platform/private_path.dart';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'archive_database.dart';
import 'archive_governance_service.dart';
import 'archive_models.dart';
import 'archive_object_store.dart';
import 'archive_process_runner.dart';
import 'archive_recovery_vault.dart';
import 'archive_support.dart';

class ArchivePhysicalDispositionService {
  ArchivePhysicalDispositionService({
    required this.root,
    required this.database,
    required this.objects,
    required this.governance,
    required this.actor,
    ArchiveRecoveryVault? recoveryVault,
  }) : _recoveryVault = recoveryVault ?? ArchiveRecoveryVault();

  final Directory root;
  final ArchiveDatabase database;
  final ArchiveObjectStore objects;
  final ArchiveGovernanceService governance;
  final String Function() actor;
  final ArchiveRecoveryVault _recoveryVault;

  static const requiredConfirmationPhrase = 'PERMANENTLY DELETE';

  Future<PhysicalDispositionRecord> request(
    String unitId,
    String reason, {
    int recoveryDays = 7,
  }) async {
    final normalized = reason.trim();
    if (normalized.isEmpty) {
      throw const FormatException('Disposition reason is required');
    }
    if (recoveryDays < 1 || recoveryDays > 30) {
      throw const FormatException(
          'Recovery window must be between 1 and 30 days');
    }
    final candidate = governance
        .candidates()
        .where((item) => item.unit.id == unitId)
        .firstOrNull;
    final String policySnapshot;
    final DateTime dueAt;
    final bool restoreAccess;
    if (candidate != null && candidate.eligible) {
      policySnapshot = canonicalJson({
        'id': candidate.policy.id,
        'code': candidate.policy.code,
        'name': candidate.policy.name,
        'trigger': candidate.policy.trigger.name,
        'years': candidate.policy.years,
        'dueAt': candidate.assignment.dueAt?.toIso8601String(),
      });
      dueAt = candidate.assignment.dueAt!;
      restoreAccess = true;
    } else {
      final logical = database
          .dispositionRequests(includeExecuted: true)
          .where((item) =>
              item.unitId == unitId &&
              item.status == DispositionStatus.executed)
          .firstOrNull;
      final unit = database.unitById(unitId, includeDisposed: true);
      final scope = _scope(unitId);
      if (logical == null ||
          unit.disposedAt == null ||
          scope.any((item) => item.disposedAt == null) ||
          !await governance.verifyCertificate(logical.id)) {
        throw StateError('Unit is not eligible for physical disposition');
      }
      final assignment = database.assignmentForUnit(unitId);
      final policy =
          assignment == null ? null : database.policyById(assignment.policyId);
      if (policy == null ||
          policy.permanent ||
          assignment!.dueAt != logical.dueAt ||
          logical.dueAt.isAfter(DateTime.now()) ||
          _activeHolds(unitId).isNotEmpty) {
        throw StateError(
            'Logical disposition is not eligible for physical purge');
      }
      policySnapshot = logical.policySnapshotJson;
      dueAt = logical.dueAt;
      restoreAccess = false;
    }
    _assertScopeEligible(_scope(unitId));
    _assertNoOverlap(unitId);
    final now = DateTime.now().toUtc();
    final record = PhysicalDispositionRecord(
      id: newArchiveId('physical-disposition'),
      unitId: unitId,
      reason: normalized,
      recoveryDays: recoveryDays,
      policySnapshotJson: policySnapshot,
      dueAt: dueAt,
      scopeFingerprint: _scopeFingerprint(_scope(unitId)),
      restoreAccess: restoreAccess,
      requestedBy: governance.currentOperator().id,
      requestedAt: now,
      status: PhysicalDispositionStatus.requested,
      createdAt: now,
      updatedAt: now,
    );
    database.transaction(() {
      database.insertPhysicalDisposition(record);
      database.appendAudit(
        actor: actor(),
        action: 'governance.physical_disposition_request',
        subjectType: 'unit',
        subjectId: unitId,
        payload: {
          'requestId': record.id,
          'reason': normalized,
          'recoveryDays': recoveryDays,
          'scopeFingerprint': record.scopeFingerprint,
        },
      );
    });
    return record;
  }

  Future<PhysicalDispositionRecord> approve(String id) async {
    final record = database.physicalDispositionById(id);
    if (record == null) throw StateError('Physical disposition not found');
    if (record.status != PhysicalDispositionStatus.requested &&
        record.status != PhysicalDispositionStatus.partiallyApproved) {
      throw StateError('Physical disposition is closed');
    }
    final operator = governance.currentOperator();
    if (operator.role != ArchiveRole.admin) {
      throw StateError('Physical disposition approvals require administrators');
    }
    if (operator.id == record.requestedBy ||
        operator.id == record.approval1By ||
        operator.id == record.approval2By) {
      throw StateError('Requester or previous approver cannot approve again');
    }
    _assertCurrent(record);
    final now = DateTime.now().toUtc();
    final updated = record.copyWith(
      status: record.approval1By == null
          ? PhysicalDispositionStatus.partiallyApproved
          : PhysicalDispositionStatus.approved,
      approval1By: record.approval1By ?? operator.id,
      approval1At: record.approval1At ?? now,
      approval2By: record.approval1By == null ? null : operator.id,
      approval2At: record.approval1By == null ? null : now,
      updatedAt: now,
      error: '',
    );
    database.transaction(() {
      final locked = database.physicalDispositionById(id)!;
      if (locked.status != record.status ||
          locked.approval1By != record.approval1By) {
        throw StateError('Physical disposition approvals changed');
      }
      database.updatePhysicalDisposition(updated);
      database.appendAudit(
        actor: operator.name,
        action: 'governance.physical_disposition_approve',
        subjectType: 'physical_disposition',
        subjectId: id,
        payload: {'operatorId': operator.id, 'status': updated.status.name},
      );
    });
    return updated;
  }

  Future<PhysicalDispositionRecord> reject(String id, String reason) async {
    final normalized = reason.trim();
    if (normalized.isEmpty) {
      throw const FormatException('Rejection reason is required');
    }
    final record = database.physicalDispositionById(id);
    if (record == null) throw StateError('Physical disposition not found');
    if (record.recoveryPath != null ||
        record.contentPurged ||
        record.status == PhysicalDispositionStatus.approved ||
        record.status == PhysicalDispositionStatus.recoveryWindow ||
        record.status == PhysicalDispositionStatus.purging ||
        record.status == PhysicalDispositionStatus.purged) {
      throw StateError('Approved physical disposition cannot be rejected');
    }
    final updated = record.copyWith(
      status: PhysicalDispositionStatus.rejected,
      error: normalized,
      updatedAt: DateTime.now().toUtc(),
    );
    database.updatePhysicalDisposition(updated);
    database.appendAudit(
      actor: actor(),
      action: 'governance.physical_disposition_reject',
      subjectType: 'physical_disposition',
      subjectId: id,
      payload: {'reason': normalized},
    );
    return updated;
  }

  Future<PhysicalDispositionRecord> prepare(String id) async {
    final record = database.physicalDispositionById(id);
    if (record == null) throw StateError('Physical disposition not found');
    if ((record.status != PhysicalDispositionStatus.approved &&
        (record.status != PhysicalDispositionStatus.failed ||
            record.recoveryPath != null))) {
      throw StateError('Physical disposition requires two approvals');
    }
    final operator = governance.currentOperator();
    if (operator.role != ArchiveRole.admin ||
        operator.id == record.requestedBy) {
      throw StateError(
          'Preparation requires an administrator other than requester');
    }
    _assertApprovals(record);
    _assertCurrent(record);
    final scope = _scope(record.unitId);
    if (record.restoreAccess
        ? scope.any((unit) => unit.disposedAt != null)
        : scope.any((unit) => unit.disposedAt == null)) {
      throw StateError(
          'Physical disposition scope has an invalid disposal state');
    }
    final recoveryParent = await _privateDirectory(
        Directory(p.join(root.parent.path, 'archive7-recovery')));
    final bitstreams =
        database.bitstreamsForUnits(scope.map((unit) => unit.id).toList());
    final files = <File>[];
    for (final bitstream in bitstreams) {
      if (!await objects.verify(bitstream)) {
        throw StateError(
            'CAS object failed verification before recovery: ${bitstream.sha256}');
      }
      files.add(objects.fileFor(bitstream));
    }
    final manifest = _recoveryManifest(record, scope, bitstreams);
    final bundle = await _recoveryVault.create(
      destinationParent: recoveryParent,
      recoveryId: record.id,
      manifest: manifest,
      objects: files,
    );
    final evidenceDirectory = await _privateDirectory(
        Directory(p.join(root.path, 'governance', 'physical', record.id)));
    final evidenceFile = File(p.join(evidenceDirectory.path, 'evidence.json'));
    final now = DateTime.now().toUtc();
    final evidence = <String, Object?>{
      'schemaVersion': 'archive7.physical-disposition-evidence/1',
      'requestId': record.id,
      'unitId': record.unitId,
      'reason': record.reason,
      'scopeFingerprint': record.scopeFingerprint,
      'recoveryDays': record.recoveryDays,
      'recoveryPath': bundle.path,
      'recoverySha256': bundle.sha256,
      'recoveryKeyTarget': bundle.keyTarget,
      'createdAt': now.toIso8601String(),
      'auditChainHead': database.getSetting('audit.chainHead'),
      'effect': 'managed-storage-deletion-after-recovery-window',
      'mediaSanitization': false,
      'externalCopies': 'Outside application control; not recalled',
    };
    await writeJsonAtomic(evidenceFile, evidence);
    final evidenceHash =
        sha256.convert(await evidenceFile.readAsBytes()).toString();
    final relativeEvidence =
        p.posix.join('governance', 'physical', record.id, 'evidence.json');
    final updated = record.copyWith(
      status: PhysicalDispositionStatus.recoveryWindow,
      recoveryPath: bundle.path,
      recoverySha256: bundle.sha256,
      recoveryKeyTarget: bundle.keyTarget,
      evidencePath: relativeEvidence,
      evidenceSha256: evidenceHash,
      purgeAfter: now.add(Duration(days: record.recoveryDays)),
      updatedAt: now,
      error: '',
    );
    try {
      database.transaction(() {
        final locked = database.physicalDispositionById(id)!;
        if (locked.status != PhysicalDispositionStatus.approved &&
            locked.status != PhysicalDispositionStatus.failed) {
          throw StateError('Physical disposition changed before preparation');
        }
        _assertApprovals(locked);
        _assertCurrent(locked);
        if (_scopeFingerprint(_scope(locked.unitId)) !=
            locked.scopeFingerprint) {
          throw StateError('Physical disposition scope changed');
        }
        if (locked.restoreAccess) {
          database.markPhysicalUnitsDisposed(
              scope.map((unit) => unit.id).toList(), id, now);
        }
        _setRetentionDisposed(scope);
        _revokeDipAccess(scope);
        database.updatePhysicalDisposition(updated);
        database.appendAudit(
          actor: operator.name,
          action: 'governance.physical_disposition_prepare',
          subjectType: 'physical_disposition',
          subjectId: id,
          payload: {
            'recoverySha256': bundle.sha256,
            'evidenceSha256': evidenceHash,
            'purgeAfter': updated.purgeAfter!.toIso8601String(),
          },
        );
      });
    } catch (_) {
      await _recoveryVault.destroy(bundle);
      if (await evidenceFile.exists()) await evidenceFile.delete();
      rethrow;
    }
    return updated;
  }

  Future<PhysicalDispositionRecord> recover(String id) async {
    final record = database.physicalDispositionById(id);
    if (record == null) throw StateError('Physical disposition not found');
    if (record.status != PhysicalDispositionStatus.recoveryWindow &&
        !(record.status == PhysicalDispositionStatus.failed &&
            !record.contentPurged)) {
      throw StateError(
          'Only a physical disposition in recovery window can be recovered');
    }
    final operator = governance.currentOperator();
    if (operator.role != ArchiveRole.admin) {
      throw StateError('Recovery requires an administrator');
    }
    final bundle = _bundleFrom(record);
    await _verifyBundle(bundle);
    final scope = _scope(record.unitId);
    final bitstreams =
        database.bitstreamsForUnits(scope.map((unit) => unit.id).toList());
    var needsRestore = false;
    for (final bitstream in bitstreams) {
      if (!await objects.verify(bitstream)) {
        needsRestore = true;
        break;
      }
    }
    if (needsRestore) {
      final temporary = await createArchivePrivateDirectory(
        parent: Directory.systemTemp,
        prefix: 'a7-physical-recovery-',
      );
      try {
        await _recoveryVault.restore(bundle: bundle, destination: temporary);
        for (final bitstream in bitstreams) {
          if (await objects.verify(bitstream)) continue;
          final restored =
              File(p.join(temporary.path, 'objects', bitstream.sha256));
          if (!await restored.exists() ||
              sha256.convert(await restored.readAsBytes()).toString() !=
                  bitstream.sha256) {
            throw StateError('Recovery bundle is missing ${bitstream.sha256}');
          }
          final target = objects.fileFor(bitstream);
          await target.parent.create(recursive: true);
          await copyFileStream(restored, target);
        }
      } finally {
        await deleteArchiveDirectoryNoFollow(temporary);
      }
    }
    final now = DateTime.now().toUtc();
    final updated = record.copyWith(
      status: PhysicalDispositionStatus.recovered,
      executedBy: operator.name,
      executedAt: now,
      updatedAt: now,
      error: '',
    );
    database.transaction(() {
      final locked = database.physicalDispositionById(id)!;
      if (locked.status != PhysicalDispositionStatus.recoveryWindow &&
          !(locked.status == PhysicalDispositionStatus.failed &&
              !locked.contentPurged)) {
        throw StateError('Physical disposition changed before recovery');
      }
      if (locked.restoreAccess) {
        database.restorePhysicalUnits(
            scope.map((unit) => unit.id).toList(), record.id);
      }
      _restoreRetention(scope, restoreAccess: locked.restoreAccess);
      database.updatePhysicalDisposition(updated);
      database.appendAudit(
        actor: operator.name,
        action: 'governance.physical_disposition_recover',
        subjectType: 'physical_disposition',
        subjectId: id,
        payload: {
          'unitId': record.unitId,
          'effect': locked.restoreAccess
              ? 'access-restored'
              : 'logical-sealing-retained',
        },
      );
    });
    final destroyed = await _recoveryVault.destroy(bundle);
    if (!destroyed) {
      final failed = updated.copyWith(
        error: 'Access restored but recovery key cleanup failed',
        updatedAt: DateTime.now().toUtc(),
      );
      database.updatePhysicalDisposition(failed);
      return database.physicalDispositionById(id)!;
    }
    return updated;
  }

  Future<PhysicalDispositionRecord> purge(
    String id, {
    required String confirmationUnitId,
    required String confirmationPhrase,
  }) async {
    var record = database.physicalDispositionById(id);
    if (record == null) throw StateError('Physical disposition not found');
    if (confirmationUnitId != record.unitId ||
        confirmationPhrase != requiredConfirmationPhrase) {
      throw StateError('Permanent deletion confirmation does not match');
    }
    if (record.status != PhysicalDispositionStatus.recoveryWindow &&
        record.status != PhysicalDispositionStatus.purging &&
        record.status != PhysicalDispositionStatus.failed) {
      throw StateError('Physical disposition is not ready for purge');
    }
    final operator = governance.currentOperator();
    if (operator.role != ArchiveRole.admin ||
        operator.id == record.requestedBy) {
      throw StateError('Purge requires an administrator other than requester');
    }
    _assertApprovals(record);
    if (record.purgeAfter == null ||
        record.purgeAfter!.isAfter(DateTime.now())) {
      throw StateError('Recovery window has not expired');
    }
    final bundle = _bundleFrom(record);
    List<ArchivePackage> packages = const [];
    if (!record.contentPurged) {
      _assertCurrent(record);
      await _verifyBundle(bundle);
      await _verifyEvidence(record);
      final scope = _scope(record.unitId);
      final unitIds = scope.map((unit) => unit.id).toList();
      final bitstreams = database.bitstreamsForUnits(unitIds);
      final outside = database.bitstreamReferencesOutsideScope(
          bitstreams.map((item) => item.id).toList(), unitIds);
      final deletable =
          bitstreams.where((item) => !outside.contains(item.id)).toList();
      packages = _packagesForPurge(scope);
      final now = DateTime.now().toUtc();
      final started = record.copyWith(
        status: PhysicalDispositionStatus.purging,
        executedBy: operator.name,
        executedAt: now,
        updatedAt: now,
        error: '',
      );
      database.updatePhysicalDisposition(started);
      database.appendAudit(
        actor: operator.name,
        action: 'governance.physical_disposition_purge_started',
        subjectType: 'physical_disposition',
        subjectId: id,
        payload: {
          'unitId': record.unitId,
          'objectCount': deletable.length,
          'sharedObjectCount': outside.length,
          'packageCount': packages.length,
        },
      );
      try {
        for (final bitstream in deletable) {
          await _deleteManagedObject(bitstream);
        }
        database.transaction(() {
          database.purgePhysicalContent(
              unitIds, deletable.map((item) => item.id).toList());
          for (final package in packages) {
            database.updatePackageStatus(package.id, ArchiveJobStatus.failed);
          }
          _revokeDipAccess(scope);
          final purgedContent = started.copyWith(
            status: PhysicalDispositionStatus.purging,
            contentPurged: true,
            updatedAt: DateTime.now().toUtc(),
          );
          database.updatePhysicalDisposition(purgedContent);
          database.appendAudit(
            actor: operator.name,
            action: 'governance.physical_disposition_content_purged',
            subjectType: 'physical_disposition',
            subjectId: id,
            payload: {
              'deletedBitstreams':
                  deletable.map((item) => item.sha256).toList(),
              'retainedSharedBitstreams': outside.toList(),
              'deletedPackages': packages.map((item) => item.id).toList(),
              'effect': 'managed-storage-unlink-not-secure-media-sanitization',
            },
          );
        });
      } catch (error) {
        database.updatePhysicalDisposition(started.copyWith(
          status: PhysicalDispositionStatus.failed,
          error: error.toString(),
          updatedAt: DateTime.now().toUtc(),
        ));
        rethrow;
      }
      record = database.physicalDispositionById(id)!;
    }
    packages = _managedPackagesForScope(_scope(record.unitId));
    try {
      for (final package in packages) {
        final directory = Directory(package.rootPath);
        if (await directory.exists()) {
          await deleteArchiveDirectoryNoFollow(directory);
        }
      }
    } catch (error) {
      database.updatePhysicalDisposition(record.copyWith(
        status: PhysicalDispositionStatus.failed,
        contentPurged: true,
        error: 'Content purged but package cleanup failed: $error',
        updatedAt: DateTime.now().toUtc(),
      ));
      rethrow;
    }
    final destroyed = await _recoveryVault.destroy(bundle);
    if (!destroyed) {
      final failed = record.copyWith(
        status: PhysicalDispositionStatus.failed,
        error: 'Content purged but recovery key cleanup failed',
        updatedAt: DateTime.now().toUtc(),
      );
      database.updatePhysicalDisposition(failed);
      throw StateError(failed.error);
    }
    final now = DateTime.now().toUtc();
    await _verifyEvidence(record);
    final purged = record.copyWith(
      status: PhysicalDispositionStatus.purged,
      contentPurged: true,
      executedBy: operator.name,
      executedAt: now,
      updatedAt: now,
      error: '',
    );
    final receiptFile = File(p.join(
      File(pathWithin(root, purged.evidencePath!)).parent.path,
      'purge-receipt.json',
    ));
    final receipt = <String, Object?>{
      'schemaVersion': 'archive7.physical-purge-receipt/1',
      'requestId': purged.id,
      'unitId': purged.unitId,
      'purgedAt': now.toIso8601String(),
      'purgedBy': operator.name,
      'contentPurged': true,
      'recoveryBundleDestroyed': true,
      'originalEvidenceSha256': purged.evidenceSha256,
      'effect': 'managed-storage-unlink-not-secure-media-sanitization',
    };
    await writeJsonAtomic(receiptFile, receipt);
    final receiptHash =
        sha256.convert(await receiptFile.readAsBytes()).toString();
    database.transaction(() {
      database.updatePhysicalDisposition(purged);
      database.appendAudit(
        actor: operator.name,
        action: 'governance.physical_disposition_purged',
        subjectType: 'physical_disposition',
        subjectId: id,
        payload: {
          'unitId': purged.unitId,
          'evidenceSha256': purged.evidenceSha256,
          'purgeReceiptSha256': receiptHash,
          'recoveryBundleDestroyed': true,
        },
      );
    });
    return purged;
  }

  List<PhysicalDispositionRecord> records({String? unitId, int limit = 100}) =>
      database.physicalDispositions(unitId: unitId, limit: limit);

  PhysicalDispositionRecord? record(String id) =>
      database.physicalDispositionById(id);

  Future<bool> verifyEvidence(String id) async {
    final record = database.physicalDispositionById(id);
    if (record == null) return false;
    try {
      await _verifyEvidence(record);
      return true;
    } on Object {
      return false;
    }
  }

  Future<void> _verifyEvidence(PhysicalDispositionRecord record) async {
    if (record.evidencePath == null || record.evidenceSha256 == null) {
      throw StateError('Physical disposition evidence is missing');
    }
    final file = File(pathWithin(root, record.evidencePath!));
    if (!await file.exists() ||
        sha256.convert(await file.readAsBytes()).toString() !=
            record.evidenceSha256) {
      throw StateError('Physical disposition evidence hash mismatch');
    }
  }

  void _assertCurrent(PhysicalDispositionRecord record) {
    final assignment = database.assignmentForUnit(record.unitId);
    final policy =
        assignment == null ? null : database.policyById(assignment.policyId);
    final snapshot = jsonDecode(record.policySnapshotJson);
    if (assignment == null ||
        policy == null ||
        policy.permanent ||
        assignment.dueAt != record.dueAt ||
        snapshot is! Map ||
        snapshot['id'] != policy.id) {
      throw StateError('Retention policy or due date changed');
    }
    if (record.dueAt.isAfter(DateTime.now())) {
      throw StateError('Retention period has not expired');
    }
    if (_activeHolds(record.unitId).isNotEmpty) {
      throw StateError('Active legal hold blocks physical disposition');
    }
    if (_scopeFingerprint(_scope(record.unitId)) != record.scopeFingerprint) {
      throw StateError('Physical disposition scope changed');
    }
    _assertScopeEligible(_scope(record.unitId));
  }

  void _assertScopeEligible(List<ArchivalUnit> scope) {
    for (final unit in scope) {
      final assignment = database.assignmentForUnit(unit.id);
      final policy =
          assignment == null ? null : database.policyById(assignment.policyId);
      if (assignment == null ||
          policy == null ||
          policy.permanent ||
          assignment.dueAt == null ||
          assignment.dueAt!.isAfter(DateTime.now()) ||
          _activeHolds(unit.id).isNotEmpty) {
        throw StateError(
            'Every unit in physical disposition scope must be eligible: ${unit.id}');
      }
    }
  }

  void _assertApprovals(PhysicalDispositionRecord record) {
    if (record.approval1By == null ||
        record.approval2By == null ||
        record.approval1By == record.approval2By) {
      throw StateError('Two distinct administrator approvals are required');
    }
    final operators = database.operators();
    for (final id in [record.approval1By!, record.approval2By!]) {
      final operator = operators.where((item) => item.id == id).firstOrNull;
      if (operator == null ||
          !operator.active ||
          operator.role != ArchiveRole.admin) {
        throw StateError(
            'Physical disposition approver is no longer authorized');
      }
    }
  }

  void _assertNoOverlap(String unitId) {
    for (final request in database.dispositionRequests()) {
      if ((request.status == DispositionStatus.requested ||
              request.status == DispositionStatus.partiallyApproved ||
              request.status == DispositionStatus.approved) &&
          _scopesOverlap(request.unitId, unitId)) {
        throw StateError('An overlapping disposition request already exists');
      }
    }
    for (final physical in database.physicalDispositions(limit: 1000)) {
      if ((physical.status == PhysicalDispositionStatus.requested ||
              physical.status == PhysicalDispositionStatus.partiallyApproved ||
              physical.status == PhysicalDispositionStatus.approved ||
              physical.status == PhysicalDispositionStatus.recoveryWindow ||
              physical.status == PhysicalDispositionStatus.purging ||
              physical.status == PhysicalDispositionStatus.failed) &&
          _scopesOverlap(physical.unitId, unitId)) {
        throw StateError(
            'An overlapping physical disposition request already exists');
      }
    }
  }

  List<ArchivePackage> _managedPackagesForScope(List<ArchivalUnit> scope) {
    final result = <ArchivePackage>[];
    final seen = <String>{};
    for (final unit in scope) {
      for (final package in database.packagesForUnit(unit.id)) {
        if (seen.add(package.id)) result.add(package);
      }
    }
    return result;
  }

  List<ArchivePackage> _packagesForPurge(List<ArchivalUnit> scope) {
    final unitIds = scope.map((unit) => unit.id).toSet();
    final result = <ArchivePackage>[];
    final seen = <String>{};
    for (final unit in scope) {
      for (final package in database.packagesForUnit(unit.id)) {
        if (!seen.add(package.id)) continue;
        final manifestFile = File(package.manifestPath);
        if (!manifestFile.existsSync()) {
          throw StateError(
              'Managed package manifest is missing: ${package.id}');
        }
        final manifest = jsonDecode(manifestFile.readAsStringSync());
        if (manifest is! Map<String, dynamic>) {
          throw StateError(
              'Managed package manifest is invalid: ${package.id}');
        }
        final packageUnit = manifest['unitId'];
        final files = manifest['files'];
        final referenced = <String>{
          if (packageUnit is String) packageUnit,
          if (files is List)
            for (final file in files)
              if (file is Map && file['unitId'] is String)
                file['unitId'] as String,
        };
        if (referenced.isEmpty ||
            referenced.any((id) => !unitIds.contains(id))) {
          throw StateError(
              'Package ${package.id} mixes disposed and retained units');
        }
        result.add(package);
      }
    }
    return result;
  }

  Future<void> _deleteManagedObject(Bitstream bitstream) async {
    final primary = objects.fileFor(bitstream);
    if (await primary.exists()) {
      if (!await objects.verify(bitstream)) {
        throw StateError(
            'Refusing to delete unverified CAS object ${bitstream.sha256}');
      }
      await primary.delete();
      await syncDirectory(primary.parent);
    }
    for (final replica in database.replicas()) {
      final store = ArchiveObjectStore(Directory(replica.rootPath));
      final file = store.fileFor(bitstream);
      if (await file.exists()) {
        if (!await store.verify(bitstream)) {
          throw StateError(
              'Refusing to delete unverified replica object ${bitstream.sha256}');
        }
        await file.delete();
        await syncDirectory(file.parent);
      }
    }
    final quarantine = Directory(p.join(root.path, 'quarantine', 'objects'));
    if (await quarantine.exists()) {
      await for (final entity in quarantine.list(followLinks: false)) {
        if (entity is! File) continue;
        if ((await sha256.bind(entity.openRead()).single).toString() ==
            bitstream.sha256) {
          await entity.delete();
        }
      }
    }
  }

  void _revokeDipAccess(List<ArchivalUnit> scope) {
    final ids = scope.map((unit) => unit.id).toSet();
    for (final request in database.dipAccessRequests(includeClosed: true)) {
      if (!ids.contains(request.unitId)) continue;
      database.updateDipAccessRequest(DipAccessRequest(
        id: request.id,
        unitId: request.unitId,
        requestedBy: request.requestedBy,
        reason: request.reason,
        status: DipAccessStatus.revoked,
        createdAt: request.createdAt,
        watermark: request.watermark,
        requestedExpiresAt: request.requestedExpiresAt,
        approvedBy: request.approvedBy,
        approvedAt: request.approvedAt,
        rejectedReason: 'Physical disposition',
      ));
    }
  }

  void _setRetentionDisposed(List<ArchivalUnit> scope) {
    for (final unit in scope) {
      final assignment = database.assignmentForUnit(unit.id);
      if (assignment == null) continue;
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

  void _restoreRetention(List<ArchivalUnit> scope,
      {required bool restoreAccess}) {
    for (final unit in scope) {
      final assignment = database.assignmentForUnit(unit.id);
      if (assignment == null) continue;
      final holds = _activeHolds(unit.id);
      final status = !restoreAccess
          ? RetentionStatus.disposed
          : holds.isNotEmpty
              ? RetentionStatus.onHold
              : assignment.dueAt != null &&
                      !assignment.dueAt!.isAfter(DateTime.now())
                  ? RetentionStatus.eligible
                  : RetentionStatus.retained;
      database.upsertRetentionAssignment(RetentionAssignment(
        unitId: unit.id,
        policyId: assignment.policyId,
        triggerDate: assignment.triggerDate,
        dueAt: assignment.dueAt,
        status: status,
        assignedBy: assignment.assignedBy,
        assignedAt: assignment.assignedAt,
      ));
    }
  }

  List<LegalHold> _activeHolds(String unitId) {
    final ids = _scope(unitId).map((unit) => unit.id).toSet();
    return database
        .allLegalHolds(activeOnly: true)
        .where((hold) => ids.contains(hold.unitId))
        .toList(growable: false);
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

  bool _scopesOverlap(String first, String second) => _scope(first)
      .map((unit) => unit.id)
      .toSet()
      .intersection(_scope(second).map((unit) => unit.id).toSet())
      .isNotEmpty;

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
          },
      ],
    };
    return sha256.convert(utf8.encode(canonicalJson(material))).toString();
  }

  Map<String, Object?> _recoveryManifest(PhysicalDispositionRecord record,
      List<ArchivalUnit> scope, List<Bitstream> bitstreams) {
    return {
      'schemaVersion': 'archive7.physical-recovery/1',
      'requestId': record.id,
      'unitId': record.unitId,
      'scopeFingerprint': record.scopeFingerprint,
      'createdAt': DateTime.now().toUtc().toIso8601String(),
      'units': [
        for (final unit in scope)
          {
            ..._unitJson(unit),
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
                  'mime': object.mime,
                  'size': object.size,
                  'sha256': object.sha256,
                  'accessLevel': object.accessLevel.name,
                  'representations': [
                    for (final representation
                        in database.representationsForContent(object.id))
                      {
                        'id': representation.id,
                        'role': representation.role.name,
                        'bitstreamId': representation.bitstreamId,
                        'format': representation.format,
                        'sourceSha256': representation.sourceSha256,
                        'tool': representation.tool,
                        'validationState': representation.validationState.name,
                      },
                  ],
                },
            ],
          },
      ],
      'objects': [
        for (final bitstream in bitstreams)
          {
            'id': bitstream.id,
            'sha256': bitstream.sha256,
            'size': bitstream.size,
            'objectKey': bitstream.objectKey,
          },
      ],
    };
  }

  ArchiveRecoveryBundle _bundleFrom(PhysicalDispositionRecord record) {
    if (record.recoveryPath == null ||
        record.recoverySha256 == null ||
        record.recoveryKeyTarget == null) {
      throw StateError('Recovery bundle metadata is missing');
    }
    return ArchiveRecoveryBundle(
      path: record.recoveryPath!,
      sha256: record.recoverySha256!,
      keyTarget: record.recoveryKeyTarget!,
      manifest: const {},
    );
  }

  Future<void> _verifyBundle(ArchiveRecoveryBundle bundle) async {
    final file = File(bundle.path);
    if (!await file.exists() ||
        (await sha256.bind(file.openRead()).single).toString() !=
            bundle.sha256) {
      throw StateError('Recovery bundle is missing or changed');
    }
    if (!await _recoveryVault.hasKey(bundle.keyTarget)) {
      throw StateError('Recovery key is unavailable');
    }
  }

  Future<Directory> _privateDirectory(Directory directory) async {
    await directory.create(recursive: true);
    protectPrivatePathSync(directory);
    if (await FileSystemEntity.type(directory.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      throw const FileSystemException('Disposition directory is not regular');
    }
    return directory;
  }

  Map<String, Object?> _unitJson(ArchivalUnit unit) => {
        'id': unit.id,
        'archiveNumber': unit.archiveNumber,
        'title': unit.title,
        'description': unit.description,
        'accessLevel': unit.accessLevel.name,
        'parentId': unit.parentId,
        'level': unit.level.name,
        'createdAt': unit.createdAt.toUtc().toIso8601String(),
      };
}

extension _PhysicalDispositionCopy on PhysicalDispositionRecord {
  PhysicalDispositionRecord copyWith({
    PhysicalDispositionStatus? status,
    String? approval1By,
    DateTime? approval1At,
    String? approval2By,
    DateTime? approval2At,
    String? recoveryPath,
    String? recoverySha256,
    String? recoveryKeyTarget,
    String? evidencePath,
    String? evidenceSha256,
    DateTime? purgeAfter,
    bool? contentPurged,
    String? executedBy,
    DateTime? executedAt,
    String? error,
    DateTime? updatedAt,
  }) =>
      PhysicalDispositionRecord(
        id: id,
        unitId: unitId,
        reason: reason,
        recoveryDays: recoveryDays,
        policySnapshotJson: policySnapshotJson,
        dueAt: dueAt,
        scopeFingerprint: scopeFingerprint,
        restoreAccess: restoreAccess,
        requestedBy: requestedBy,
        requestedAt: requestedAt,
        status: status ?? this.status,
        createdAt: createdAt,
        updatedAt: updatedAt ?? this.updatedAt,
        approval1By: approval1By ?? this.approval1By,
        approval1At: approval1At ?? this.approval1At,
        approval2By: approval2By ?? this.approval2By,
        approval2At: approval2At ?? this.approval2At,
        recoveryPath: recoveryPath ?? this.recoveryPath,
        recoverySha256: recoverySha256 ?? this.recoverySha256,
        recoveryKeyTarget: recoveryKeyTarget ?? this.recoveryKeyTarget,
        evidencePath: evidencePath ?? this.evidencePath,
        evidenceSha256: evidenceSha256 ?? this.evidenceSha256,
        purgeAfter: purgeAfter ?? this.purgeAfter,
        contentPurged: contentPurged ?? this.contentPurged,
        executedBy: executedBy ?? this.executedBy,
        executedAt: executedAt ?? this.executedAt,
        error: error ?? this.error,
      );
}
