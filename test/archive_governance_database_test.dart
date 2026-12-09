import 'dart:io';

import 'package:archive7/core/archive/archive_database.dart';
import 'package:archive7/core/archive/archive_models.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

const _sha256 =
    'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
final _createdAt = DateTime.utc(2020, 1, 2, 3, 4, 5);
final _preciseTime = DateTime.utc(2021, 2, 3, 4, 5, 6, 7, 8);

void main() {
  test('new database creates the complete v3 governance schema', () async {
    final root = await _temporaryRoot('a7-governance-new-');
    final database = ArchiveDatabase(root);
    addTearDown(() async {
      await database.close();
      await root.delete(recursive: true);
    });
    await database.open();

    expect(database.userVersion, 7);
    final handle = sqlite3.open(p.join(root.path, 'archive.sqlite3'),
        mode: OpenMode.readOnly);
    try {
      final tables = handle
          .select("SELECT name FROM sqlite_master WHERE type = 'table'")
          .map((row) => row['name'] as String)
          .toSet();
      expect(
        tables,
        containsAll({
          'archive_operators',
          'retention_policies',
          'retention_assignments',
          'retention_events',
          'legal_holds',
          'disposition_requests',
        }),
      );
      final unitColumns = handle
          .select('PRAGMA table_info(archival_units)')
          .map((row) => row['name'] as String)
          .toSet();
      expect(unitColumns, containsAll({'disposed_at', 'disposition_id'}));
      final indexes = handle
          .select("SELECT name FROM sqlite_master WHERE type = 'index'")
          .map((row) => row['name'] as String)
          .toSet();
      expect(indexes, contains('idx_disposition_requests_active_unit'));
    } finally {
      handle.dispose();
    }
  });

  test('v2 migration preserves rows and leaves them active and unassessed',
      () async {
    final root = await _temporaryRoot('a7-governance-v2-');
    _createV2Database(root);
    final database = ArchiveDatabase(root);
    addTearDown(() async {
      await database.close();
      await root.delete(recursive: true);
    });
    await database.open();

    expect(database.userVersion, 7);
    expect(database.unitById('unit').title, 'Legacy unit');
    expect(database.unitById('unit').disposedAt, isNull);
    expect(database.unitById('unit').dispositionId, isNull);
    expect(database.countUnits(), 1);
    expect(database.assignmentForUnit('unit'), isNull);
    expect(database.allRetentionAssignments(), isEmpty);
    expect(database.operators(), isEmpty);
    expect(database.retentionPolicies(), isEmpty);
    expect(database.contentForUnit('unit').single.assessment, isNull);
    expect(
        database.reportsForUnit('unit').single.detailsJson, '{"legacy":true}');
    expect(database.searchUnits('Legacy', [AccessLevel.internal]).single.id,
        'unit');

    final handle = sqlite3.open(p.join(root.path, 'archive.sqlite3'),
        mode: OpenMode.readOnly);
    try {
      final row = handle.select(
          'SELECT disposed_at, disposition_id FROM archival_units WHERE id = ?',
          ['unit']).single;
      expect(row['disposed_at'], isNull);
      expect(row['disposition_id'], isNull);
      expect(handle.select('PRAGMA foreign_key_check'), isEmpty);
    } finally {
      handle.dispose();
    }
  });

  test('concurrent v2 opens migrate only once', () async {
    final root = await _temporaryRoot('a7-governance-concurrent-');
    _createV2Database(root);
    final first = ArchiveDatabase(root);
    final second = ArchiveDatabase(root);
    addTearDown(() async {
      await first.close();
      await second.close();
      await root.delete(recursive: true);
    });
    await Future.wait([first.open(), second.open()]);
    expect(first.userVersion, 7);
    expect(second.userVersion, 7);
    expect(first.countUnits(), 1);
    expect(second.countUnits(), 1);
  });

  test('failed v2 to v3 migration rolls back columns, tables, and version',
      () async {
    final root = await _temporaryRoot('a7-governance-rollback-');
    final handle = sqlite3.open(p.join(root.path, 'archive.sqlite3'));
    handle.execute(_v1Schema);
    _upgradeFixtureToV2(handle);
    handle.execute('CREATE TABLE legal_holds(dummy TEXT)');
    handle.execute("INSERT INTO legal_holds(dummy) VALUES('untouched')");
    handle.execute('PRAGMA user_version = 2');
    handle.dispose();

    final database = ArchiveDatabase(root);
    await expectLater(database.open(), throwsA(isA<SqliteException>()));
    expect(database.isOpen, isFalse);

    final unchanged = sqlite3.open(p.join(root.path, 'archive.sqlite3'),
        mode: OpenMode.readOnly);
    try {
      expect(unchanged.select('PRAGMA user_version').single.values.single, 2);
      final columns = unchanged
          .select('PRAGMA table_info(archival_units)')
          .map((row) => row['name'] as String)
          .toSet();
      expect(columns, isNot(contains('disposed_at')));
      expect(columns, isNot(contains('disposition_id')));
      expect(
        unchanged.select(
            "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'archive_operators'"),
        isEmpty,
      );
      expect(
          unchanged
              .select('SELECT dummy FROM legal_holds')
              .single
              .values
              .single,
          'untouched');
    } finally {
      unchanged.dispose();
      await root.delete(recursive: true);
    }
  });

  test('v8 database is rejected without modification', () async {
    final root = await _temporaryRoot('a7-governance-v4-');
    _createV2Database(root);
    final handle = sqlite3.open(p.join(root.path, 'archive.sqlite3'));
    handle.execute('PRAGMA user_version = 8');
    handle.dispose();

    final database = ArchiveDatabase(root);
    await expectLater(
      database.open(),
      throwsA(isA<StateError>().having(
        (error) => error.message,
        'message',
        contains('version 8'),
      )),
    );
    expect(database.isOpen, isFalse);
    final unchanged = sqlite3.open(p.join(root.path, 'archive.sqlite3'),
        mode: OpenMode.readOnly);
    try {
      expect(unchanged.select('PRAGMA user_version').single.values.single, 8);
      final columns = unchanged
          .select('PRAGMA table_info(archival_units)')
          .map((row) => row['name'] as String);
      expect(columns, isNot(contains('disposed_at')));
    } finally {
      unchanged.dispose();
      await root.delete(recursive: true);
    }
  });

  test('operators, policies, assignments, events, and holds persist', () async {
    final root = await _temporaryRoot('a7-governance-persistence-');
    final database = ArchiveDatabase(root);
    addTearDown(() async {
      await database.close();
      await root.delete(recursive: true);
    });
    await database.open();
    _seed(database, 'unit');

    final operator = database.ensureOperator(' Alice ', ArchiveRole.archivist);
    expect(operator.name, 'Alice');
    expect(operator.active, isTrue);
    final same = database.ensureOperator('Alice', ArchiveRole.admin);
    expect(same.id, operator.id);
    expect(same.role, ArchiveRole.archivist);
    database.setOperatorActive(operator.id, false);
    expect(database.operators().single.active, isFalse);
    expect(() => database.ensureOperator('  ', ArchiveRole.admin),
        throwsFormatException);

    final policy = RetentionPolicy(
      id: 'policy',
      code: 'CLOSE-7',
      name: 'Seven years after closure',
      trigger: RetentionTrigger.closure,
      years: 7,
      permanent: false,
      createdAt: _preciseTime,
    );
    database.insertRetentionPolicy(policy);
    expect(database.policyById('policy').trigger, RetentionTrigger.closure);
    expect(database.retentionPolicies().single.createdAt, _preciseTime);
    expect(() => database.insertRetentionPolicy(policy),
        throwsA(isA<SqliteException>()));

    final pending = RetentionAssignment(
      unitId: 'unit',
      policyId: policy.id,
      triggerDate: null,
      dueAt: null,
      status: RetentionStatus.pendingTrigger,
      assignedBy: operator.id,
      assignedAt: _preciseTime,
    );
    database.upsertRetentionAssignment(pending);
    expect(database.assignmentForUnit('unit')?.dueAt, isNull);
    final retained = RetentionAssignment(
      unitId: 'unit',
      policyId: policy.id,
      triggerDate: _createdAt,
      dueAt: _preciseTime,
      status: RetentionStatus.retained,
      assignedBy: operator.id,
      assignedAt: _preciseTime,
    );
    database.upsertRetentionAssignment(retained);
    expect(database.allRetentionAssignments(), hasLength(1));
    expect(database.assignmentForUnit('unit')?.dueAt, _preciseTime);

    database.insertRetentionEvent(RetentionEvent(
      id: 'event-2',
      unitId: 'unit',
      eventType: 'closed',
      occurredAt: _preciseTime,
      actor: operator.id,
      detailsJson: '{"reason":"test"}',
    ));
    database.insertRetentionEvent(RetentionEvent(
      id: 'event-1',
      unitId: 'unit',
      eventType: 'created',
      occurredAt: _createdAt,
      actor: operator.id,
      detailsJson: '{}',
    ));
    final events = database.retentionEventsForUnit('unit');
    expect(events.map((event) => event.id), ['event-1', 'event-2']);
    expect(events.last.occurredAt, _preciseTime);
    expect(events.last.detailsJson, '{"reason":"test"}');

    final hold = LegalHold(
      id: 'hold',
      unitId: 'unit',
      reason: 'Litigation',
      createdBy: operator.id,
      createdAt: _createdAt,
    );
    database.insertLegalHold(hold);
    expect(database.holdsForUnit('unit').single.active, isTrue);
    expect(database.allLegalHolds(activeOnly: true), hasLength(1));
    database.releaseLegalHold(
        hold.id, 'admin', _preciseTime, 'Matter resolved');
    expect(database.allLegalHolds(activeOnly: true), isEmpty);
    final released = database.holdsForUnit('unit').single;
    expect(released.releasedBy, 'admin');
    expect(released.releasedAt, _preciseTime);
    expect(released.releaseReason, 'Matter resolved');
    expect(
        () =>
            database.releaseLegalHold(hold.id, 'admin', _preciseTime, 'Again'),
        throwsStateError);
  });

  test('disposition lifecycle is atomic and hides disposed units', () async {
    final root = await _temporaryRoot('a7-governance-disposition-');
    final database = ArchiveDatabase(root);
    addTearDown(() async {
      await database.close();
      await root.delete(recursive: true);
    });
    await database.open();
    _seed(database, 'unit');
    _seed(database, 'other', archiveNumber: 'F0002', title: 'Other');
    database.reindexUnit(database.unitById('unit'));
    database.reindexUnit(database.unitById('other'));

    var request = DispositionRequest(
      id: 'disposition',
      unitId: 'unit',
      policySnapshotJson: '{"code":"CLOSE-7"}',
      dueAt: _createdAt,
      requestedBy: 'requester',
      requestedAt: _createdAt,
      status: DispositionStatus.requested,
    );
    database.insertDispositionRequest(request);
    expect(database.activeDispositionForUnit('unit')?.id, request.id);
    expect(
      () => database.insertDispositionRequest(DispositionRequest(
        id: 'duplicate',
        unitId: 'unit',
        policySnapshotJson: '{}',
        dueAt: _createdAt,
        requestedBy: 'requester',
        requestedAt: _createdAt,
        status: DispositionStatus.requested,
      )),
      throwsA(isA<SqliteException>()),
    );

    request = DispositionRequest(
      id: request.id,
      unitId: request.unitId,
      policySnapshotJson: request.policySnapshotJson,
      dueAt: request.dueAt,
      requestedBy: request.requestedBy,
      requestedAt: request.requestedAt,
      status: DispositionStatus.partiallyApproved,
      approval1By: 'approver-1',
      approval1At: _preciseTime,
    );
    database.updateDispositionRequest(request);
    expect(database.dispositionById(request.id).approval1At, _preciseTime);
    final approved = DispositionRequest(
      id: request.id,
      unitId: request.unitId,
      policySnapshotJson: request.policySnapshotJson,
      dueAt: request.dueAt,
      requestedBy: request.requestedBy,
      requestedAt: request.requestedAt,
      status: DispositionStatus.approved,
      approval1By: request.approval1By,
      approval1At: request.approval1At,
      approval2By: 'admin',
      approval2At: _preciseTime,
    );
    database.updateDispositionRequest(approved);

    final executed = DispositionRequest(
      id: approved.id,
      unitId: approved.unitId,
      policySnapshotJson: approved.policySnapshotJson,
      dueAt: approved.dueAt,
      requestedBy: approved.requestedBy,
      requestedAt: approved.requestedAt,
      status: DispositionStatus.executed,
      approval1By: approved.approval1By,
      approval1At: approved.approval1At,
      approval2By: approved.approval2By,
      approval2At: approved.approval2At,
      executedBy: 'admin',
      executedAt: _preciseTime,
      certificatePath: '/certificate.json',
      certificateSha256: _sha256,
      snapshotPath: '/snapshot.json',
    );
    database.transaction(() {
      database.markUnitDisposed('unit', executed.id, _preciseTime);
      database.updateDispositionRequest(executed);
    });

    expect(database.activeDispositionForUnit('unit'), isNull);
    expect(database.dispositionRequests(), isEmpty);
    expect(database.dispositionRequests(includeExecuted: true).single.status,
        DispositionStatus.executed);
    expect(database.dispositionById(executed.id).certificateSha256, _sha256);
    expect(database.unitById('unit', includeDisposed: true).disposedAt,
        _preciseTime);
    expect(database.unitById('unit', includeDisposed: true).dispositionId,
        executed.id);
    expect(() => database.unitById('unit'), throwsStateError);
    expect(database.unitsFor(database.organization.id).single.id, 'other');
    expect(database.searchUnits('Unit', [AccessLevel.internal]), isEmpty);
    expect(database.countUnits(), 1);
    expect(database.countUnits(includeDisposed: true), 2);
    expect(database.disposedUnitIds(), ['unit']);

    expect(
      () => database.transaction(() {
        database.markUnitDisposed('other', executed.id, _preciseTime);
        throw StateError('rollback');
      }),
      throwsStateError,
    );
    expect(database.unitById('other').disposedAt, isNull);

    final rejected = DispositionRequest(
      id: 'rejected',
      unitId: 'unit',
      policySnapshotJson: '{}',
      dueAt: _createdAt,
      requestedBy: 'requester',
      requestedAt: _createdAt,
      status: DispositionStatus.rejected,
    );
    database.insertDispositionRequest(rejected);
    final next = DispositionRequest(
      id: 'next',
      unitId: 'unit',
      policySnapshotJson: '{}',
      dueAt: _createdAt,
      requestedBy: 'requester',
      requestedAt: _createdAt,
      status: DispositionStatus.requested,
    );
    database.insertDispositionRequest(next);
    expect(database.activeDispositionForUnit('unit')?.id, 'next');
    expect(database.dispositionRequests(), hasLength(2));
  });

  test('v3 snapshot preserves governance and existing audit APIs', () async {
    final root = await _temporaryRoot('a7-governance-snapshot-');
    _createV2Database(root);
    final database = ArchiveDatabase(root);
    addTearDown(() async {
      await database.close();
      await root.delete(recursive: true);
    });
    await database.open();
    final operator =
        database.ensureOperator('Archivist', ArchiveRole.archivist);
    final policy = RetentionPolicy(
      id: 'policy',
      code: 'PERM',
      name: 'Permanent',
      trigger: RetentionTrigger.permanent,
      years: 0,
      permanent: true,
      createdAt: _preciseTime,
    );
    database.insertRetentionPolicy(policy);
    database.upsertRetentionAssignment(RetentionAssignment(
      unitId: 'unit',
      policyId: policy.id,
      triggerDate: null,
      dueAt: null,
      status: RetentionStatus.pendingTrigger,
      assignedBy: operator.id,
      assignedAt: _preciseTime,
    ));
    final request = DispositionRequest(
      id: 'disposition',
      unitId: 'unit',
      policySnapshotJson: '{"code":"PERM"}',
      dueAt: _createdAt,
      requestedBy: operator.id,
      requestedAt: _createdAt,
      status: DispositionStatus.requested,
    );
    database.insertDispositionRequest(request);
    final audit = database.appendAudit(
      actor: operator.name,
      action: 'test.snapshot',
      subjectType: 'unit',
      subjectId: 'unit',
      payload: const {'source': 'v2'},
    );
    expect(database.verifyAuditChain(), isTrue);
    expect(
        () => database.snapshotTo(File(p.join(root.path, 'archive.sqlite3'))),
        throwsA(isA<FileSystemException>()));
    expect(
      () => database.transaction(() => database
          .snapshotTo(File(p.join(root.path, 'during-transaction.sqlite3')))),
      throwsStateError,
    );

    final snapshotRoot = Directory(p.join(root.path, "snap'shot"));
    final snapshotFile = File(p.join(snapshotRoot.path, 'archive.sqlite3'));
    await database.snapshotTo(snapshotFile);
    await database.close();

    expect(ArchiveDatabase.verifyAuditChainFile(snapshotFile), isTrue);
    final snapshot = ArchiveDatabase(snapshotRoot);
    addTearDown(snapshot.close);
    await snapshot.open();
    expect(snapshot.userVersion, 7);
    expect(snapshot.unitById('unit').title, 'Legacy unit');
    expect(snapshot.assignmentForUnit('unit')?.policyId, policy.id);
    expect(snapshot.operators().single.id, operator.id);
    expect(snapshot.dispositionById(request.id).policySnapshotJson,
        request.policySnapshotJson);
    expect(snapshot.auditFor('unit').single.id, audit.id);
    expect(snapshot.verifyAuditChain(), isTrue);
    expect(snapshot.contentForUnit('unit').single.sha256, _sha256);
    expect(snapshot.reportsForUnit('unit').single.status, 'completed');
  });
}

