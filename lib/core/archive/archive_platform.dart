import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import 'archive_backup_service.dart';
import 'archive_audit_anchor_service.dart';
import 'archive_audit_export_service.dart';
import 'archive_audit_key_store.dart';
import 'archive_classification_service.dart';
import 'archive_compliance_service.dart';
import 'archive_content_intake_service.dart';
import 'archive_database.dart';
import 'archive_dip_service.dart';
import 'archive_governance_service.dart';
import 'archive_ingest_security.dart';
import 'archive_interoperability_service.dart';
import 'archive_maintenance_service.dart';
import 'archive_models.dart';
import 'archive_object_store.dart';
import 'archive_physical_disposition_service.dart';
import 'archive_professional_index_service.dart';
import 'archive_recovery_vault.dart';
import 'archive_support.dart';
import 'archive_standards_models.dart';
import 'archive_transform_service.dart';

class ArchiveAccessDeniedException implements Exception {
  const ArchiveAccessDeniedException(this.message);
  final String message;
  @override
  String toString() => 'ArchiveAccessDeniedException: $message';
}

class ArchiveCancelledException implements Exception {
  const ArchiveCancelledException([this.message = 'Archive task cancelled']);
  final String message;
  @override
  String toString() => message;
}

class ArchivePlatform extends ChangeNotifier {
  ArchivePlatform._(
    this.root,
    this._database,
    this._objectStore,
    this._ingestScanner,
    this._transformService,
    this._auditKeys,
    this._recoveryVault,
  ) {
    _maintenance = ArchiveMaintenanceService(
      root: root,
      database: _database,
      objects: _objectStore,
      actor: () => _actor,
      appendAudit: _appendMaintenanceAudit,
    );
    _backup = ArchiveBackupService(
      liveRoot: root,
      snapshotDatabase: (target) async {
        await _database.snapshotTo(target);
        return target;
      },
      relocateDatabase: ArchiveDatabase.relocatePackageRoots,
      verifyAuditChain: _verifyAuditChainFile,
    );
    _governance = ArchiveGovernanceService(
      root: root,
      database: _database,
      actor: () => _governanceActor,
    );
    _physicalDispositions = ArchivePhysicalDispositionService(
      root: root,
      database: _database,
      objects: _objectStore,
      governance: _governance,
      actor: () => _governanceActor,
      recoveryVault: _recoveryVault,
    );
    _contentIndex = ArchiveProfessionalIndexService(_database, _objectStore);
    _classifier = ArchiveClassificationService(_database);
    _contentIntake = ArchiveContentIntakeService(
      database: _database,
      contentIndex: _contentIndex,
      classifier: _classifier,
      ingest: _ingest,
    );
    _dipAccess = ArchiveDipService(database: _database, root: root);
    _interoperability = ArchiveInteroperabilityService(
      root: root,
      database: _database,
      objectStore: _objectStore,
    );
    _auditExports = ArchiveAuditExportService(
      database: _database,
      keyStore: _auditKeys,
      archiveRoot: root,
    );
    _auditAnchors = ArchiveAuditAnchorService(
      root: root,
      database: _database,
      keyStore: _auditKeys,
    );
    _compliance = ArchiveComplianceService(
      database: _database,
      governance: _governance,
      maintenance: _maintenance,
    );
  }

  final Directory root;
  final ArchiveDatabase _database;
  final ArchiveObjectStore _objectStore;
  final ArchiveIngestScanner _ingestScanner;
  final ArchiveTransformService _transformService;
  late final ArchiveMaintenanceService _maintenance;
  late final ArchiveBackupService _backup;
  late final ArchiveGovernanceService _governance;
  late final ArchivePhysicalDispositionService _physicalDispositions;
  late final ArchiveProfessionalIndexService _contentIndex;
  late final ArchiveClassificationService _classifier;
  late final ArchiveContentIntakeService _contentIntake;
  late final ArchiveDipService _dipAccess;
  late final ArchiveInteroperabilityService _interoperability;
  final ArchiveAuditKeyStore _auditKeys;
  final ArchiveRecoveryVault _recoveryVault;
  late final ArchiveAuditExportService _auditExports;
  late final ArchiveAuditAnchorService _auditAnchors;
  late final ArchiveComplianceService _compliance;
  Timer? _fixityTimer;
  Future<void> _writeTail = Future<void>.value();
  final Set<String> _cancelledTasks = <String>{};
  final Map<String, String> _taskActors = <String, String>{};
  late Organization _organization;
  late Repository _defaultRepository;
  List<Repository> _repositories = const [];
  List<Accession> _accessions = const [];
  List<ArchivalUnit> _units = const [];
  ArchiveRole _currentRole = ArchiveRole.admin;
  bool _ready = false;

  static Future<ArchivePlatform> open({
    Directory? dataDirectory,
    ArchiveIngestScanner? ingestScanner,
    ArchiveTransformService? transformService,
    ArchiveAuditKeyStore? auditKeyStore,
    ArchiveRecoveryVault? recoveryVault,
  }) async {
    final root = (dataDirectory ?? _defaultDataDirectory()).absolute;
    final database = ArchiveDatabase(root);
    final store = ArchiveObjectStore(root);
    final scanner = ingestScanner ?? ArchiveIngestScanner();
    final transformer = transformService ?? ArchiveTransformService();
    final auditKeys = auditKeyStore ?? ArchiveAuditKeyStore(root);
    final recovery = recoveryVault ?? ArchiveRecoveryVault();
    try {
      await database.open();
      final platform = ArchivePlatform._(
          root, database, store, scanner, transformer, auditKeys, recovery);
      await platform.initialize();
      return platform;
    } catch (_) {
      await database.close();
      rethrow;
    }
  }

  static Directory _defaultDataDirectory() {
    final home =
        Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'];
    final base = Platform.isWindows
        ? Platform.environment['LOCALAPPDATA'] ?? home
        : Platform.environment['XDG_DATA_HOME'] ??
            (home == null ? null : p.join(home, '.local', 'share'));
    return Directory(p.join(
        base ?? Directory.current.path, 'archive7', 'enterprise-archive'));
  }

  Organization get organization => _organization;
  List<Repository> get repositories =>
      List<Repository>.unmodifiable(_repositories);
  List<Accession> get accessions => List<Accession>.unmodifiable(_accessions);
  List<ArchivalUnit> get units => List<ArchivalUnit>.unmodifiable(_units);
  ArchiveRole get currentRole => _currentRole;
  bool get ready => _ready;

  Future<void> initialize() async {
    if (_ready) return;
    _database.ensureOrganization('我的组织');
    _organization = _database.organization;
    await _governance.ensureDefaultOperators();
    _defaultRepository = _database.ensureDefaultRepository();
    for (final bitstream in _database.allBitstreams()) {
      await _objectStore.migrateLayout(bitstream);
    }
    _currentRole = _database.loadRole();
    await _contentIntake.recoverInterruptedIntakes();
    _refresh();
    _ready = true;
    _database.appendAudit(
        actor: 'system',
        action: 'platform.initialize',
        subjectType: 'platform',
        subjectId: _organization.id);
    if (_database.getSetting('fixity.intervalDays') == null) {
      await _maintenance.configureSchedule(30);
    }
    _fixityTimer?.cancel();
    _fixityTimer = Timer.periodic(const Duration(hours: 1), (_) {
      unawaited(_runDueFixitySafely());
    });
    unawaited(_runDueFixitySafely());
    notifyListeners();
  }

  Future<void> _runDueFixitySafely() async {
    if (!_ready || _currentRole == ArchiveRole.reader) return;
    try {
      await _serialized(() async {
        if (_currentRole == ArchiveRole.reader) return null;
        return _maintenance.runDueFixity();
      });
      if (_ready) notifyListeners();
    } catch (error) {
      _database.appendAudit(
          actor: 'system',
          action: 'fixity.scheduler_failed',
          subjectType: 'organization',
          subjectId: _organization.id,
          payload: {'error': error.toString()});
    }
  }

  Future<void> setRole(ArchiveRole role) => _serialized(() => _setRole(role));

  Future<void> _setRole(ArchiveRole role) async {
    _requireReady();
    final previous = _currentRole;
    _database.transaction(() {
      _database.saveRole(role);
      _database.appendAudit(
          actor: previous.name,
          action: 'role.change',
          subjectType: 'organization',
          subjectId: _organization.id,
          payload: {'from': previous.name, 'to': role.name});
    });
    _currentRole = role;
    _refresh();
    notifyListeners();
  }

  Future<Repository> ensureDefaultRepository() async {
    _requireReady();
    _requireWriter('repository.create');
    _defaultRepository = _database.ensureDefaultRepository();
    _database.appendAudit(
        actor: _actor,
        action: 'repository.ensure',
        subjectType: 'repository',
        subjectId: _defaultRepository.id);
    _refresh();
    notifyListeners();
    return _defaultRepository;
  }

  Future<ArchiveMaintenanceStatus> maintenanceStatus() async {
    _requireReady();
    return _maintenance.status();
  }

  Future<void> configureFixitySchedule(int days) async {
    _requireReady();
    _requireWriter('fixity.schedule');
    await _serialized(() {
      _requireWriter('fixity.schedule');
      return _maintenance.configureSchedule(days);
    });
    notifyListeners();
  }

  Future<ArchiveFixityRun> runFixity({
    bool force = false,
    int limit = 1000,
    String? resumeRunId,
    bool Function()? shouldCancel,
    void Function(int done, int total)? onProgress,
  }) async {
    _requireReady();
    _requireWriter('fixity.run');
    final run = await _serialized(() {
      _requireWriter('fixity.run');
      return _maintenance.runFixity(
        force: force,
        limit: limit,
        resumeRunId: resumeRunId,
        shouldCancel: shouldCancel,
        onProgress: onProgress,
      );
    });
    _refresh();
    notifyListeners();
    return run;
  }

  Future<void> addReplica(String name, Directory replicaRoot) async {
    _requireReady();
    _requireWriter('replica.add');
    await _serialized(() {
      _requireWriter('replica.add');
      return _maintenance.addReplica(name, replicaRoot);
    });
    notifyListeners();
  }

  Future<void> setReplicaEnabled(String id, bool enabled) async {
    _requireReady();
    _requireWriter('replica.toggle');
    await _serialized(() {
      _requireWriter('replica.toggle');
      return _maintenance.setReplicaEnabled(id, enabled);
    });
    notifyListeners();
  }

  Future<void> removeReplica(String id) async {
    _requireReady();
    _requireWriter('replica.remove');
    await _serialized(() {
      _requireWriter('replica.remove');
      return _maintenance.removeReplica(id);
    });
    notifyListeners();
  }

  Future<void> replicatePending({
    bool Function()? shouldCancel,
    void Function(int done, int total)? onProgress,
  }) async {
    _requireReady();
    _requireWriter('replica.sync');
    try {
      await _serialized(() {
        _requireWriter('replica.sync');
        return _maintenance.replicatePending(
          shouldCancel: shouldCancel,
          onProgress: onProgress,
        );
      });
    } on ArchiveMaintenanceCancelledException {
      throw const ArchiveCancelledException();
    }
    notifyListeners();
  }

  Future<ArchiveBackupResult> createArchiveBackup(
    Directory destinationParent, {
    ArchiveBackupProgressCallback? progress,
    bool Function()? shouldCancel,
  }) async {
    _requireReady();
    _requireWriter('archive.backup');
    try {
      final result = await _serialized(() {
        _requireWriter('archive.backup');
        return _backup.createBackup(
          destinationParent,
          progress: progress,
          shouldCancel: shouldCancel,
        );
      });
      _database.insertPreservationReport(PreservationReport(
        id: newArchiveId('preservation-report'),
        kind: 'backup',
        subjectId: _organization.id,
        title: '档案库备份',
        status: 'completed',
        detailsJson: canonicalJson({
          'bundlePath': result.bundlePath,
          'fileCount': result.fileCount,
          'totalBytes': result.totalBytes,
        }),
        createdAt: DateTime.now().toUtc(),
      ));
      _appendMaintenanceAudit('archive.backup', 'organization',
          _organization.id, {'bundlePath': result.bundlePath});
      notifyListeners();
      return result;
    } on ArchiveBackupCancelledException {
      throw const ArchiveCancelledException();
    }
  }

