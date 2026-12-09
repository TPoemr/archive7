import 'dart:io';

import 'package:archive7/core/archive/archive_database.dart';
import 'package:archive7/core/archive/archive_models.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

const _sha256 =
    'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';

void main() {
  test(
      'v1 database migrates through v2 to v7 without inventing assessment data',
      () async {
    final root = await Directory.systemTemp.createTemp('a7-db-v1-');
    addTearDown(() => root.delete(recursive: true));
    final file = File(p.join(root.path, 'archive.sqlite3'));
    final legacy = sqlite3.open(file.path);
    legacy.execute('PRAGMA foreign_keys = ON');
    legacy.execute(_v1Schema);
    legacy.execute(
      "INSERT INTO organizations(id, name) VALUES('org', 'Legacy organization')",
    );
    legacy.execute(
      "INSERT INTO repositories(id, organization_id, code, name) VALUES('repo', 'org', 'LOCAL', 'Repository')",
    );
    legacy.execute(
      "INSERT INTO accessions(id, organization_id, repository_id, title, source, status, created_at, created_by) VALUES('accession', 'org', 'repo', 'Accession', 'source', 'accepted', 1700000000000, 'admin')",
    );
    legacy.execute(
      "INSERT INTO archival_units(id, organization_id, repository_id, accession_id, parent_id, level, archive_number, title, description, access_level, created_at) VALUES('unit', 'org', 'repo', 'accession', NULL, 'file', 'F0001', 'Legacy unit', 'Description', 'internal', 1700000000000)",
    );
    legacy.execute(
      "INSERT INTO content_objects(id, organization_id, unit_id, name, mime, size, sha256, created_at, access_level) VALUES('content', 'org', 'unit', 'legacy.txt', 'text/plain', 7, '$_sha256', 1700000000000, 'internal')",
    );
    legacy.execute(
      "INSERT INTO bitstreams(id, organization_id, sha256, size, object_key) VALUES('bitstream', 'org', '$_sha256', 7, 'objects/aa/aa/$_sha256')",
    );
    legacy.execute(
      "INSERT INTO representations(id, organization_id, content_id, role, bitstream_id, format, created_at) VALUES('representation', 'org', 'content', 'original', 'bitstream', 'text/plain', 1700000000000)",
    );
    legacy.execute('PRAGMA user_version = 1');
    legacy.dispose();

    final database = ArchiveDatabase(root);
    addTearDown(database.close);
    await database.open();

    expect(database.userVersion, 7);
    expect(database.unitById('unit').title, 'Legacy unit');
    final content = database.contentForUnit('unit').single;
    expect(content.id, 'content');
    expect(content.sha256, _sha256);
    expect(content.assessment, isNull);
    final representation = database.representationsForContent('content').single;
    expect(representation.role, RepresentationRole.original);
    expect(representation.sourceSha256, _sha256);
    expect(representation.tool, isNull);
    expect(representation.validationState,
        ArchiveValidationState.legacyUnassessed);
    expect(representation.detailsJson, '{}');
    expect(database.bitstreamById('bitstream').objectKey,
        'objects/aa/aa/$_sha256');

    final migrated = sqlite3.open(file.path);
    try {
      final assessment = migrated.select(
        'SELECT format_id, format_name, risk_level, trust_state, security_state, antivirus_scanned, assessment_json FROM content_objects WHERE id = ?',
        ['content'],
      ).single;
      expect(assessment['format_id'], 'unknown');
      expect(assessment['risk_level'], 'unknown');
      expect(assessment['trust_state'], 'legacyUnassessed');
      expect(assessment['security_state'], 'notScanned');
      expect(assessment['antivirus_scanned'], 0);
      expect(assessment['assessment_json'], isNull);
      final tables = migrated
          .select("SELECT name FROM sqlite_master WHERE type = 'table'")
          .map((row) => row.values.single)
          .toSet();
      expect(
        tables,
        containsAll([
          'preservation_reports',
          'representation_events',
          'replicas',
          'fixity_runs',
          'fixity_findings',
        ]),
      );
    } finally {
      migrated.dispose();
    }

    await database.close();
    final newer = sqlite3.open(file.path);
    newer.execute('PRAGMA user_version = 8');
    newer.dispose();
    final unsupported = ArchiveDatabase(root);
    await expectLater(
      unsupported.open(),
      throwsA(isA<StateError>().having(
        (error) => error.message,
        'message',
        contains('version 8'),
      )),
    );
    expect(unsupported.isOpen, isFalse);
  });

  test('failed v1 migration rolls back columns, tables, and version', () async {
    final root = await Directory.systemTemp.createTemp('a7-db-rollback-');
    addTearDown(() => root.delete(recursive: true));
    final file = File(p.join(root.path, 'archive.sqlite3'));
    final legacy = sqlite3.open(file.path);
    legacy.execute(_v1Schema);
    legacy.execute('CREATE TABLE preservation_reports(dummy TEXT)');
    legacy.execute('PRAGMA user_version = 1');
    legacy.dispose();

    final database = ArchiveDatabase(root);
    await expectLater(database.open(), throwsA(isA<SqliteException>()));
    expect(database.isOpen, isFalse);

    final unchanged = sqlite3.open(file.path);
    try {
      expect(
        unchanged.select('PRAGMA user_version').single.values.single,
        1,
      );
      final contentColumns = unchanged
          .select('PRAGMA table_info(content_objects)')
          .map((row) => row['name'])
          .toSet();
      final representationColumns = unchanged
          .select('PRAGMA table_info(representations)')
          .map((row) => row['name'])
          .toSet();
      expect(contentColumns, isNot(contains('trust_state')));
      expect(representationColumns, isNot(contains('source_sha256')));
      expect(
        unchanged.select(
          "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'fixity_runs'",
        ),
        isEmpty,
      );
    } finally {
      unchanged.dispose();
    }
  });

  test('v5 persistence APIs survive a standalone snapshot and relocation',
      () async {
    final root = await Directory.systemTemp.createTemp('a7-db-v2-');
    addTearDown(() => root.delete(recursive: true));
    final database = ArchiveDatabase(root);
    addTearDown(database.close);
    await database.open();
    database.ensureOrganization('Organization');
    final repository = database.ensureDefaultRepository();
    final createdAt = DateTime.utc(2026, 1, 2, 3, 4, 5);
    database.insertAccession(Accession(
      id: 'accession',
      repositoryId: repository.id,
      title: 'Accession',
      source: 'source',
      status: AccessionStatus.accepted,
      createdAt: createdAt,
      createdBy: 'admin',
    ));
    database.insertUnit(ArchivalUnit(
      id: 'unit',
      repositoryId: repository.id,
      accessionId: 'accession',
      parentId: null,
      level: ArchivalLevel.file,
      archiveNumber: 'F0001',
      title: 'Unit',
      description: 'Description',
      accessLevel: AccessLevel.internal,
      createdAt: createdAt,
    ));
    const assessment = ArchiveFileAssessment(
      formatId: 'fmt/1',
      formatName: 'Plain text',
      mime: 'text/plain',
      risk: ArchiveRiskLevel.low,
      trustState: ArchiveTrustState.verified,
      securityState: ArchiveSecurityState.clean,
      antivirusScanned: true,
      findings: ['No findings'],
    );
    database.insertContent(ContentObject(
      id: 'content',
      unitId: 'unit',
      name: 'content.txt',
      mime: 'text/plain',
      size: 7,
      sha256: _sha256,
      createdAt: createdAt,
      accessLevel: AccessLevel.internal,
      assessment: assessment,
    ));
    const bitstream = Bitstream(
      id: 'bitstream',
      sha256: _sha256,
      size: 7,
      objectKey: 'objects/aa/aa/$_sha256',
    );
    database.insertBitstream(bitstream);
    database.insertRepresentation(Representation(
      id: 'representation',
      contentId: 'content',
      role: RepresentationRole.original,
      bitstreamId: bitstream.id,
      format: 'text/plain',
      createdAt: createdAt,
      sourceSha256: _sha256,
      tool: 'test-tool',
      validationState: ArchiveValidationState.validated,
      detailsJson: '{"validator":"test"}',
    ));
    expect(database.allBitstreams().single.sha256, _sha256);
    expect(database.contentForUnit('unit').single.assessment?.toJson(),
        assessment.toJson());
    final loadedRepresentation =
        database.representationsForContent('content').single;
    expect(loadedRepresentation.sourceSha256, _sha256);
    expect(loadedRepresentation.tool, 'test-tool');
    expect(
        loadedRepresentation.validationState, ArchiveValidationState.validated);
    expect(loadedRepresentation.detailsJson, '{"validator":"test"}');

    final report = PreservationReport(
      id: 'report',
      kind: 'validation',
      subjectId: 'unit',
      title: 'Report',
      status: 'completed',
      detailsJson: '{"valid":true}',
      createdAt: createdAt,
    );
    database.insertPreservationReport(report);
    expect(database.reportsForUnit('unit').single.id, report.id);
    final event = RepresentationEvent(
      id: 'event',
      contentId: 'content',
      representationId: 'representation',
      action: 'created',
      detailsJson: '{"source":"test"}',
      createdAt: createdAt,
    );
    database.insertRepresentationEvent(event);
    expect(database.eventsForUnit('unit').single.id, event.id);

    database.insertReplica(ArchiveReplica(
      id: 'replica',
      name: 'Replica',
      rootPath: p.join(root.path, 'replica'),
      enabled: true,
      createdAt: createdAt,
    ));
    database.insertReplica(ArchiveReplica(
      id: 'deleted-replica',
      name: 'Deleted',
      rootPath: p.join(root.path, 'deleted-replica'),
      enabled: true,
      createdAt: createdAt,
    ));
    database.setReplicaEnabled('replica', false);
    database.deleteReplica('deleted-replica');
    expect(database.replicas().single.enabled, isFalse);
    expect(database.getSetting('missing'), isNull);
    database.setSetting('fixity.intervalDays', '7');
    database.setSetting('fixity.intervalDays', '14');
    expect(database.getSetting('fixity.intervalDays'), '14');

    final run = database.createFixityRun('run');
    expect(database.activeFixityRun()?.id, run.id);
    expect(
      () => database.createFixityRun('second-active-run'),
      throwsA(isA<SqliteException>()),
    );
    final checkedAt = createdAt.add(const Duration(microseconds: 123456));
    database.insertFixityFinding(ArchiveFixityFinding(
      id: 'finding',
      runId: run.id,
      bitstreamId: bitstream.id,
      status: ArchiveFixityFindingStatus.ok,
      detail: 'Verified',
      checkedAt: checkedAt,
    ));
    final finished = ArchiveFixityRun(
      id: run.id,
      status: ArchiveJobStatus.completed,
      startedAt: run.startedAt,
      finishedAt: checkedAt,
      total: 1,
      checked: 1,
      damaged: 0,
      repaired: 0,
      failed: 0,
    );
    database.updateFixityRun(finished);
    expect(database.activeFixityRun(), isNull);
    expect(database.fixityRunById(run.id)?.status, ArchiveJobStatus.completed);
    expect(database.latestFixityRun()?.checked, 1);
    expect(database.fixityFindingsForRun(run.id).single.checkedAt, checkedAt);

    final oldRoot = p.join(root.path, 'old-packages');
    final newRoot = p.join(root.path, 'new-packages');
    database.insertPackage(ArchivePackage(
      id: 'package',
      accessionId: 'accession',
      type: ArchivePackageType.aip,
      rootPath: p.join(oldRoot, 'aip'),
      manifestPath: p.join(oldRoot, 'aip', 'manifest.json'),
      status: ArchiveJobStatus.completed,
      createdAt: createdAt,
    ));
    final outsideRoot = '$oldRoot-other/aip';
    database.insertPackage(ArchivePackage(
      id: 'outside-package',
      accessionId: 'accession',
      type: ArchivePackageType.aip,
      rootPath: outsideRoot,
      manifestPath: '$outsideRoot/manifest.json',
      status: ArchiveJobStatus.completed,
      createdAt: createdAt,
    ));

    final snapshotRoot = Directory(p.join(root.path, "snap'shot"));
    final snapshotFile = File(p.join(snapshotRoot.path, 'archive.sqlite3'));
    await database.snapshotTo(snapshotFile);
    await database.close();
    expect(snapshotFile.existsSync(), isTrue);
    expect(File('${snapshotFile.path}-wal').existsSync(), isFalse);

    final snapshot = ArchiveDatabase(snapshotRoot);
    addTearDown(snapshot.close);
    await snapshot.open();
    expect(snapshot.userVersion, 7);
    expect(snapshot.contentForUnit('unit').single.assessment?.toJson(),
        assessment.toJson());
    expect(
        snapshot.reportsForUnit('unit').single.detailsJson, '{"valid":true}');
    expect(snapshot.eventsForUnit('unit').single.action, 'created');
    expect(snapshot.replicas().single.id, 'replica');
    expect(snapshot.replicas().single.enabled, isFalse);
    expect(snapshot.getSetting('fixity.intervalDays'), '14');
    expect(snapshot.latestFixityRun()?.status, ArchiveJobStatus.completed);
    expect(snapshot.fixityFindingsForRun('run').single.detail, 'Verified');
    await snapshot.close();

    await ArchiveDatabase.relocatePackageRoots(snapshotFile, oldRoot, newRoot);
    final relocated = ArchiveDatabase(snapshotRoot);
    addTearDown(relocated.close);
    await relocated.open();
    expect(relocated.packageById('package').rootPath, p.join(newRoot, 'aip'));
    expect(relocated.packageById('package').manifestPath,
        p.join(newRoot, 'aip', 'manifest.json'));
    expect(relocated.packageById('outside-package').rootPath, outsideRoot);
  });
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
  CREATE INDEX idx_repositories_org ON repositories(organization_id);
  CREATE INDEX idx_accessions_scope ON accessions(organization_id, repository_id);
  CREATE INDEX idx_units_scope ON archival_units(organization_id, repository_id);
  CREATE INDEX idx_units_parent ON archival_units(organization_id, parent_id);
  CREATE INDEX idx_content_unit ON content_objects(organization_id, unit_id);
  CREATE INDEX idx_metadata_subject ON archive_metadata(organization_id, subject_type, subject_id);
  CREATE INDEX idx_packages_accession ON archive_packages(organization_id, accession_id);
  CREATE INDEX idx_audit_subject ON audit_events(organization_id, subject_id, sequence);
''';