Future<Directory> _temporaryRoot(String prefix) =>
    Directory.systemTemp.createTemp(prefix);

void _seed(
  ArchiveDatabase database,
  String id, {
  String archiveNumber = 'F0001',
  String title = 'Unit',
}) {
  database.ensureOrganization('Organization');
  final repository = database.ensureDefaultRepository();
  if (database.accessionsFor(database.organization.id).isEmpty) {
    database.insertAccession(Accession(
      id: 'accession',
      repositoryId: repository.id,
      title: 'Accession',
      source: 'source',
      status: AccessionStatus.accepted,
      createdAt: _createdAt,
      createdBy: 'admin',
    ));
  }
  database.insertUnit(ArchivalUnit(
    id: id,
    repositoryId: repository.id,
    accessionId: 'accession',
    parentId: null,
    level: ArchivalLevel.file,
    archiveNumber: archiveNumber,
    title: title,
    description: 'Searchable description',
    accessLevel: AccessLevel.internal,
    createdAt: _createdAt,
  ));
}

void _createV2Database(Directory root) {
  root.createSync(recursive: true);
  final handle = sqlite3.open(p.join(root.path, 'archive.sqlite3'));
  try {
    handle.execute('PRAGMA foreign_keys = ON');
    handle.execute(_v1Schema);
    _upgradeFixtureToV2(handle);
    handle.execute(
        "INSERT INTO organizations(id, name) VALUES('org', 'Legacy organization')");
    handle.execute(
        "INSERT INTO repositories(id, organization_id, code, name) VALUES('repo', 'org', 'LOCAL', 'Repository')");
    handle.execute(
        "INSERT INTO accessions(id, organization_id, repository_id, title, source, status, created_at, created_by) VALUES('accession', 'org', 'repo', 'Accession', 'source', 'accepted', 1700000000000, 'admin')");
    handle.execute(
        "INSERT INTO archival_units(id, organization_id, repository_id, accession_id, parent_id, level, archive_number, title, description, access_level, created_at) VALUES('unit', 'org', 'repo', 'accession', NULL, 'file', 'F0001', 'Legacy unit', 'Description', 'internal', 1700000000000)");
    handle.execute(
        "INSERT INTO content_objects(id, organization_id, unit_id, name, mime, size, sha256, created_at, access_level) VALUES('content', 'org', 'unit', 'legacy.txt', 'text/plain', 7, '$_sha256', 1700000000000, 'internal')");
    handle.execute(
        "INSERT INTO preservation_reports(id, organization_id, kind, subject_id, title, status, details_json, created_at) VALUES('report', 'org', 'validation', 'unit', 'Legacy report', 'completed', '{\"legacy\":true}', 1700000000000)");
    handle.execute('PRAGMA user_version = 2');
  } finally {
    handle.dispose();
  }
}