  Future<ArchiveRestoreResult> restoreArchiveBackup(
    Directory bundle,
    Directory targetRoot, {
    ArchiveBackupProgressCallback? progress,
    bool Function()? shouldCancel,
  }) async {
    _requireReady();
    _requireWriter('archive.restore');
    try {
      final result = await _serialized(() {
        _requireWriter('archive.restore');
        return _backup.restoreBackup(
          bundle,
          targetRoot,
          progress: progress,
          shouldCancel: shouldCancel,
        );
      });
      _database.insertPreservationReport(PreservationReport(
        id: newArchiveId('preservation-report'),
        kind: 'restore',
        subjectId: _organization.id,
        title: '档案库恢复',
        status: 'completed',
        detailsJson: canonicalJson({'rootPath': result.rootPath}),
        createdAt: DateTime.now().toUtc(),
      ));
      _appendMaintenanceAudit('archive.restore', 'organization',
          _organization.id, {'rootPath': result.rootPath});
      notifyListeners();
      return result;
    } on ArchiveBackupCancelledException {
      throw const ArchiveCancelledException();
    }
  }

  List<ArchiveOperator> governanceOperators() {
    _requireReady();
    return _governance.operators();
  }

  ArchiveOperator currentGovernanceOperator() {
    _requireReady();
    return _governance.currentOperator();
  }

  Future<ArchiveOperator> createGovernanceOperator(
      String name, ArchiveRole role) async {
    _requireReady();
    if (_currentRole != ArchiveRole.admin) {
      throw const ArchiveAccessDeniedException(
          'Only administrators can create governance operators');
    }
    if (role == ArchiveRole.reader) {
      throw const ArchiveAccessDeniedException(
          'Governance operators cannot use the reader role');
    }
    return _serialized(() {
      if (_currentRole != ArchiveRole.admin) {
        throw const ArchiveAccessDeniedException(
            'Only administrators can create governance operators');
      }
      return _governance.createOperator(name, role);
    });
  }

  Future<void> setGovernanceOperatorActive(String id, bool active) async {
    _requireReady();
    if (_currentRole != ArchiveRole.admin) {
      throw const ArchiveAccessDeniedException(
          'Only administrators can change governance operators');
    }
    await _serialized(() {
      if (_currentRole != ArchiveRole.admin) {
        throw const ArchiveAccessDeniedException(
            'Only administrators can change governance operators');
      }
      return _governance.setOperatorActive(id, active);
    });
    notifyListeners();
  }

  Future<void> selectGovernanceOperator(String id) async {
    _requireReady();
    _requireWriter('governance.operator_select');
    final operator =
        _governance.operators().where((item) => item.id == id).firstOrNull;
    if (operator == null || !operator.active) {
      throw const FormatException('Operator is not active');
    }
    if (_currentRole != ArchiveRole.admin &&
        operator.role == ArchiveRole.admin) {
      throw const ArchiveAccessDeniedException(
          'Administrator operator selection requires administrator role');
    }
    await _serialized(() {
      _requireWriter('governance.operator_select');
      if (_currentRole != ArchiveRole.admin &&
          operator.role == ArchiveRole.admin) {
        throw const ArchiveAccessDeniedException(
            'Administrator operator selection requires administrator role');
      }
      return _governance.setCurrentOperator(id);
    });
    notifyListeners();
  }

  List<RetentionPolicy> retentionPolicies() {
    _requireReady();
    return _governance.policies();
  }

  RetentionAssignment? retentionAssignmentForUnit(String unitId) {
    _requireReady();
    _database.unitById(unitId,
        includeDisposed: true, accessLevels: _visibleLevels);
    return _governance.assignmentForUnit(unitId);
  }

  Future<RetentionPolicy> createRetentionPolicy({
    required String code,
    required String name,
    required RetentionTrigger trigger,
    required int years,
    required bool permanent,
  }) async {
    _requireReady();
    _requireWriter('governance.policy_create');
    final policy = await _serialized(() {
      _requireWriter('governance.policy_create');
      return _governance.createPolicy(
        code: code,
        name: name,
        trigger: trigger,
        years: years,
        permanent: permanent,
      );
    });
    notifyListeners();
    return policy;
  }

  Future<RetentionAssignment> assignRetentionPolicy(
    String unitId,
    String policyId, {
    DateTime? triggerDate,
  }) async {
    _requireReady();
    _requireWriter('governance.retention_assign');
    final assignment = await _serialized(() {
      _requireWriter('governance.retention_assign');
      return _governance.assignPolicy(
        unitId,
        policyId,
        triggerDate: triggerDate,
      );
    });
    notifyListeners();
    return assignment;
  }

  Future<RetentionEvent> recordRetentionEvent(
    String unitId,
    String eventType,
    DateTime occurredAt, {
    Map<String, Object?> details = const {},
  }) async {
    _requireReady();
    _requireWriter('governance.retention_event');
    final event = await _serialized(() {
      _requireWriter('governance.retention_event');
      return _governance.recordEvent(
        unitId,
        eventType,
        occurredAt,
        details: details,
      );
    });
    notifyListeners();
    return event;
  }

  List<RetentionEvent> retentionEventsForUnit(String unitId) {
    _requireReady();
    _database.unitById(unitId,
        includeDisposed: true, accessLevels: _visibleLevels);
    return _governance.eventsForUnit(unitId);
  }

  List<LegalHold> legalHoldsForUnit(String unitId) {
    _requireReady();
    _database.unitById(unitId,
        includeDisposed: true, accessLevels: _visibleLevels);
    return _governance.holdsForUnit(unitId);
  }

  Future<LegalHold> createLegalHold(String unitId, String reason) async {
    _requireReady();
    _requireWriter('governance.hold_create');
    final hold = await _serialized(() {
      _requireWriter('governance.hold_create');
      return _governance.createHold(unitId, reason);
    });
    notifyListeners();
    return hold;
  }

  Future<void> releaseLegalHold(String holdId, String reason) async {
    _requireReady();
    _requireWriter('governance.hold_release');
    await _serialized(() {
      _requireWriter('governance.hold_release');
      return _governance.releaseHold(holdId, reason);
    });
    notifyListeners();
  }

  List<GovernanceCandidate> governanceCandidates() {
    _requireReady();
    return _governance
        .candidates()
        .where(
            (candidate) => _visibleLevels.contains(candidate.unit.accessLevel))
        .toList(growable: false);
  }

  Future<DispositionRequest> requestDisposition(String unitId) async {
    _requireReady();
    _requireWriter('governance.disposition_request');
    final request = await _serialized(() {
      _requireWriter('governance.disposition_request');
      return _governance.requestDisposition(unitId);
    });
    notifyListeners();
    return request;
  }

  Future<DispositionRequest> approveDisposition(String requestId) async {
    _requireReady();
    _requireWriter('governance.disposition_approve');
    final request = await _serialized(() {
      _requireWriter('governance.disposition_approve');
      return _governance.approveDisposition(requestId);
    });
    notifyListeners();
    return request;
  }

  Future<DispositionRequest> rejectDisposition(
      String requestId, String reason) async {
    _requireReady();
    _requireWriter('governance.disposition_reject');
    final request = await _serialized(() {
      _requireWriter('governance.disposition_reject');
      return _governance.rejectDisposition(requestId, reason);
    });
    notifyListeners();
    return request;
  }

  Future<DispositionRequest> executeDisposition(String requestId) async {
    _requireReady();
    _requireWriter('governance.disposition_execute');
    final request = await _serialized(() {
      _requireWriter('governance.disposition_execute');
      return _governance.executeDisposition(requestId);
    });
    _refresh();
    notifyListeners();
    return request;
  }

  Future<PhysicalDispositionRecord> requestPhysicalDisposition(
    String unitId,
    String reason, {
    int recoveryDays = 7,
  }) =>
      _serialized(() async {
        _requireReady();
        _requireAdmin('governance.physical_disposition_request');
        final result = await _physicalDispositions.request(
          unitId,
          reason,
          recoveryDays: recoveryDays,
        );
        notifyListeners();
        return result;
      });

  Future<PhysicalDispositionRecord> approvePhysicalDisposition(String id) =>
      _serialized(() async {
        _requireReady();
        _requireAdmin('governance.physical_disposition_approve');
        final result = await _physicalDispositions.approve(id);
        notifyListeners();
        return result;
      });

  Future<PhysicalDispositionRecord> rejectPhysicalDisposition(
          String id, String reason) =>
      _serialized(() async {
        _requireReady();
        _requireAdmin('governance.physical_disposition_reject');
        final result = await _physicalDispositions.reject(id, reason);
        notifyListeners();
        return result;
      });

  Future<PhysicalDispositionRecord> preparePhysicalDisposition(String id) =>
      _serialized(() async {
        _requireReady();
        _requireAdmin('governance.physical_disposition_prepare');
        final result = await _physicalDispositions.prepare(id);
        _refresh();
        notifyListeners();
        return result;
      });

  Future<PhysicalDispositionRecord> recoverPhysicalDisposition(String id) =>
      _serialized(() async {
        _requireReady();
        _requireAdmin('governance.physical_disposition_recover');
        final result = await _physicalDispositions.recover(id);
        _refresh();
        notifyListeners();
        return result;
      });

  Future<PhysicalDispositionRecord> purgePhysicalDisposition(
    String id, {
    required String confirmationUnitId,
    required String confirmationPhrase,
  }) =>
      _serialized(() async {
        _requireReady();
        _requireAdmin('governance.physical_disposition_purge');
        final result = await _physicalDispositions.purge(
          id,
          confirmationUnitId: confirmationUnitId,
          confirmationPhrase: confirmationPhrase,
        );
        _refresh();
        notifyListeners();
        return result;
      });

  List<PhysicalDispositionRecord> physicalDispositions(
      {String? unitId, int limit = 100}) {
    _requireReady();
    final visibleUnitIds = _database
        .unitsFor(_organization.id,
            includeDisposed: true, accessLevels: _visibleLevels)
        .map((unit) => unit.id)
        .toSet();
    return _physicalDispositions
        .records(unitId: unitId, limit: limit)
        .where((record) => visibleUnitIds.contains(record.unitId))
        .toList(growable: false);
  }

  PhysicalDispositionRecord? physicalDisposition(String id) {
    _requireReady();
    final record = _physicalDispositions.record(id);
    if (record == null) return null;
    _database.unitById(record.unitId,
        includeDisposed: true, accessLevels: _visibleLevels);
    return record;
  }

  Future<bool> verifyPhysicalDispositionEvidence(String id) async {
    _requireReady();
    final record = _physicalDispositions.record(id);
    if (record == null) return false;
    _database.unitById(record.unitId,
        includeDisposed: true, accessLevels: _visibleLevels);
    return _physicalDispositions.verifyEvidence(id);
  }

  List<DispositionRequest> dispositionRequests({bool includeExecuted = false}) {
    _requireReady();
    final visibleUnitIds = _database
        .unitsFor(_organization.id,
            includeDisposed: true, accessLevels: _visibleLevels)
        .map((unit) => unit.id)
        .toSet();
    return _governance
        .dispositionRequests(includeExecuted: includeExecuted)
        .where((request) => visibleUnitIds.contains(request.unitId))
        .toList(growable: false);
  }

  Future<bool> verifyDispositionCertificate(String requestId) async {
    _requireReady();
    final request = _database.dispositionById(requestId);
    _database.unitById(request.unitId,
        includeDisposed: true, accessLevels: _visibleLevels);
    return _governance.verifyCertificate(requestId);
  }

  GovernanceReport governanceReport() {
    _requireReady();
    return _governance.report();
  }

  String exportEadDescription(String accessionId) {
    _requireReady();
    _database.accessionById(accessionId);
    return _interoperability.exportEadDescription(accessionId,
        accessLevels: _visibleLevels);
  }

  Future<InteroperabilityExportResult> exportStandardPackage(
    String accessionId,
    StandardPackageType type,
    Directory destinationParent,
  ) async {
    _requireReady();
    _requireWriter('interop.export');
    final result = await _serialized(() {
      _requireWriter('interop.export');
      return _interoperability.exportPackage(
          accessionId, type, destinationParent);
    });
    notifyListeners();
    return result;
  }

  Future<StandardPackageValidationResult> validateStandardPackage(
      Directory bundle, StandardPackageType type) async {
    _requireReady();
    return _interoperability.validatePackage(bundle, type);
  }

  Future<InteroperabilityImportResult> importStandardPackage(
    Directory bundle,
    StandardPackageType type,
    String repositoryId,
  ) async {
    _requireReady();
    _requireWriter('interop.import');
    final result = await _serialized(() {
      _requireWriter('interop.import');
      return _interoperability.importPackage(bundle, type, repositoryId);
    });
    _refresh();
    notifyListeners();
    return result;
  }

  List<InteroperabilityPackage> interoperabilityPackages({int limit = 100}) {
    _requireReady();
    return _database.interoperabilityPackages(limit: limit);
  }

  Future<Map<String, String>> auditKeyStatus() async {
    _requireReady();
    return _auditKeys.publicKeyStatus();
  }

  Map<String, Object?> auditChainSummary() {
    _requireReady();
    final events = _database.auditAll();
    return {
      'valid': _database.verifyAuditChain(),
      'head': events.isEmpty ? null : events.last.eventHash,
      'length': events.length,
    };
  }

  Future<AuditExportResult> exportAuditPackage(
      Directory destinationParent) async {
    _requireReady();
    _requireAdmin('audit.export');
    final result = await _serialized(() async {
      _requireAdmin('audit.export');
      final destination = p.normalize(destinationParent.absolute.path);
      if (p.equals(p.normalize(root.path), destination) ||
          p.isWithin(p.normalize(root.path), destination)) {
        throw const FormatException(
            'Audit package must be outside the archive root');
      }
      final events = _database.auditAll();
      return _auditExports.exportAudit(
        events: events,
        scopeType: AuditExportScope.organization,
        scopeId: _organization.id,
        destinationParent: destinationParent,
        actor: _governanceActor,
        retentionProof: (await _compliance.build(
          asOf: events.isEmpty ? null : events.last.createdAt,
        ))['retentionProof'] as Map<String, Object?>?,
      );
    });
    notifyListeners();
    return result;
  }

  Future<AuditVerificationResult> verifyAuditPackage(
    Directory directory, {
    String? trustedPublicKey,
  }) async {
    _requireReady();
    return _auditExports.verifyAuditExport(
      directory,
      trustedPublicKey: trustedPublicKey,
    );
  }

  Future<bool> verifyComplianceReport(
    Directory directory, {
    String? trustedPublicKey,
  }) async {
    _requireReady();
    return _auditExports.verifyComplianceReport(
      directory,
      trustedPublicKey: trustedPublicKey,
    );
  }

  Future<Map<String, Object?>> compliancePreview() async {
    _requireReady();
    return _compliance.build();
  }

  Future<ComplianceReportResult> generateComplianceReport(
      Directory destinationParent) async {
    _requireReady();
    _requireAdmin('compliance.report');
    final result = await _serialized(() async {
      _requireAdmin('compliance.report');
      final destination = p.normalize(destinationParent.absolute.path);
      if (p.equals(p.normalize(root.path), destination) ||
          p.isWithin(p.normalize(root.path), destination)) {
        throw const FormatException(
            'Compliance report must be outside the archive root');
      }
      final events = _database.auditAll();
      final details = await _compliance.build(
        asOf: events.isEmpty ? null : events.last.createdAt,
      );
      return _auditExports.generateComplianceReport(
        details: details,
        destinationParent: destinationParent,
        actor: _governanceActor,
      );
    });
    notifyListeners();
    return result;
  }

  Future<AuditAnchorRecord> anchorAuditChainFile(File anchorFile) async {
    _requireReady();
    _requireAdmin('audit.anchor');
    final summary = auditChainSummary();
    final result = await _serialized(() {
      _requireAdmin('audit.anchor');
      return _auditAnchors.anchorFile(
        organizationId: _organization.id,
        chainHead: summary['head'] as String,
        chainLength: summary['length'] as int,
        anchorFile: anchorFile,
      );
    });
    notifyListeners();
    return result;
  }

  Future<AuditAnchorRecord> anchorAuditChainHttps(
      String url, String? token) async {
    _requireReady();
    _requireAdmin('audit.anchor');
    final summary = auditChainSummary();
    final result = await _serialized(() {
      _requireAdmin('audit.anchor');
      return _auditAnchors.anchorHttps(
        organizationId: _organization.id,
        chainHead: summary['head'] as String,
        chainLength: summary['length'] as int,
        url: url,
        token: token,
      );
    });
    notifyListeners();
    return result;
  }

  Future<bool> verifyAuditAnchor(String anchorId, {String? token}) async {
    _requireReady();
    final record = _database.auditAnchorById(anchorId);
    if (record == null) throw StateError('Audit anchor not found');
    final valid = await _auditAnchors.verifyAnchor(record, token: token);
    notifyListeners();
    return valid;
  }

  List<AuditExportRecord> auditExports({int limit = 100}) {
    _requireReady();
    return _database.auditExports(limit: limit);
  }

  List<AuditAnchorRecord> auditAnchors({int limit = 100}) {
    _requireReady();
    return _database.auditAnchors(limit: limit);
  }

  List<ComplianceReportRecord> complianceReports({int limit = 100}) {
    _requireReady();
    return _database.complianceReports(limit: limit);
  }

  Future<ArchivePreflight> preflight(List<String> sources) async {
    _requireReady();
    try {
      final result = await _preflight(sources);
      _database.appendAudit(
          actor: _actor,
          action: 'preflight.run',
          subjectType: 'platform',
          subjectId: _organization.id,
          payload: {
            'sources': sources,
            'files': result.files.length,
            'totalBytes': result.totalBytes,
            'duplicates': result.duplicates,
            'warnings': result.warnings,
            'trustState': result.trustState.name,
            'blockingReasons': result.blockingReasons,
          });
      return result;
    } catch (error) {
      _database.appendAudit(
          actor: _actor,
          action: 'preflight.failed',
          subjectType: 'platform',
          subjectId: _organization.id,
          payload: {'sources': sources, 'error': error.toString()});
      rethrow;
    }
  }

  Future<ArchiveIngestResult> ingest(
    ArchiveIngestRequest request, {
    String? taskId,
    bool Function()? shouldCancel,
    void Function(ArchiveProgress)? onProgress,
  }) =>
      _serialized(() => _ingest(
            request,
            taskId: taskId,
            shouldCancel: shouldCancel,
            onProgress: onProgress,
          ));