void _upgradeFixtureToV2(Database handle) {
  handle.execute('''
    ALTER TABLE content_objects ADD COLUMN format_id TEXT NOT NULL DEFAULT 'unknown';
    ALTER TABLE content_objects ADD COLUMN format_name TEXT NOT NULL DEFAULT '未知格式';
    ALTER TABLE content_objects ADD COLUMN risk_level TEXT NOT NULL DEFAULT 'unknown';
    ALTER TABLE content_objects ADD COLUMN trust_state TEXT NOT NULL DEFAULT 'legacyUnassessed';
    ALTER TABLE content_objects ADD COLUMN security_state TEXT NOT NULL DEFAULT 'notScanned';
    ALTER TABLE content_objects ADD COLUMN antivirus_scanned INTEGER NOT NULL DEFAULT 0;
    ALTER TABLE content_objects ADD COLUMN assessment_json TEXT;
    ALTER TABLE representations ADD COLUMN source_sha256 TEXT;
    ALTER TABLE representations ADD COLUMN tool TEXT;
    ALTER TABLE representations ADD COLUMN validation_state TEXT NOT NULL DEFAULT 'legacyUnassessed';
    ALTER TABLE representations ADD COLUMN details_json TEXT NOT NULL DEFAULT '{}';
    ALTER TABLE representations ADD COLUMN supersedes_id TEXT REFERENCES representations(id);
    CREATE TABLE preservation_reports (
      id TEXT PRIMARY KEY,
      organization_id TEXT NOT NULL REFERENCES organizations(id),
      kind TEXT NOT NULL,
      subject_id TEXT NOT NULL,
      title TEXT NOT NULL,
      status TEXT NOT NULL,
      details_json TEXT NOT NULL,
      created_at INTEGER NOT NULL
    );
    CREATE TABLE representation_events (
      id TEXT PRIMARY KEY,
      organization_id TEXT NOT NULL REFERENCES organizations(id),
      content_id TEXT NOT NULL REFERENCES content_objects(id),
      representation_id TEXT NOT NULL REFERENCES representations(id),
      action TEXT NOT NULL,
      details_json TEXT NOT NULL,
      created_at INTEGER NOT NULL
    );
    CREATE TABLE replicas (
      id TEXT PRIMARY KEY,
      organization_id TEXT NOT NULL REFERENCES organizations(id),
      name TEXT NOT NULL,
      root_path TEXT NOT NULL,
      enabled INTEGER NOT NULL DEFAULT 1,
      created_at INTEGER NOT NULL
    );
    CREATE TABLE fixity_runs (
      id TEXT PRIMARY KEY,
      organization_id TEXT NOT NULL REFERENCES organizations(id),
      status TEXT NOT NULL,
      started_at INTEGER NOT NULL,
      total INTEGER NOT NULL,
      checked INTEGER NOT NULL,
      damaged INTEGER NOT NULL,
      repaired INTEGER NOT NULL,
      failed INTEGER NOT NULL,
      finished_at INTEGER,
      error TEXT
    );
    CREATE TABLE fixity_findings (
      id TEXT PRIMARY KEY,
      organization_id TEXT NOT NULL REFERENCES organizations(id),
      run_id TEXT NOT NULL REFERENCES fixity_runs(id),
      bitstream_id TEXT NOT NULL REFERENCES bitstreams(id),
      status TEXT NOT NULL,
      detail TEXT NOT NULL,
      checked_at INTEGER NOT NULL
    );
  ''');
}