  Future<ArchiveIngestResult> _ingest(
    ArchiveIngestRequest request, {
    String? taskId,
    bool Function()? shouldCancel,
    void Function(ArchiveProgress)? onProgress,
  }) async {
    _requireReady();
    _requireWriter('archive.ingest');
    _validateIngestRequest(request);
    _database.repositoryById(request.repositoryId);
    if (taskId != null) {
      if (_taskActors.containsKey(taskId)) {
        throw StateError('Archive task already running');
      }
      _taskActors[taskId] = request.actor;
    }
    final packageId = newArchiveId('aip');
    final accessionId = newArchiveId('accession');
    final createdAt = DateTime.now().toUtc();
    final staging = Directory(p.join(root.path, 'staging', packageId));
    final temporaryPackage =
        Directory(p.join(root.path, 'packages', '.$packageId.tmp'));
    final packageRoot = Directory(p.join(root.path, 'packages', packageId));
    var databaseCommitted = false;
    try {
      _checkCancelled(taskId, shouldCancel);
      onProgress?.call(const ArchiveProgress(
          stage: 'preflight',
          completedBytes: 0,
          totalBytes: 0,
          message: '正在预检'));
      final preflight = await _preflight([request.source]);
      if (preflight.files.isEmpty) {
        throw const FormatException('No regular files to ingest');
      }
      if (preflight.blocked) {
        throw StateError(
            'Trusted ingest blocked: ${preflight.blockingReasons.join('; ')}');
      }
      if (preflight.degraded && !request.acknowledgeDegraded) {
        throw StateError('Ingest requires acknowledgement of degraded checks');
      }
      if (request.requireAntivirus && !preflight.antivirusScanned) {
        throw StateError('Antivirus scan is required but was not completed');
      }
      final totalBytes = preflight.totalBytes;
      final plans =
          _buildUnitPlans(preflight.files, request, accessionId, createdAt);
      final repository = _database.repositoryById(request.repositoryId);
      _database.transaction(() {
        final numbers = <String, String>{};
        for (final plan in plans) {
          final number = _database.allocateArchiveNumber(
              repositoryId: repository.id,
              level: plan.unit.level,
              code: plan.code,
              parentNumber: plan.unit.parentId == null
                  ? null
                  : numbers[plan.unit.parentId]);
          numbers[plan.unit.id] = number;
          plan.unit = _withArchiveNumber(plan.unit, number);
        }
      });
      await staging.create(recursive: true);
      var copiedBytes = 0;
      for (final file in preflight.files) {
        _checkCancelled(taskId, shouldCancel);
        final completedBefore = copiedBytes;
        final staged =
            File(pathWithin(staging, 'content/${file.relativePath}'));
        await copyFileStream(File(file.path), staged,
            onProgress: (done, total) {
          onProgress?.call(ArchiveProgress(
              stage: 'staging',
              completedBytes: completedBefore + done,
              totalBytes: totalBytes,
              message: '正在暂存 ${file.relativePath}'));
        });
        copiedBytes += file.size;
        _checkCancelled(taskId, shouldCancel);
      }
      onProgress?.call(ArchiveProgress(
          stage: 'assess',
          completedBytes: copiedBytes,
          totalBytes: totalBytes,
          message: '正在检测暂存字节的格式与安全风险'));
      final stagedScan = await _ingestScanner.scanFiles([
        for (final file in preflight.files)
          File(pathWithin(staging, 'content/${file.relativePath}')),
      ]);
      if (stagedScan.infected) {
        throw StateError(
            'Trusted ingest blocked: malware detected in staged bytes');
      }
      if (request.requireAntivirus && !stagedScan.avScanned) {
        throw StateError(
            'Antivirus scan is required but staged bytes were not scanned');
      }
      final stagedSecurity = <String, ArchiveFileSecurity>{
        for (final item in stagedScan.files)
          p.normalize(item.file.absolute.path): item,
      };
      await writeJsonAtomic(File(p.join(staging.path, 'manifest.json')), {
        'schemaVersion': '1',
        'packageId': packageId,
        'type': 'sip',
        'accessionId': accessionId,
        'createdAt': createdAt.toIso8601String(),
        'files': [
          for (final file in preflight.files)
            {
              'relativePath': file.relativePath,
              'name': p.posix.basename(file.relativePath),
              'size': file.size,
              'sha256': file.sha256,
              'storagePath': 'content/${file.relativePath}'
            }
        ],
      });
      await writeJsonAtomic(
          File(p.join(staging.path, 'metadata.json')),
          _metadataDocument(request, _organization, repository, packageId,
              accessionId, plans, createdAt));
      final bitstreams = <String, Bitstream>{};
      final objects = <ContentObject>[];
      final representations = <Representation>[];
      final representationEvents = <RepresentationEvent>[];
      final representationsByContent = <String, List<Representation>>{};
      final stagedByContent = <String, File>{};
      final manifestFiles = <Map<String, Object?>>[];
      final transformWarnings = <String>[];
      var storedBytes = 0;
      for (final file in preflight.files) {
        _checkCancelled(taskId, shouldCancel);
        _rejectSymlinkAncestors(file.path);
        if (await FileSystemEntity.type(file.path, followLinks: false) !=
            FileSystemEntityType.file) {
          throw const FormatException('Source changed after preflight');
        }
        final staged =
            File(pathWithin(staging, 'content/${file.relativePath}'));
        final bitstream =
            await _objectStore.put(staged, onProgress: (done, total) {
          onProgress?.call(ArchiveProgress(
              stage: 'storing',
              completedBytes: storedBytes + done,
              totalBytes: totalBytes,
              message: '正在写入内容寻址存储'));
        });
        if (bitstream.sha256 != file.sha256 || bitstream.size != file.size) {
          throw const FormatException('Source changed after preflight');
        }
        bitstreams[bitstream.sha256] = bitstream;
        storedBytes += file.size;
        final plan = _planForFile(plans, file.relativePath);
        final assessment =
            _assessmentFromSecurity(stagedSecurity[p.normalize(staged.path)]!);
        final content = ContentObject(
            id: newArchiveId('content'),
            unitId: plan.unit.id,
            name: p.posix.basename(file.relativePath),
            mime: assessment.mime,
            size: file.size,
            sha256: file.sha256,
            createdAt: createdAt,
            accessLevel: request.accessLevel,
            assessment: assessment);
        final original = Representation(
            id: newArchiveId('representation'),
            contentId: content.id,
            role: RepresentationRole.original,
            bitstreamId: bitstream.id,
            format: assessment.mime,
            createdAt: createdAt,
            sourceSha256: content.sha256,
            tool: 'archive7-ingest',
            validationState: ArchiveValidationState.notRequired,
            detailsJson: canonicalJson({
              'strategy': 'original',
              'formatId': assessment.formatId,
            }));
        objects.add(content);
        stagedByContent[content.id] = staged;
        representations.add(original);
        representationsByContent[content.id] = [original];
        representationEvents.add(RepresentationEvent(
            id: newArchiveId('representation-event'),
            contentId: content.id,
            representationId: original.id,
            action: 'created',
            detailsJson: original.detailsJson,
            createdAt: createdAt));
        manifestFiles.add({
          'relativePath': file.relativePath,
          'name': content.name,
          'size': file.size,
          'sha256': file.sha256,
          'unitId': plan.unit.id,
          'contentId': content.id,
          'accessLevel': request.accessLevel.name,
          'representations': <Map<String, Object?>>[],
        });
      }
      for (final object in objects) {
        _checkCancelled(taskId, shouldCancel);
        final workspace =
            Directory(p.join(staging.path, 'representations', object.id));
        final outcome = await _createRepresentations(
          content: object,
          source: stagedByContent[object.id]!,
          workspace: workspace,
          existing: representationsByContent[object.id]!,
          bitstreams: bitstreams,
          representations: representations,
          events: representationEvents,
          warnings: transformWarnings,
          createdAt: createdAt,
          shouldCancel: shouldCancel,
        );
        final fileManifest =
            manifestFiles.firstWhere((item) => item['contentId'] == object.id);
        fileManifest['representations'] = [
          for (final representation in representationsByContent[object.id]!)
            _representationManifest(representation, bitstreams),
        ];
        if (outcome.derivatives.isNotEmpty) {
          onProgress?.call(ArchiveProgress(
              stage: 'representations',
              completedBytes: storedBytes,
              totalBytes: totalBytes,
              message:
                  '已生成 ${object.name} 的 ${outcome.derivatives.length} 个表示'));
        }
      }
      final finalAssessments =
          objects.map((object) => object.assessment!).toList(growable: false);
      final finalTrust = stagedScan.infected
          ? ArchiveTrustState.blocked
          : (stagedScan.avScanned &&
                  finalAssessments.every(
                      (item) => item.trustState == ArchiveTrustState.verified))
              ? ArchiveTrustState.verified
              : ArchiveTrustState.degraded;
      final ingestWarnings = <String>{
        ...preflight.warnings,
        ...stagedScan.warnings,
        ...transformWarnings,
      }.toList(growable: false);
      _checkCancelled(taskId, shouldCancel);
      onProgress?.call(ArchiveProgress(
          stage: 'packaging',
          completedBytes: totalBytes,
          totalBytes: totalBytes,
          message: '正在生成 AIP'));
      await temporaryPackage.create(recursive: true);
      for (final bitstream in bitstreams.values) {
        _checkCancelled(taskId, shouldCancel);
        await copyFileStream(_objectStore.fileFor(bitstream),
            File(p.join(temporaryPackage.path, 'objects', bitstream.sha256)));
      }
      final manifest = <String, Object?>{
        'schemaVersion': 2,
        'packageId': packageId,
        'type': 'aip',
        'accessionId': accessionId,
        'createdAt': createdAt.toIso8601String(),
        'objects': [
          for (final bitstream in bitstreams.values)
            {
              'sha256': bitstream.sha256,
              'size': bitstream.size,
              'representations': [
                for (final representation in representations
                    .where((item) => item.bitstreamId == bitstream.id))
                  {
                    'contentId': representation.contentId,
                    'role': representation.role.name,
                    'format': representation.format,
                    'sourceSha256': representation.sourceSha256,
                    'tool': representation.tool,
                    'validationState': representation.validationState.name,
                  },
              ],
            },
        ],
        'files': manifestFiles,
      };
      await writeJsonAtomic(
          File(p.join(temporaryPackage.path, 'manifest.json')), manifest);
      await writeJsonAtomic(
          File(p.join(temporaryPackage.path, 'metadata.json')),
          _metadataDocument(request, _organization, repository, packageId,
              accessionId, plans, createdAt));
      await writeJsonAtomic(
          File(p.join(temporaryPackage.path, 'reports', 'ingest.json')), {
        'schemaVersion': '1',
        'trustState': finalTrust.name,
        'antivirusScanned': stagedScan.avScanned,
        'warnings': ingestWarnings,
        'assessments': [
          for (final assessment in finalAssessments) assessment.toJson(),
        ],
      });
      final initialReport = await _verifyAipRoot(temporaryPackage, packageId);
      if (!initialReport.valid) {
        throw StateError(
            'AIP validation failed: ${initialReport.errors.join('; ')}');
      }
      await writeJsonAtomic(
          File(p.join(temporaryPackage.path, 'validation.json')),
          _reportJson(initialReport));
      _checkCancelled(taskId, shouldCancel);
      await Directory(p.join(root.path, 'packages')).create(recursive: true);
      await temporaryPackage.rename(packageRoot.path);
      _database.transaction(() {
        _database.insertAccession(Accession(
            id: accessionId,
            repositoryId: repository.id,
            title: request.accessionTitle,
            source: request.sourceLabel ?? request.source,
            status: AccessionStatus.ingested,
            createdAt: createdAt,
            createdBy: request.actor));
        for (final plan in plans) {
          _database.insertUnit(plan.unit);
        }
        for (final object in objects) {
          _database.insertContent(object);
        }
        for (final bitstream in bitstreams.values) {
          _database.insertBitstream(bitstream);
        }
        for (final representation in representations) {
          _database.insertRepresentation(representation);
        }
        for (final event in representationEvents) {
          _database.insertRepresentationEvent(event);
        }
        _database.insertPreservationReport(PreservationReport(
          id: newArchiveId('preservation-report'),
          kind: 'ingest',
          subjectId: accessionId,
          title: '可信入库与保存表示',
          status: finalTrust.name,
          detailsJson: canonicalJson({
            'trustState': finalTrust.name,
            'antivirusScanned': stagedScan.avScanned,
            'warnings': ingestWarnings,
            'assessments': [
              for (final assessment in finalAssessments) assessment.toJson(),
            ],
          }),
          createdAt: createdAt,
        ));
        _insertRequestMetadata(request, plans);
        final package = ArchivePackage(
            id: packageId,
            accessionId: accessionId,
            type: ArchivePackageType.aip,
            rootPath: packageRoot.path,
            manifestPath: File(p.join(packageRoot.path, 'manifest.json')).path,
            status: ArchiveJobStatus.completed,
            createdAt: createdAt);
        _database.insertPackage(package);
        _database.insertValidationReport(initialReport);
        _database.appendAudit(
            actor: request.actor,
            action: 'archive.ingest',
            subjectType: 'accession',
            subjectId: accessionId,
            payload: {
              'packageId': packageId,
              'repositoryId': repository.id,
              'fileCount': objects.length,
              'totalBytes': totalBytes,
              'trustState': finalTrust.name,
              'representationCount': representations.length,
              'taskId': taskId
            });
      });
      databaseCommitted = true;
      _refresh();
      final effectiveWarnings = <String>[...ingestWarnings];
      if (request.retention.trim().isNotEmpty) {
        try {
          await _governance.applyRetentionSuggestion(
              plans.first.unit.id, request.retention);
        } catch (error) {
          effectiveWarnings.add('Retention assignment failed: $error');
        }
      }
      onProgress?.call(ArchiveProgress(
          stage: 'completed',
          completedBytes: totalBytes,
          totalBytes: totalBytes,
          message: '入库完成'));
      notifyListeners();
      return ArchiveIngestResult(
          package: _database.packageById(packageId),
          units: plans.map((plan) => plan.unit).toList(),
          objects: objects,
          report: initialReport,
          trustState: finalTrust,
          warnings: effectiveWarnings);
    } catch (error) {
      final cancelled = error is ArchiveCancelledException;
      _database.appendAudit(
          actor: request.actor,
          action: cancelled ? 'archive.cancelled' : 'archive.failed',
          subjectType: 'accession',
          subjectId: accessionId,
          payload: {
            'packageId': packageId,
            'taskId': taskId,
            'error': error.toString()
          });
      if (!databaseCommitted && await packageRoot.exists()) {
        await packageRoot.delete(recursive: true);
      }
      rethrow;
    } finally {
      if (await staging.exists()) await staging.delete(recursive: true);
      if (await temporaryPackage.exists()) {
        await temporaryPackage.delete(recursive: true);
      }
      if (taskId != null) {
        _cancelledTasks.remove(taskId);
        _taskActors.remove(taskId);
      }
    }
  }

  void cancel(String taskId) {
    _cancelledTasks.add(taskId);
    if (_ready) {
      _database.appendAudit(
          actor: _taskActors[taskId] ?? _actor,
          action: 'archive.cancel',
          subjectType: 'task',
          subjectId: taskId);
    }
  }

  Future<ValidationReport> verifyPackage(String packageId) async {
    _requireReady();
    final package = _database.packageById(packageId);
    final ValidationReport report;
    if (package.type != ArchivePackageType.aip) {
      report = ValidationReport(
          id: newArchiveId('validation'),
          packageId: packageId,
          valid: false,
          fileCount: 0,
          totalBytes: 0,
          errors: const ['Package is not an AIP'],
          createdAt: DateTime.now().toUtc());
    } else {
      final expectedRoot =
          p.normalize(p.join(root.path, 'packages', packageId));
      if (p.normalize(package.rootPath) != expectedRoot) {
        report = ValidationReport(
            id: newArchiveId('validation'),
            packageId: packageId,
            valid: false,
            fileCount: 0,
            totalBytes: 0,
            errors: const ['Package root does not match its identifier'],
            createdAt: DateTime.now().toUtc());
      } else {
        report = await _verifyAipRoot(Directory(package.rootPath), packageId);
      }
    }
    _database.transaction(() {
      _database.insertValidationReport(report);
      _database.updatePackageStatus(packageId,
          report.valid ? ArchiveJobStatus.completed : ArchiveJobStatus.failed);
      _database.appendAudit(
          actor: _actor,
          action: 'package.verify',
          subjectType: 'package',
          subjectId: packageId,
          payload: {
            'valid': report.valid,
            'fileCount': report.fileCount,
            'totalBytes': report.totalBytes,
            'errors': report.errors
          });
    });
    _refresh();
    notifyListeners();
    return report;
  }

  Future<List<String>> discoverContentScanners() async {
    _requireReady();
    return _contentIntake.scannerDevices();
  }

  Future<ContentIntakeRecord> importEmailContent(
    File file,
    ArchiveContentIntakeOptions options, {
    String? taskId,
    bool Function()? shouldCancel,
    void Function(ArchiveProgress)? onProgress,
  }) =>
      _serialized(() async {
        _requireWriter('content.intake');
        final result = await _contentIntake.importEmail(
          file,
          _intakeOptions(options),
          taskId: taskId,
          shouldCancel: shouldCancel,
          onProgress: onProgress,
        );
        notifyListeners();
        return result;
      });

  Future<ContentIntakeRecord> importOaContent(
    Directory package,
    ArchiveContentIntakeOptions options, {
    String? taskId,
    bool Function()? shouldCancel,
    void Function(ArchiveProgress)? onProgress,
  }) =>
      _serialized(() async {
        _requireWriter('content.intake');
        final result = await _contentIntake.importOa(
          package,
          _intakeOptions(options),
          taskId: taskId,
          shouldCancel: shouldCancel,
          onProgress: onProgress,
        );
        notifyListeners();
        return result;
      });

  Future<ContentIntakeRecord> captureScannerContent(
    String device,
    ArchiveContentIntakeOptions options, {
    required int dpi,
    required ScanColorMode mode,
    required ScanOutputFormat format,
    String? taskId,
    bool Function()? shouldCancel,
    void Function(ArchiveProgress)? onProgress,
  }) =>
      _serialized(() async {
        _requireWriter('content.intake');
        final result = await _contentIntake.captureScan(
          device,
          _intakeOptions(options),
          dpi: dpi,
          mode: mode,
          format: format,
          taskId: taskId,
          shouldCancel: shouldCancel,
          onProgress: onProgress,
        );
        notifyListeners();
        return result;
      });

  Future<ContentIntakeRecord> importScannedFiles(
    List<File> files,
    ArchiveContentIntakeOptions options, {
    String? taskId,
    bool Function()? shouldCancel,
    void Function(ArchiveProgress)? onProgress,
  }) =>
      _serialized(() async {
        _requireWriter('content.intake');
        final result = await _contentIntake.importScanFiles(
          files,
          _intakeOptions(options),
          taskId: taskId,
          shouldCancel: shouldCancel,
          onProgress: onProgress,
        );
        notifyListeners();
        return result;
      });

  List<ContentIntakeRecord> contentIntakes({
    ContentSourceType? sourceType,
    ContentIntakeStatus? status,
    int limit = 100,
  }) {
    _requireReady();
    final records = _database.contentIntakes(
      sourceType: sourceType,
      status: status,
      limit: limit,
    );
    if (_currentRole != ArchiveRole.reader) return records;
    final visible = _units.map((unit) => unit.id).toSet();
    return records
        .where((record) => record.unitIds.any(visible.contains))
        .map(_redactIntake)
        .toList(growable: false);
  }

  ContentIntakeRecord? contentIntakeById(String id) {
    _requireReady();
    final record = _database.contentIntakeById(id);
    if (record == null) return null;
    if (_currentRole != ArchiveRole.reader) return record;
    final visible = _units.map((unit) => unit.id).toSet();
    return record.unitIds.any(visible.contains) ? _redactIntake(record) : null;
  }

  List<ClassificationSuggestion> classificationSuggestions({
    String? unitId,
    String? intakeId,
    ClassificationSuggestionStatus? status,
    int limit = 100,
  }) {
    _requireReady();
    return _database.classificationSuggestions(
      unitId: unitId,
      intakeId: intakeId,
      status: status,
      accessLevels: _visibleLevels,
      limit: limit,
    );
  }

  ClassificationSuggestion? classificationSuggestionById(String id) {
    _requireReady();
    return _database.classificationSuggestionById(
      id,
      accessLevels: _visibleLevels,
    );
  }

  Future<List<ClassificationSuggestion>> regenerateClassificationSuggestions(
      String? unitId) async {
    _requireReady();
    return _serialized(() async {
      _requireWriter('classification.generate');
      final units = unitId == null
          ? _database.unitsFor(_organization.id, accessLevels: _visibleLevels)
          : _visibleUnitScope(unitId);
      final generated = <ClassificationSuggestion>[];
      for (final unit
          in units.where((item) => item.level == ArchivalLevel.item)) {
        generated.add(await _classifier.generateForUnit(unit));
      }
      _database.appendAudit(
        actor: _actor,
        action: 'classification.generate',
        subjectType: 'organization',
        subjectId: _organization.id,
        payload: {'unitId': unitId, 'suggestions': generated.length},
      );
      notifyListeners();
      return List.unmodifiable(generated);
    });
  }

  Future<ClassificationSuggestion> reviewClassificationSuggestion(
    String suggestionId, {
    required bool accept,
    String? title,
    String? category,
    List<String>? keywords,
    AccessLevel? accessLevel,
    String? note,
  }) =>
      _serialized(() async {
        _requireWriter('classification.review');
        final result = await _classifier.review(
          suggestionId: suggestionId,
          accept: accept,
          actorRole: _currentRole,
          actor: _governanceActor,
          title: title,
          category: category,
          keywords: keywords,
          accessLevel: accessLevel,
          note: note,
        );
        _refresh();
        notifyListeners();
        return result;
      });

  ArchiveContentIntakeOptions _intakeOptions(
          ArchiveContentIntakeOptions options) =>
      ArchiveContentIntakeOptions(
        repositoryId: options.repositoryId,
        actor: _governanceActor,
        fondsCode: options.fondsCode,
        seriesCode: options.seriesCode,
        accessLevel: options.accessLevel,
        acknowledgeDegraded: options.acknowledgeDegraded,
        requireAntivirus: options.requireAntivirus,
        title: options.title,
        description: options.description,
        creator: options.creator,
        date: options.date,
        keywords: options.keywords,
      );

  ContentIntakeRecord _redactIntake(ContentIntakeRecord record) {
    final visible = _units.map((unit) => unit.id).toSet();
    final visibleIds =
        record.unitIds.where(visible.contains).toList(growable: false);
    final visibleUnit =
        _units.where((unit) => visibleIds.contains(unit.id)).firstOrNull;
    return ContentIntakeRecord(
      id: record.id,
      sourceType: record.sourceType,
      sourceRef: 'redacted',
      title: visibleUnit?.title ?? '内容接入记录',
      status: record.status,
      proofJson: '{}',
      proofSha256: '',
      unitIdsJson: canonicalJson(visibleIds),
      objectIdsJson: '[]',
      error: '',
      createdAt: record.createdAt,
      createdBy: record.createdBy,
    );
  }

  Future<ContentIndexRun> indexProfessionalContent(
    String? unitId, {
    bool force = false,
    bool Function()? shouldCancel,
    void Function(ContentIndexProgress)? onProgress,
  }) =>
      _serialized(() async {
        _requireWriter('archive.content_index');
        final units = unitId == null
            ? _database.unitsFor(_organization.id, accessLevels: _visibleLevels)
            : _visibleUnitScope(unitId);
        final content = <ContentObject>[
          for (final unit in units) ..._database.contentForUnit(unit.id),
        ];
        final run = await _contentIndex.index(
          content,
          force: force,
          shouldCancel: shouldCancel,
          onProgress: onProgress,
        );
        _database.appendAudit(
          actor: _actor,
          action: 'archive.content_index',
          subjectType: 'organization',
          subjectId: _organization.id,
          payload: {
            'unitId': unitId,
            'total': run.total,
            'indexed': run.indexed,
            'unchanged': run.unchanged,
            'skipped': run.skipped,
            'failed': run.failed,
          },
        );
        notifyListeners();
        return run;
      });

  int get indexedProfessionalContentCount =>
      _database.indexedContentCount(accessLevels: _visibleLevels);

  List<ArchivalUnit> _visibleUnitScope(String unitId) {
    final unit = _database.unitById(unitId, accessLevels: _visibleLevels);
    final all = _database.unitsFor(_organization.id,
        accessionId: unit.accessionId, accessLevels: _visibleLevels);
    return all
        .where((candidate) =>
            candidate.id == unitId || _isDescendant(candidate, unitId, all))
        .toList(growable: false);
  }

  Future<List<ArchiveSearchResult>> search(String query) async {
    _requireReady();
    final normalized = query.trim();
    final units = normalized.isEmpty
        ? _database.unitsFor(_organization.id, accessLevels: _visibleLevels)
        : _database.searchUnits(normalized, _visibleLevels);
    final results = <ArchiveSearchResult>[];
    final lower = normalized.toLowerCase();
    for (final unit in units) {
      final metadata = _database.metadataFor(_organization.id, 'unit', unit.id);
      final content = _database.contentForUnit(unit.id);
      final matched = <String>[
        unit.title,
        unit.description,
        unit.archiveNumber,
        ...metadata.map((item) => item.value),
        ...content.map((item) => item.name),
      ].where((text) => text.toLowerCase().contains(lower)).toList();
      results.add(ArchiveSearchResult(
          unit: unit,
          objectCount: content.length,
          matchedText: matched.join(' · ')));
    }
    _database.appendAudit(
        actor: _actor,
        action: 'archive.search',
        subjectType: 'organization',
        subjectId: _organization.id,
        payload: {'query': query, 'results': results.length});
    return results;
  }

  Future<List<ArchiveSearchResult>> searchProfessionalContent(
      String query) async {
    _requireReady();
    final rows = _database.searchContent(query, _visibleLevels);
    final byUnit = <String, List<Map<String, Object?>>>{};
    for (final row in rows) {
      final unitId = row['unit_id']?.toString();
      if (unitId != null) byUnit.putIfAbsent(unitId, () => []).add(row);
    }
    final results = <ArchiveSearchResult>[];
    for (final entry in byUnit.entries) {
      final unit = _database.unitById(entry.key, accessLevels: _visibleLevels);
      results.add(ArchiveSearchResult(
        unit: unit,
        objectCount: entry.value.length,
        matchedText: entry.value
            .map((row) =>
                row['snippet']?.toString() ?? row['name']?.toString() ?? '')
            .join(' · '),
      ));
    }
    return results;
  }

  Future<DipAccessRequest> requestDipAccess(
    String unitId,
    String reason, {
    String? watermark,
    DateTime? expiresAt,
  }) =>
      _serialized(() {
        _database.unitById(unitId, accessLevels: _visibleLevels);
        return _dipAccess.requestAccess(
          unitId,
          _governanceActor,
          reason,
          watermark: watermark,
          expiresAt: expiresAt,
        );
      });

  Future<DipAccessRequest> approveDipAccess(String requestId) async {
    _requireReady();
    _requireWriter('dip.access.approve');
    final request = await _serialized(() {
      _requireWriter('dip.access.approve');
      return _dipAccess.approveAccess(requestId, _governanceActor);
    });
    notifyListeners();
    return request;
  }

  Future<DipAccessRequest> rejectDipAccess(
      String requestId, String reason) async {
    _requireReady();
    _requireWriter('dip.access.reject');
    final request = await _serialized(() {
      _requireWriter('dip.access.reject');
      return _dipAccess.rejectAccess(requestId, _governanceActor, reason);
    });
    notifyListeners();
    return request;
  }

  Future<DipAccessRequest> revokeDipAccess(String requestId) async {
    _requireReady();
    _requireWriter('dip.access.revoke');
    final request = await _serialized(() {
      _requireWriter('dip.access.revoke');
      return _dipAccess.revokeAccess(requestId, _governanceActor);
    });
    notifyListeners();
    return request;
  }

  List<DipAccessRequest> dipAccessRequests(
      {String? unitId, bool includeClosed = false}) {
    _requireReady();
    final visibleUnitIds = _database
        .unitsFor(_organization.id,
            includeDisposed: true, accessLevels: _visibleLevels)
        .map((unit) => unit.id)
        .toSet();
    return _database
        .dipAccessRequests(unitId: unitId, includeClosed: includeClosed)
        .where((request) => visibleUnitIds.contains(request.unitId))
        .toList(growable: false);
  }

  bool isDipAccessible(String packageId) {
    _requireReady();
    final package = _database.packageById(packageId);
    final request = package.accessRequestId == null
        ? null
        : _database.dipAccessRequestById(package.accessRequestId!);
    final unitId = request?.unitId ??
        _database
            .unitsFor(_organization.id,
                accessionId: package.accessionId, accessLevels: _visibleLevels)
            .firstOrNull
            ?.id;
    if (unitId == null) return false;
    _database.unitById(unitId, accessLevels: _visibleLevels);
    return _dipAccess.isPackageAccessible(packageId);
  }

  Future<ArchiveDipResult> createDip(
    String unitId, {
    String? watermark,
    DateTime? expiresAt,
    String? accessRequestId,
  }) =>
      _serialized(() => _createDip(
            unitId,
            watermark: watermark,
            expiresAt: expiresAt,
            accessRequestId: accessRequestId,
          ));