const _v1Schema = '''
  CREATE TABLE organizations (
    id TEXT PRIMARY KEY,
    name TEXT NOT NULL
  );
  CREATE TABLE repositories (
    id TEXT PRIMARY KEY,
    organization_id TEXT NOT NULL REFERENCES organizations(id),
    code TEXT NOT NULL,
    name TEXT NOT NULL,
    UNIQUE(organization_id, code)
  );
  CREATE TABLE accessions (
    id TEXT PRIMARY KEY,
    organization_id TEXT NOT NULL REFERENCES organizations(id),
    repository_id TEXT NOT NULL REFERENCES repositories(id),
    title TEXT NOT NULL,
    source TEXT NOT NULL,
    status TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    created_by TEXT NOT NULL
  );
  CREATE TABLE archival_units (
    id TEXT PRIMARY KEY,
    organization_id TEXT NOT NULL REFERENCES organizations(id),
    repository_id TEXT NOT NULL REFERENCES repositories(id),
    accession_id TEXT NOT NULL REFERENCES accessions(id),
    parent_id TEXT REFERENCES archival_units(id),
    level TEXT NOT NULL,
    archive_number TEXT NOT NULL,
    title TEXT NOT NULL,
    description TEXT NOT NULL,
    access_level TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    UNIQUE(repository_id, archive_number)
  );
  CREATE TABLE content_objects (
    id TEXT PRIMARY KEY,
    organization_id TEXT NOT NULL REFERENCES organizations(id),
    unit_id TEXT NOT NULL REFERENCES archival_units(id),
    name TEXT NOT NULL,
    mime TEXT NOT NULL,
    size INTEGER NOT NULL,
    sha256 TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    access_level TEXT NOT NULL
  );
  CREATE TABLE bitstreams (
    id TEXT PRIMARY KEY,
    organization_id TEXT NOT NULL REFERENCES organizations(id),
    sha256 TEXT NOT NULL,
    size INTEGER NOT NULL,
    object_key TEXT NOT NULL,
    UNIQUE(organization_id, sha256)
  );
  CREATE TABLE representations (
    id TEXT PRIMARY KEY,
    organization_id TEXT NOT NULL REFERENCES organizations(id),
    content_id TEXT NOT NULL REFERENCES content_objects(id),
    role TEXT NOT NULL,
    bitstream_id TEXT NOT NULL REFERENCES bitstreams(id),
    format TEXT NOT NULL,
    created_at INTEGER NOT NULL
  );
  CREATE TABLE archive_metadata (
    id TEXT PRIMARY KEY,
    organization_id TEXT NOT NULL REFERENCES organizations(id),
    subject_type TEXT NOT NULL,
    subject_id TEXT NOT NULL,
    schema_version TEXT NOT NULL,
    key TEXT NOT NULL,
    value TEXT NOT NULL,
    UNIQUE(organization_id, subject_type, subject_id, key)
  );
  CREATE TABLE archive_packages (
    id TEXT PRIMARY KEY,
    organization_id TEXT NOT NULL REFERENCES organizations(id),
    accession_id TEXT NOT NULL REFERENCES accessions(id),
    unit_id TEXT REFERENCES archival_units(id),
    type TEXT NOT NULL,
    root_path TEXT NOT NULL,
    manifest_path TEXT NOT NULL,
    status TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    expires_at INTEGER,
    watermark TEXT
  );
  CREATE TABLE validation_reports (
    id TEXT PRIMARY KEY,
    organization_id TEXT NOT NULL REFERENCES organizations(id),
    package_id TEXT NOT NULL REFERENCES archive_packages(id),
    valid INTEGER NOT NULL,
    file_count INTEGER NOT NULL,
    total_bytes INTEGER NOT NULL,
    errors_json TEXT NOT NULL,
    created_at INTEGER NOT NULL
  );
  CREATE TABLE archive_counters (
    organization_id TEXT NOT NULL REFERENCES organizations(id),
    repository_id TEXT NOT NULL REFERENCES repositories(id),
    counter_key TEXT NOT NULL,
    value INTEGER NOT NULL,
    PRIMARY KEY(organization_id, repository_id, counter_key)
  );
  CREATE TABLE settings (
    organization_id TEXT NOT NULL REFERENCES organizations(id),
    key TEXT NOT NULL,
    value TEXT NOT NULL,
    PRIMARY KEY(organization_id, key)
  );
  CREATE TABLE audit_events (
    id TEXT PRIMARY KEY,
    organization_id TEXT NOT NULL REFERENCES organizations(id),
    sequence INTEGER NOT NULL,
    actor TEXT NOT NULL,
    action TEXT NOT NULL,
    subject_type TEXT NOT NULL,
    subject_id TEXT NOT NULL,
    payload_json TEXT NOT NULL,
    previous_hash TEXT NOT NULL,
    event_hash TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    UNIQUE(organization_id, sequence)
  );
''';