  Future<ArchiveDipResult> _createDip(
    String unitId, {
    String? watermark,
    DateTime? expiresAt,
    String? accessRequestId,
  }) async {
    _requireReady();
    final accessRequest = accessRequestId == null
        ? null
        : _database.dipAccessRequestById(accessRequestId);
    if (_currentRole == ArchiveRole.reader) {
      if (accessRequest == null ||
          accessRequest.unitId != unitId ||
          accessRequest.status != DipAccessStatus.approved ||
          (accessRequest.requestedExpiresAt != null &&
              !accessRequest.requestedExpiresAt!
                  .isAfter(DateTime.now().toUtc()))) {
        throw const ArchiveAccessDeniedException(
            'Reader requires an approved unexpired DIP access request');
      }
    }
    if (accessRequest != null &&
        (accessRequest.status != DipAccessStatus.approved ||
            (accessRequest.requestedExpiresAt != null &&
                !accessRequest.requestedExpiresAt!
                    .isAfter(DateTime.now().toUtc())))) {
      throw StateError('DIP access request is not approved or has expired');
    }
    final effectiveWatermark =
        accessRequest != null ? accessRequest.watermark : watermark;
    final effectiveExpiresAt =
        accessRequest != null ? accessRequest.requestedExpiresAt : expiresAt;
    final unit = _database.unitById(unitId, accessLevels: _visibleLevels);
    final packageId = newArchiveId('dip');
    final packageRoot = Directory(p.join(root.path, 'packages', packageId));
    final temporary =
        Directory(p.join(root.path, 'packages', '.$packageId.tmp'));
    final createdAt = DateTime.now().toUtc();
    var committed = false;
    try {
      final allUnits = _database.unitsFor(_organization.id,
          accessionId: unit.accessionId, accessLevels: _visibleLevels);
      final unitIds = allUnits
          .where((candidate) =>
              candidate.id == unitId ||
              _isDescendant(candidate, unitId, allUnits))
          .map((candidate) => candidate.id)
          .toList();
      final content = <ContentObject>[
        for (final id in unitIds) ..._database.contentForUnit(id),
      ];
      final representations = _database.representationsForUnits(unitIds);
      final files = <File>[];
      final manifestFiles = <Map<String, Object?>>[];
      await temporary.create(recursive: true);
      for (final object in content) {
        final candidates = representations
            .where((representation) => representation.contentId == object.id)
            .toList();
        Representation? representation;
        for (final role in [
          RepresentationRole.access,
          RepresentationRole.original,
          RepresentationRole.preservation
        ]) {
          final matches = candidates
              .where((candidate) => candidate.role == role)
              .toList()
            ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
          if (matches.isNotEmpty) {
            representation = matches.first;
            break;
          }
        }
        if (representation == null) {
          throw StateError('No readable representation for ${object.id}');
        }
        final bitstream = _database.bitstreamById(representation.bitstreamId);
        if (!await _objectStore.verify(bitstream)) {
          throw StateError('CAS object failed verification for ${object.id}');
        }
        final owner = _database.unitById(object.unitId);
        var sourceFile = _objectStore.fileFor(bitstream);
        var outputName = object.name;
        var outputHash = bitstream.sha256;
        var outputSize = bitstream.size;
        if (effectiveWatermark != null &&
            effectiveWatermark.trim().isNotEmpty) {
          final watermarkWorkspace =
              Directory(p.join(temporary.path, '.watermark', object.id));
          await watermarkWorkspace.create(recursive: true);
          final watermarkInput = File(p.join(
              watermarkWorkspace.path, 'input${p.extension(object.name)}'));
          await copyFileStream(sourceFile, watermarkInput);
          final watermarked = await _dipAccess.watermarkFile(
            watermarkInput,
            effectiveWatermark,
            watermarkWorkspace,
          );
          sourceFile = watermarked.output;
          outputHash = watermarked.sha256;
          outputSize = watermarked.sizeBytes;
          final extension = p.extension(watermarked.output.path);
          if (extension.isNotEmpty) {
            outputName = '${p.basenameWithoutExtension(object.name)}$extension';
          }
        }
        final relative =
            safeRelativePath('files/${owner.archiveNumber}/$outputName');
        final output = File(pathWithin(temporary, relative));
        await copyFileStream(sourceFile, output);
        files.add(output);
        manifestFiles.add({
          'relativePath': relative,
          'name': outputName,
          'size': outputSize,
          'sha256': outputHash,
          'sourceSha256': object.sha256,
          'unitId': object.unitId,
          'contentId': object.id,
          'role': representation.role.name,
          'watermarked': effectiveWatermark != null &&
              effectiveWatermark.trim().isNotEmpty,
        });
      }
      final package = ArchivePackage(
          id: packageId,
          accessionId: unit.accessionId,
          type: ArchivePackageType.dip,
          rootPath: packageRoot.path,
          manifestPath: File(p.join(packageRoot.path, 'manifest.json')).path,
          status: ArchiveJobStatus.completed,
          createdAt: createdAt,
          accessRequestId: accessRequestId);
      final manifest = <String, Object?>{
        'schemaVersion': '2',
        'packageId': packageId,
        'type': 'dip',
        'accessionId': unit.accessionId,
        'unitId': unitId,
        'accessRequestId': accessRequestId,
        'createdAt': createdAt.toIso8601String(),
        'expiresAt': effectiveExpiresAt?.toUtc().toIso8601String(),
        'watermark': effectiveWatermark,
        'files': manifestFiles
      };
      await writeJsonAtomic(
          File(p.join(temporary.path, 'manifest.json')), manifest);
      await writeJsonAtomic(File(p.join(temporary.path, 'metadata.json')), {
        'schemaVersion': '1',
        'packageId': packageId,
        'type': 'dip',
        'unit': _unitJson(unit),
        'expiresAt': effectiveExpiresAt?.toUtc().toIso8601String(),
        'watermark': effectiveWatermark,
        'createdAt': createdAt.toIso8601String()
      });
      await temporary.rename(packageRoot.path);
      _database.transaction(() {
        _database.insertPackage(package,
            unitId: unitId,
            expiresAt: effectiveExpiresAt,
            watermark: effectiveWatermark);
        if (effectiveWatermark != null) {
          _database.insertMetadata(ArchiveMetadata(
              id: newArchiveId('metadata'),
              subjectType: 'package',
              subjectId: packageId,
              schemaVersion: '2',
              key: 'watermark',
              value: effectiveWatermark));
        }
        if (effectiveExpiresAt != null) {
          _database.insertMetadata(ArchiveMetadata(
              id: newArchiveId('metadata'),
              subjectType: 'package',
              subjectId: packageId,
              schemaVersion: '2',
              key: 'expiresAt',
              value: effectiveExpiresAt.toUtc().toIso8601String()));
        }
        _database.appendAudit(
            actor: _actor,
            action: 'dip.create',
            subjectType: 'unit',
            subjectId: unitId,
            payload: {
              'packageId': packageId,
              'fileCount': files.length,
              'accessRequestId': accessRequestId,
              'watermark': effectiveWatermark,
              'expiresAt': effectiveExpiresAt?.toUtc().toIso8601String()
            });
      });
      committed = true;
      final publishedFiles = files
          .map((file) => File(p.join(
              packageRoot.path, p.relative(file.path, from: temporary.path))))
          .toList();
      _refresh();
      notifyListeners();
      return ArchiveDipResult(package: package, files: publishedFiles);
    } catch (error) {
      _database.appendAudit(
          actor: _actor,
          action: 'dip.failed',
          subjectType: 'unit',
          subjectId: unitId,
          payload: {'packageId': packageId, 'error': error.toString()});
      if (!committed && await packageRoot.exists()) {
        await packageRoot.delete(recursive: true);
      }
      rethrow;
    } finally {
      if (await temporary.exists()) await temporary.delete(recursive: true);
    }
  }

  Future<PreservationReport> generateRepresentations(
    String unitId, {
    bool force = false,
    bool Function()? shouldCancel,
    void Function(ArchiveProgress)? onProgress,
  }) =>
      _serialized(() => _generateRepresentations(
            unitId,
            force: force,
            shouldCancel: shouldCancel,
            onProgress: onProgress,
          ));

  Future<PreservationReport> _generateRepresentations(
    String unitId, {
    required bool force,
    bool Function()? shouldCancel,
    void Function(ArchiveProgress)? onProgress,
  }) async {
    _requireReady();
    _requireWriter('representation.generate');
    final unit = _database.unitById(unitId, accessLevels: _visibleLevels);
    final allUnits = _database.unitsFor(_organization.id,
        accessionId: unit.accessionId, accessLevels: _visibleLevels);
    final unitIds = allUnits
        .where((candidate) =>
            candidate.id == unitId ||
            _isDescendant(candidate, unitId, allUnits))
        .map((candidate) => candidate.id)
        .toList();
    final content = [
      for (final id in unitIds) ..._database.contentForUnit(id),
    ];
    final workspace = Directory(
        p.join(root.path, 'staging', 'representations-${newArchiveId('job')}'));
    final bitstreams = <String, Bitstream>{
      for (final bitstream in _database.allBitstreams())
        bitstream.sha256: bitstream,
    };
    final knownBitstreamIds = bitstreams.values.map((item) => item.id).toSet();
    final representations = <Representation>[];
    final events = <RepresentationEvent>[];
    final warnings = <String>[];
    var completed = 0;
    try {
      for (final object in content) {
        _checkCancelled(null, shouldCancel);
        final existing = _database.representationsForContent(object.id);
        final original = existing
            .where((item) => item.role == RepresentationRole.original)
            .firstOrNull;
        if (original == null) {
          throw StateError(
              'Original representation is missing for ${object.id}');
        }
        final originalBitstream = _database.bitstreamById(original.bitstreamId);
        final materialized = await _objectStore.materialize(originalBitstream,
            Directory(p.join(workspace.path, 'input', object.id)));
        final extension = p.extension(object.name);
        final input =
            File(p.join(materialized.parent.path, 'source$extension'));
        await copyFileStream(materialized, input);
        final outcome = await _createRepresentations(
          content: object,
          source: input,
          workspace: Directory(p.join(workspace.path, 'output', object.id)),
          existing: existing,
          bitstreams: bitstreams,
          representations: representations,
          events: events,
          warnings: warnings,
          createdAt: DateTime.now().toUtc(),
          shouldCancel: shouldCancel,
          force: force,
        );
        completed++;
        onProgress?.call(ArchiveProgress(
          stage: 'representations',
          completedBytes: completed,
          totalBytes: content.length,
          message: '${object.name}: ${outcome.derivatives.length} 个新表示',
        ));
      }
      _database.transaction(() {
        for (final bitstream in bitstreams.values) {
          if (!knownBitstreamIds.contains(bitstream.id)) {
            _database.insertBitstream(bitstream);
          }
        }
        for (final representation in representations) {
          _database.insertRepresentation(representation);
        }
        for (final event in events) {
          _database.insertRepresentationEvent(event);
        }
      });
      final report = PreservationReport(
        id: newArchiveId('preservation-report'),
        kind: 'representations',
        subjectId: unitId,
        title: '保存表示生成',
        status: warnings.isEmpty ? 'completed' : 'degraded',
        detailsJson: canonicalJson({
          'force': force,
          'contentCount': content.length,
          'representationCount': representations.length,
          'warnings': warnings,
        }),
        createdAt: DateTime.now().toUtc(),
      );
      _database.insertPreservationReport(report);
      _appendMaintenanceAudit('representation.generate', 'unit', unitId, {
        'contentCount': content.length,
        'representationCount': representations.length,
        'warnings': warnings,
      });
      _refresh();
      notifyListeners();
      return report;
    } finally {
      if (await workspace.exists()) await workspace.delete(recursive: true);
    }
  }

  Future<ArchiveUnitDetail> getUnitDetail(String unitId) async {
    _requireReady();
    final unit = _database.unitById(unitId, accessLevels: _visibleLevels);
    final content = _database.contentForUnit(unitId);
    final representations = _database.representationsForUnits([unitId]);
    final metadata = _database.metadataFor(_organization.id, 'unit', unitId);
    final packages = _database.packagesForUnit(unitId);
    _database.appendAudit(
        actor: _actor,
        action: 'unit.view',
        subjectType: 'unit',
        subjectId: unitId);
    return ArchiveUnitDetail(
        unit: unit,
        metadata: metadata,
        content: content,
        representations: representations,
        packages: packages,
        reports: _database.reportsForUnit(unitId),
        events: _database.eventsForUnit(unitId));
  }

  Future<List<AuditEvent>> auditFor(String subjectId) async {
    _requireReady();
    if (!await _canAuditSubject(subjectId)) {
      _requireWriter('audit.read');
    }
    final events = _database.auditFor(subjectId);
    _database.appendAudit(
        actor: _actor,
        action: 'audit.read',
        subjectType: 'audit',
        subjectId: subjectId);
    return events;
  }

  Future<bool> verifyAuditChain() async {
    _requireReady();
    return _database.verifyAuditChain();
  }

  Future<void> close() async {
    if (!_ready && !_database.isOpen) return;
    _ready = false;
    _fixityTimer?.cancel();
    _fixityTimer = null;
    await _writeTail;
    await _auditAnchors.close();
    await _database.close();
  }

  @override
  void dispose() {
    unawaited(close());
    super.dispose();
  }

  bool _verifyAuditChainFile(File database) =>
      ArchiveDatabase.verifyAuditChainFile(database);

  void _appendMaintenanceAudit(
    String action,
    String subjectType,
    String subjectId,
    Map<String, Object?> payload,
  ) {
    _database.appendAudit(
      actor: _actor,
      action: action,
      subjectType: subjectType,
      subjectId: subjectId,
      payload: payload,
    );
  }

  String get _governanceActor => _governance.currentOperator().name;

  String get _actor => _currentRole.name;
  List<AccessLevel> get _visibleLevels => _currentRole == ArchiveRole.reader
      ? const [AccessLevel.internal, AccessLevel.public]
      : AccessLevel.values;

  void _requireReady() {
    if (!_ready) throw StateError('Archive platform is not initialized');
  }

  void _requireAdmin(String action) {
    if (_currentRole != ArchiveRole.admin) {
      _database.appendAudit(
        actor: _actor,
        action: 'access.denied',
        subjectType: 'action',
        subjectId: action,
      );
      throw ArchiveAccessDeniedException('Administrator required for $action');
    }
  }

  void _requireWriter(String action) {
    if (_currentRole == ArchiveRole.reader) {
      _database.appendAudit(
          actor: _actor,
          action: 'access.denied',
          subjectType: 'action',
          subjectId: action);
      throw ArchiveAccessDeniedException('Reader cannot perform $action');
    }
  }

  void _refresh() {
    _repositories = _database.repositoriesFor(_organization.id);
    final allAccessions = _database.accessionsFor(_organization.id);
    _units = _database.unitsFor(_organization.id, accessLevels: _visibleLevels);
    if (_currentRole == ArchiveRole.reader) {
      final visibleAccessions = _units.map((unit) => unit.accessionId).toSet();
      _accessions = allAccessions
          .where((accession) => visibleAccessions.contains(accession.id))
          .toList();
    } else {
      _accessions = allAccessions;
    }
  }

  Future<T> _serialized<T>(Future<T> Function() action) {
    final previous = _writeTail;
    final completer = Completer<T>();
    _writeTail = completer.future.then<void>((_) {}, onError: (Object _) {});
    unawaited(previous.then<void>((_) async {
      try {
        completer.complete(await action());
      } catch (error, stackTrace) {
        completer.completeError(error, stackTrace);
      }
    }));
    return completer.future;
  }

  void _checkCancelled(String? taskId, bool Function()? shouldCancel) {
    if ((taskId != null && _cancelledTasks.contains(taskId)) ||
        (shouldCancel?.call() ?? false)) {
      throw const ArchiveCancelledException();
    }
  }

  Future<ArchivePreflight> _preflight(List<String> sources) async {
    final files = <ArchivePreflightFile>[];
    final warnings = <String>[];
    final counts = <String, int>{};
    final relativePaths = <String>{};
    var totalBytes = 0;
    for (var sourceIndex = 0; sourceIndex < sources.length; sourceIndex++) {
      final source = sources[sourceIndex];
      _validateSourcePath(source);
      final absolute = File(source).absolute.path;
      _rejectSymlinkAncestors(absolute);
      final type = await FileSystemEntity.type(absolute, followLinks: false);
      if (type == FileSystemEntityType.link) {
        throw const FormatException('Symbolic links are not allowed');
      }
      if (type == FileSystemEntityType.notFound) {
        throw FileSystemException('Source not found', source);
      }
      final entities = <FileSystemEntity>[];
      if (type == FileSystemEntityType.file) {
        entities.add(File(absolute));
      } else if (type == FileSystemEntityType.directory) {
        final prefix = sources.length > 1 ? '${p.basename(absolute)}/' : '';
        await for (final entity
            in Directory(absolute).list(recursive: true, followLinks: false)) {
          final entityType =
              await FileSystemEntity.type(entity.path, followLinks: false);
          if (entityType == FileSystemEntityType.link) {
            throw FormatException(
                'Symbolic links are not allowed: ${entity.path}');
          }
          if (entityType == FileSystemEntityType.file) {
            entities.add(File(entity.path));
          }
          if (entityType != FileSystemEntityType.directory &&
              entityType != FileSystemEntityType.file) {
            throw FormatException(
                'Unsupported filesystem entity: ${entity.path}');
          }
        }
        entities.sort((a, b) => a.path.compareTo(b.path));
        for (final entity in entities) {
          final file = entity as File;
          final relative = safeRelativePath(
              '$prefix${p.relative(file.path, from: absolute).replaceAll(Platform.pathSeparator, '/')}');
          if (!relativePaths.add(relative)) {
            throw const FormatException('Duplicate relative path in preflight');
          }
          final scanned = await _scanFile(file, relative);
          files.add(scanned.file);
          totalBytes += scanned.file.size;
          counts[scanned.file.sha256] = (counts[scanned.file.sha256] ?? 0) + 1;
          if (scanned.file.size == 0) warnings.add('Empty file: ${file.path}');
        }
        continue;
      } else {
        throw const FormatException(
            'Source must be a regular file or directory');
      }
      final file = entities.single as File;
      final relative = safeRelativePath(p.basename(file.path));
      if (!relativePaths.add(relative)) {
        throw const FormatException('Duplicate relative path in preflight');
      }
      final scanned = await _scanFile(file, relative);
      files.add(scanned.file);
      totalBytes += scanned.file.size;
      counts[scanned.file.sha256] = (counts[scanned.file.sha256] ?? 0) + 1;
      if (scanned.file.size == 0) warnings.add('Empty file: ${file.path}');
    }
    final duplicates = counts.entries
        .where((entry) => entry.value > 1)
        .map((entry) => entry.key)
        .toList()
      ..sort();
    final scan = await _ingestScanner.scanFiles(
        files.map((file) => File(file.path)).toList(growable: false));
    final securityByPath = <String, ArchiveFileSecurity>{
      for (final item in scan.files) p.normalize(item.file.absolute.path): item,
    };
    final assessedFiles = <ArchivePreflightFile>[];
    final assessments = <ArchiveFileAssessment>[];
    final blockingReasons = <String>[];
    for (final file in files) {
      final security = securityByPath[p.normalize(file.path)]!;
      final assessment = _assessmentFromSecurity(security);
      assessments.add(assessment);
      if (security.infected) {
        blockingReasons
            .add('${file.relativePath}: ${security.threatNames.join(', ')}');
      }
      assessedFiles.add(ArchivePreflightFile(
        path: file.path,
        relativePath: file.relativePath,
        size: file.size,
        sha256: file.sha256,
        assessment: assessment,
      ));
    }
    warnings.addAll(scan.warnings);
    for (final assessment in assessments) {
      warnings.addAll(assessment.findings);
    }
    final trust = blockingReasons.isNotEmpty
        ? ArchiveTrustState.blocked
        : (scan.avScanned &&
                assessments.every(
                    (item) => item.trustState == ArchiveTrustState.verified))
            ? ArchiveTrustState.verified
            : ArchiveTrustState.degraded;
    return ArchivePreflight(
        files: List.unmodifiable(assessedFiles),
        totalBytes: totalBytes,
        duplicates: List.unmodifiable(duplicates),
        warnings: List.unmodifiable(warnings.toSet().toList()),
        trustState: trust,
        blockingReasons: List.unmodifiable(blockingReasons),
        assessments: List.unmodifiable(assessments));
  }

  ArchiveFileAssessment _assessmentFromSecurity(ArchiveFileSecurity security) {
    final identification = security.identification;
    final trust = security.infected
        ? ArchiveTrustState.blocked
        : security.requiresReview
            ? ArchiveTrustState.degraded
            : ArchiveTrustState.verified;
    return ArchiveFileAssessment(
      formatId: identification.formatId,
      formatName: identification.formatName,
      mime: identification.mime,
      risk: identification.risk,
      trustState: trust,
      securityState: security.securityState,
      antivirusScanned: security.avScanned,
      findings: List.unmodifiable(security.findings),
    );
  }

  Future<ArchiveTransformOutcome> _createRepresentations({
    required ContentObject content,
    required File source,
    required Directory workspace,
    required List<Representation> existing,
    required Map<String, Bitstream> bitstreams,
    required List<Representation> representations,
    required List<RepresentationEvent> events,
    required List<String> warnings,
    required DateTime createdAt,
    bool Function()? shouldCancel,
    bool force = false,
  }) async {
    final original = existing
        .where((item) => item.role == RepresentationRole.original)
        .firstOrNull;
    if (original == null) {
      throw StateError('Original representation is missing for ${content.id}');
    }
    ArchiveTransformOutcome outcome;
    try {
      outcome = await _transformService.transform(
        source,
        workspace,
        isCancelled: shouldCancel,
      );
    } on ArchiveTransformCancelledException {
      throw const ArchiveCancelledException();
    } on ArchiveTransformException catch (error) {
      outcome = ArchiveTransformOutcome(warnings: [error.toString()]);
    }
    warnings.addAll(outcome.warnings);
    for (final derivative in outcome.derivatives) {
      _checkCancelled(null, shouldCancel);
      final alreadyPresent = existing.any((item) =>
          item.role == derivative.role && item.format == derivative.format);
      if (alreadyPresent && !force) continue;
      final bitstream = await _objectStore.put(derivative.output);
      bitstreams[bitstream.sha256] = bitstream;
      final validationState = ArchiveValidationState.values.firstWhere(
          (value) => value.name == derivative.validationState,
          orElse: () => ArchiveValidationState.failed);
      final representation = Representation(
        id: newArchiveId('representation'),
        contentId: content.id,
        role: derivative.role,
        bitstreamId: bitstream.id,
        format: derivative.format,
        createdAt: createdAt,
        sourceSha256: content.sha256,
        tool: derivative.tool,
        validationState: validationState,
        detailsJson: canonicalJson({
          ...derivative.details,
          'warnings': derivative.warnings,
        }),
      );
      existing.add(representation);
      representations.add(representation);
      events.add(RepresentationEvent(
        id: newArchiveId('representation-event'),
        contentId: content.id,
        representationId: representation.id,
        action: 'created',
        detailsJson: representation.detailsJson,
        createdAt: createdAt,
      ));
      warnings.addAll(derivative.warnings);
    }
    for (final role in [
      RepresentationRole.preservation,
      RepresentationRole.access,
    ]) {
      if (existing.any((item) => item.role == role)) continue;
      final alias = Representation(
        id: newArchiveId('representation'),
        contentId: content.id,
        role: role,
        bitstreamId: original.bitstreamId,
        format: original.format,
        createdAt: createdAt,
        sourceSha256: content.sha256,
        tool: 'native-original',
        validationState: ArchiveValidationState.notRequired,
        detailsJson: canonicalJson({
          'strategy': 'original_alias',
          'reason': 'No validated derivative is available',
        }),
      );
      existing.add(alias);
      representations.add(alias);
      events.add(RepresentationEvent(
        id: newArchiveId('representation-event'),
        contentId: content.id,
        representationId: alias.id,
        action: 'created',
        detailsJson: alias.detailsJson,
        createdAt: createdAt,
      ));
    }
    return outcome;
  }

  Map<String, Object?> _representationManifest(
      Representation representation, Map<String, Bitstream> bitstreams) {
    final bitstream = bitstreams.values
        .firstWhere((item) => item.id == representation.bitstreamId);
    return {
      'role': representation.role.name,
      'sha256': bitstream.sha256,
      'size': bitstream.size,
      'format': representation.format,
      'sourceSha256': representation.sourceSha256,
      'tool': representation.tool,
      'validationState': representation.validationState.name,
    };
  }

  Future<({ArchivePreflightFile file})> _scanFile(
      File file, String relative) async {
    final total = await file.length();
    final digest = await sha256.bind(file.openRead()).single;
    if (await file.length() != total) {
      throw FileSystemException('File changed while scanning', file.path);
    }
    return (
      file: ArchivePreflightFile(
          path: file.absolute.path,
          relativePath: relative,
          size: total,
          sha256: digest.toString())
    );
  }

  void _validateSourcePath(String source) {
    if (source.isEmpty || source.contains('\u0000')) {
      throw const FormatException('Invalid source path');
    }
    final context = p.Context(style: p.Style.platform);
    final parts = context.split(source);
    if (parts.contains('..')) {
      throw const FormatException('Path traversal is not allowed');
    }
  }

  void _rejectSymlinkAncestors(String path) {
    final context = p.Context(style: p.Style.platform);
    final parts = context.split(context.absolute(path));
    var current = context.rootPrefix(parts.first);
    for (final part in parts.skip(1)) {
      current = context.join(current, part);
      if (FileSystemEntity.typeSync(current, followLinks: false) ==
          FileSystemEntityType.link) {
        throw FormatException('Symbolic links are not allowed: $current');
      }
    }
  }

  void _validateIngestRequest(ArchiveIngestRequest request) {
    if (request.accessionTitle.trim().isEmpty ||
        request.title.trim().isEmpty ||
        request.actor.trim().isEmpty) {
      throw const FormatException('Title and actor are required');
    }
    for (final code in [request.fondsCode, request.seriesCode]) {
      if (code.trim().isEmpty ||
          code.contains('/') ||
          code.contains('\\') ||
          code == '.' ||
          code == '..') {
        throw const FormatException('Invalid archival code');
      }
    }
  }

  List<_UnitPlan> _buildUnitPlans(List<ArchivePreflightFile> files,
      ArchiveIngestRequest request, String accessionId, DateTime createdAt) {
    final fonds = _UnitPlan(
        unit: ArchivalUnit(
            id: newArchiveId('unit'),
            repositoryId: request.repositoryId,
            accessionId: accessionId,
            parentId: null,
            level: ArchivalLevel.fonds,
            archiveNumber: '',
            title: request.title,
            description: request.description,
            accessLevel: request.accessLevel,
            createdAt: createdAt),
        code: request.fondsCode,
        path: '');
    final series = _UnitPlan(
        unit: ArchivalUnit(
            id: newArchiveId('unit'),
            repositoryId: request.repositoryId,
            accessionId: accessionId,
            parentId: fonds.unit.id,
            level: ArchivalLevel.series,
            archiveNumber: '',
            title: request.category.trim().isEmpty
                ? request.title
                : request.category,
            description: '',
            accessLevel: request.accessLevel,
            createdAt: createdAt),
        code: request.seriesCode,
        path: '');
    final plans = <_UnitPlan>[fonds, series];
    final directories = <String, _UnitPlan>{};
    for (final file in files) {
      final parts = p.posix.split(file.relativePath);
      var parent = series.unit;
      var parentPath = '';
      for (var index = 0; index < parts.length - 1; index++) {
        final path = p.posix.join(parentPath, parts[index]);
        var plan = directories[path];
        if (plan == null) {
          plan = _UnitPlan(
              unit: ArchivalUnit(
                  id: newArchiveId('unit'),
                  repositoryId: request.repositoryId,
                  accessionId: accessionId,
                  parentId: parent.id,
                  level: ArchivalLevel.file,
                  archiveNumber: '',
                  title: parts[index],
                  description: '',
                  accessLevel: request.accessLevel,
                  createdAt: createdAt),
              code: '',
              path: path);
          directories[path] = plan;
          plans.add(plan);
        }
        parent = plan.unit;
        parentPath = path;
      }
      plans.add(_UnitPlan(
          unit: ArchivalUnit(
              id: newArchiveId('unit'),
              repositoryId: request.repositoryId,
              accessionId: accessionId,
              parentId: parent.id,
              level: ArchivalLevel.item,
              archiveNumber: '',
              title: p.posix.basename(file.relativePath),
              description: '',
              accessLevel: request.accessLevel,
              createdAt: createdAt),
          code: '',
          path: file.relativePath));
    }
    return plans;
  }

  _UnitPlan _planForFile(List<_UnitPlan> plans, String relativePath) =>
      plans.firstWhere((plan) =>
          plan.unit.level == ArchivalLevel.item && plan.path == relativePath);

  ArchivalUnit _withArchiveNumber(ArchivalUnit unit, String number) =>
      ArchivalUnit(
          id: unit.id,
          repositoryId: unit.repositoryId,
          accessionId: unit.accessionId,
          parentId: unit.parentId,
          level: unit.level,
          archiveNumber: number,
          title: unit.title,
          description: unit.description,
          accessLevel: unit.accessLevel,
          createdAt: unit.createdAt);

  void _insertRequestMetadata(
      ArchiveIngestRequest request, List<_UnitPlan> plans) {
    final fonds = plans.first.unit;
    final values = <String, String>{
      'creator': request.creator,
      'date': request.date,
      'keywords': request.keywords,
      'category': request.category,
      'source': request.sourceLabel ?? request.source,
      'retention': request.retention,
    };
    for (final entry in values.entries) {
      if (entry.value.trim().isEmpty) continue;
      _database.insertMetadata(ArchiveMetadata(
          id: newArchiveId('metadata'),
          subjectType: 'unit',
          subjectId: fonds.id,
          schemaVersion: '1',
          key: entry.key,
          value: entry.value));
    }
    _database.reindexUnit(fonds);
  }

  Map<String, Object?> _metadataDocument(
          ArchiveIngestRequest request,
          Organization organization,
          Repository repository,
          String packageId,
          String accessionId,
          List<_UnitPlan> plans,
          DateTime createdAt) =>
      {
        'schemaVersion': '1',
        'packageId': packageId,
        'organization': {'id': organization.id, 'name': organization.name},
        'repository': {
          'id': repository.id,
          'code': repository.code,
          'name': repository.name
        },
        'accession': {
          'id': accessionId,
          'title': request.accessionTitle,
          'source': request.sourceLabel ?? request.source,
          'createdAt': createdAt.toIso8601String()
        },
        'description': request.description,
        'creator': request.creator,
        'date': request.date,
        'keywords': request.keywords,
        'category': request.category,
        'retention': request.retention,
        'accessLevel': request.accessLevel.name,
        'units': [for (final plan in plans) _unitJson(plan.unit)],
      };

  Map<String, Object?> _unitJson(ArchivalUnit unit) => {
        'id': unit.id,
        'parentId': unit.parentId,
        'level': unit.level.name,
        'archiveNumber': unit.archiveNumber,
        'title': unit.title,
        'description': unit.description,
        'accessLevel': unit.accessLevel.name
      };

  Map<String, Object?> _reportJson(ValidationReport report) => {
        'id': report.id,
        'packageId': report.packageId,
        'valid': report.valid,
        'fileCount': report.fileCount,
        'totalBytes': report.totalBytes,
        'errors': report.errors,
        'createdAt': report.createdAt.toIso8601String()
      };

  Future<ValidationReport> _verifyAipRoot(
      Directory packageRoot, String packageId) async {
    final errors = <String>[];
    var fileCount = 0;
    var totalBytes = 0;
    final createdAt = DateTime.now().toUtc();
    final manifestFile = File(p.join(packageRoot.path, 'manifest.json'));
    Map<String, dynamic>? manifest;
    try {
      if (await FileSystemEntity.type(packageRoot.path, followLinks: false) !=
          FileSystemEntityType.directory) {
        errors.add('AIP root is missing or not a regular directory');
      } else if (await FileSystemEntity.type(manifestFile.path,
              followLinks: false) !=
          FileSystemEntityType.file) {
        errors.add('Manifest is missing or not a regular file');
      } else {
        manifest = await readJsonObject(manifestFile);
      }
    } catch (error) {
      errors.add('Unable to read manifest: $error');
    }
    if (manifest != null) {
      if (manifest['packageId'] != packageId) {
        errors.add('Manifest packageId mismatch');
      }
      if (manifest['type'] != 'aip') errors.add('Manifest type is not aip');
      final schemaVersion = manifest['schemaVersion'];
      if (schemaVersion != 1 && schemaVersion != 2) {
        errors.add('Unsupported AIP manifest schemaVersion');
      }
      final metadataFile = File(p.join(packageRoot.path, 'metadata.json'));
      try {
        if (await FileSystemEntity.type(metadataFile.path,
                followLinks: false) !=
            FileSystemEntityType.file) {
          errors.add('Metadata is missing or not a regular file');
        } else {
          final metadata = await readJsonObject(metadataFile);
          if (metadata['packageId'] != packageId) {
            errors.add('Metadata packageId mismatch');
          }
          final accession = metadata['accession'];
          if (accession is! Map || accession['id'] != manifest['accessionId']) {
            errors.add('Metadata accessionId mismatch');
          }
        }
      } catch (error) {
        errors.add('Unable to read metadata: $error');
      }
      final objectSpecs = <String, int>{};
      if (schemaVersion == 2) {
        final rawObjects = manifest['objects'];
        if (rawObjects is! List) {
          errors.add('Manifest objects must be a list');
        } else {
          for (var index = 0; index < rawObjects.length; index++) {
            final raw = rawObjects[index];
            if (raw is! Map) {
              errors.add('Manifest object $index is not an object');
              continue;
            }
            final sha = raw['sha256']?.toString() ?? '';
            final size = raw['size'];
            if (!isSha256(sha) || size is! int || size < 0) {
              errors.add('Manifest object $index has invalid hash or size');
              continue;
            }
            if (objectSpecs.containsKey(sha)) {
              errors.add('Duplicate manifest object: $sha');
              continue;
            }
            objectSpecs[sha] = size;
          }
        }
      }
      final rawFiles = manifest['files'];
      if (rawFiles is! List) {
        errors.add('Manifest files must be a list');
      } else {
        fileCount = rawFiles.length;
        final seenPaths = <String>{};
        for (var index = 0; index < rawFiles.length; index++) {
          final raw = rawFiles[index];
          if (raw is! Map) {
            errors.add('Manifest file $index is not an object');
            continue;
          }
          final relative = raw['relativePath']?.toString() ?? '';
          final name = raw['name']?.toString() ?? '';
          final sha = raw['sha256']?.toString() ?? '';
          final size = raw['size'];
          try {
            final normalized = safeRelativePath(relative);
            if (normalized != relative) {
              errors.add('File $index relativePath is not normalized');
            }
            if (!seenPaths.add(normalized)) {
              errors.add('Duplicate manifest relativePath: $relative');
            }
            if (name != p.posix.basename(normalized)) {
              errors.add('File $index name does not match relativePath');
            }
          } on FormatException {
            errors.add('File $index has unsafe relativePath: $relative');
          }
          if (size is! int || size < 0) {
            errors.add('File $index has invalid size');
          } else {
            totalBytes += size;
          }
          if (!isSha256(sha)) {
            errors.add('File $index has invalid sha256');
            continue;
          }
          if (schemaVersion == 1) {
            if (size is int) objectSpecs[sha] = size;
          } else if (!objectSpecs.containsKey(sha)) {
            errors.add('File $index original object is not listed: $sha');
          }
          if (schemaVersion == 2) {
            final rawRepresentations = raw['representations'];
            if (rawRepresentations is! List) {
              errors.add('File $index representations must be a list');
            } else {
              for (final rawRepresentation in rawRepresentations) {
                if (rawRepresentation is! Map) {
                  errors.add('File $index has an invalid representation');
                  continue;
                }
                final representationSha =
                    rawRepresentation['sha256']?.toString() ?? '';
                if (!isSha256(representationSha) ||
                    !objectSpecs.containsKey(representationSha)) {
                  errors.add(
                      'File $index representation references an unknown object');
                }
              }
            }
          }
        }
        for (final entry in objectSpecs.entries) {
          final objectFile =
              File(p.join(packageRoot.path, 'objects', entry.key));
          try {
            if (await FileSystemEntity.type(objectFile.path,
                    followLinks: false) !=
                FileSystemEntityType.file) {
              errors.add('Missing or non-regular object: ${entry.key}');
              continue;
            }
            if (await objectFile.length() != entry.value) {
              errors.add(
                  'Size mismatch for object ${entry.key}: expected ${entry.value}, actual ${await objectFile.length()}');
            }
            final actual =
                (await sha256.bind(objectFile.openRead()).single).toString();
            if (actual != entry.key) {
              errors.add(
                  'SHA-256 mismatch for object ${entry.key}: expected ${entry.key}, actual $actual');
            }
          } catch (error) {
            errors.add('Unable to verify object ${entry.key}: $error');
          }
        }
        try {
          final objectsDirectory =
              Directory(p.join(packageRoot.path, 'objects'));
          if (await FileSystemEntity.type(objectsDirectory.path,
                  followLinks: false) ==
              FileSystemEntityType.directory) {
            await for (final entity
                in objectsDirectory.list(followLinks: false)) {
              final name = p.basename(entity.path);
              if (name.startsWith('.')) continue;
              if (!objectSpecs.containsKey(name)) {
                errors.add('Unexpected object not listed in manifest: $name');
              }
            }
          }
        } catch (error) {
          errors.add('Unable to enumerate objects: $error');
        }
      }
    }
    return ValidationReport(
        id: newArchiveId('validation'),
        packageId: packageId,
        valid: errors.isEmpty,
        fileCount: fileCount,
        totalBytes: totalBytes,
        errors: List.unmodifiable(errors),
        createdAt: createdAt);
  }

  bool _isDescendant(
      ArchivalUnit candidate, String ancestorId, List<ArchivalUnit> allUnits) {
    var current = candidate;
    final byId = {for (final unit in allUnits) unit.id: unit};
    while (current.parentId != null) {
      if (current.parentId == ancestorId) return true;
      current = byId[current.parentId]!;
    }
    return false;
  }

  Future<bool> _canAuditSubject(String subjectId) async {
    if (_currentRole != ArchiveRole.reader) return true;
    try {
      _database.unitById(subjectId, accessLevels: _visibleLevels);
      return true;
    } on StateError {
      final visibleAccessions = _units.map((unit) => unit.accessionId).toSet();
      if (visibleAccessions.contains(subjectId)) return true;
      try {
        final package = _database.packageById(subjectId);
        return visibleAccessions.contains(package.accessionId);
      } on StateError {
        return subjectId == _organization.id || subjectId == _currentRole.name;
      }
    }
  }
}

class _UnitPlan {
  _UnitPlan({required this.unit, required this.code, required this.path});
  ArchivalUnit unit;
  final String code;
  final String path;
}
