import 'dart:io';

import 'package:archive7/core/archive/archive_database.dart';
import 'package:archive7/core/archive/archive_models.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

const _sha256 =
    'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
final _createdAt = DateTime.utc(2026, 2, 3, 4, 5, 6, 7, 8);

void main() {
  test('fresh database creates the complete v4 schema', () async {
    final root = await _temporaryRoot('a7-interop-fresh-');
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
          'archive_content_index',
          'archive_content_fts',
          'dip_access_requests',
          'interoperability_packages',
        }),
      );
      final packageColumns = handle
          .select('PRAGMA table_info(archive_packages)')
          .map((row) => row['name'] as String)
          .toSet();
      expect(packageColumns, containsAll({'access_request_id', 'revoked_at'}));
      final triggers = handle
          .select("SELECT name FROM sqlite_master WHERE type = 'trigger'")
          .map((row) => row['name'] as String)
          .toSet();
      expect(
        triggers,
        containsAll({
          'archive_content_index_after_insert',
          'archive_content_index_after_update',
          'archive_content_index_after_delete',
        }),
      );
      final indexes = handle
          .select("SELECT name FROM sqlite_master WHERE type = 'index'")
          .map((row) => row['name'] as String)
          .toSet();
      expect(
        indexes,
        containsAll({
          'idx_content_index_status',
          'idx_content_index_source',
          'idx_packages_access_request',
          'idx_dip_requests_unit',
          'idx_dip_requests_status',
          'idx_interoperability_packages_latest',
          'idx_interoperability_packages_type',
        }),
      );
      expect(handle.select('PRAGMA foreign_key_check'), isEmpty);
    } finally {
      handle.dispose();
    }
  });

  test('v3 migrates atomically to v4 and preserves existing rows', () async {
    final root = await _temporaryRoot('a7-interop-v3-');
    _createV3Database(root);
    final database = ArchiveDatabase(root);
    addTearDown(() async {
      await database.close();
      await root.delete(recursive: true);
    });
    await database.open();

    expect(database.userVersion, 7);
    expect(database.unitById('unit').title, 'Legacy unit');
    expect(database.contentForUnit('unit').single.sha256, _sha256);
    final package = database.packageById('package');
    expect(package.rootPath, '/legacy/package');
    expect(package.accessRequestId, isNull);
    expect(package.revokedAt, isNull);
    expect(database.indexedContentCount(), 0);
    expect(database.dipAccessRequests(), isEmpty);
    expect(database.interoperabilityPackages(), isEmpty);

    final handle = sqlite3.open(p.join(root.path, 'archive.sqlite3'),
        mode: OpenMode.readOnly);
    try {
      final columns = handle
          .select('PRAGMA table_info(archive_packages)')
          .map((row) => row['name'] as String)
          .toSet();
      expect(columns, containsAll({'access_request_id', 'revoked_at'}));
      expect(handle.select('PRAGMA foreign_key_check'), isEmpty);
    } finally {
      handle.dispose();
    }
  });

  test('failed v3 to v4 migration rolls back columns, tables, and version',
      () async {
    final root = await _temporaryRoot('a7-interop-rollback-');
    final fixture = sqlite3.open(p.join(root.path, 'archive.sqlite3'));
    fixture.execute(_v3Schema);
    fixture.execute('CREATE TABLE archive_content_index(dummy TEXT)');
    fixture.execute("INSERT INTO archive_content_index VALUES('untouched')");
    fixture.execute('PRAGMA user_version = 3');
    fixture.dispose();

    final database = ArchiveDatabase(root);
    await expectLater(database.open(), throwsA(isA<SqliteException>()));
    expect(database.isOpen, isFalse);

    final handle = sqlite3.open(p.join(root.path, 'archive.sqlite3'),
        mode: OpenMode.readOnly);
    try {
      expect(handle.select('PRAGMA user_version').single.values.single, 3);
      final columns = handle
          .select('PRAGMA table_info(archive_packages)')
          .map((row) => row['name'] as String)
          .toSet();
      expect(columns, isNot(contains('access_request_id')));
      expect(columns, isNot(contains('revoked_at')));
      expect(
        handle.select(
          "SELECT name FROM sqlite_master WHERE name = 'dip_access_requests'",
        ),
        isEmpty,
      );
      expect(
        handle
            .select('SELECT dummy FROM archive_content_index')
            .single
            .values
            .single,
        'untouched',
      );
    } finally {
      handle.dispose();
      await root.delete(recursive: true);
    }
  });

  test('v8 and newer databases are rejected without modification', () async {
    final root = await _temporaryRoot('a7-interop-v5-');
    final fixture = sqlite3.open(p.join(root.path, 'archive.sqlite3'));
    fixture.execute(_v3Schema);
    fixture.execute('PRAGMA user_version = 8');
    fixture.dispose();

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

    final handle = sqlite3.open(p.join(root.path, 'archive.sqlite3'),
        mode: OpenMode.readOnly);
    try {
      expect(handle.select('PRAGMA user_version').single.values.single, 8);
      expect(
        handle.select(
          "SELECT name FROM sqlite_master WHERE name = 'dip_access_requests'",
        ),
        isEmpty,
      );
    } finally {
      handle.dispose();
      await root.delete(recursive: true);
    }
  });

  test('content index uses FTS and enforces access-level filtering', () async {
    final root = await _temporaryRoot('a7-interop-content-');
    final database = ArchiveDatabase(root);
    addTearDown(() async {
      await database.close();
      await root.delete(recursive: true);
    });
    await database.open();
    _seed(database, confidential: true);
    final updatedAt = _createdAt.add(const Duration(microseconds: 123));
    database.upsertContentIndex(ContentIndexEntry(
      contentId: 'content',
      text: 'quarterly budget memorandum',
      sourceSha256: _sha256,
      extractor: 'plain-text',
      status: ContentIndexStatus.indexed,
      updatedAt: updatedAt,
    ));
    database.upsertContentIndex(ContentIndexEntry(
      contentId: 'confidential-content',
      text: 'quarterly budget memorandum',
      sourceSha256: _sha256,
      extractor: 'plain-text',
      status: ContentIndexStatus.indexed,
      updatedAt: updatedAt,
    ));
    database.upsertContentIndex(ContentIndexEntry(
      contentId: 'pending-content',
      text: 'quarterly budget memorandum',
      sourceSha256: _sha256,
      extractor: 'plain-text',
      status: ContentIndexStatus.pending,
      updatedAt: updatedAt,
    ));

    final entry = database.contentIndexFor('content');
    expect(entry?.text, 'quarterly budget memorandum');
    expect(entry?.status, ContentIndexStatus.indexed);
    expect(entry?.updatedAt, updatedAt);
    expect(database.contentIndexFor('missing'), isNull);
    expect(database.indexedContentCount(), 2);
    expect(
        database.indexedContentCount(accessLevels: [AccessLevel.internal]), 1);
    expect(
        database.indexedContentCount(accessLevels: [AccessLevel.confidential]),
        1);
    expect(database.indexedContentCount(accessLevels: []), 0);

    final internal = database.searchContent(
      'quarterly budget',
      [AccessLevel.internal],
    );
    expect(internal, hasLength(1));
    expect(internal.single['content_id'], 'content');
    expect(internal.single['unit_id'], 'unit');
    expect(internal.single['snippet'], contains('budget'));
    expect(
      database.searchContent('budget', [AccessLevel.restricted]),
      isEmpty,
    );
    expect(database.searchContent('budget', []), isEmpty);
    expect(database.searchContent('   ', [AccessLevel.internal]), isEmpty);
    expect(database.searchContent('budget', [AccessLevel.internal], limit: 0),
        isEmpty);

    database.upsertContentIndex(ContentIndexEntry(
      contentId: 'content',
      text: 'annual financial statement',
      sourceSha256: _sha256,
      extractor: 'office',
      status: ContentIndexStatus.indexed,
      updatedAt: updatedAt.add(const Duration(seconds: 1)),
    ));
    expect(database.searchContent('budget', [AccessLevel.internal]), isEmpty);
    expect(
      database
          .searchContent('annual', [AccessLevel.internal]).single['content_id'],
      'content',
    );

    database.deleteContentIndex('content');
    expect(database.contentIndexFor('content'), isNull);
    expect(database.searchContent('annual', [AccessLevel.internal]), isEmpty);
    expect(database.indexedContentCount(), 1);
  });

  test('DIP access requests persist, filter, and update', () async {
    final root = await _temporaryRoot('a7-interop-dip-');
    final database = ArchiveDatabase(root);
    addTearDown(() async {
      await database.close();
      await root.delete(recursive: true);
    });
    await database.open();
    _seed(database, confidential: true);

    final requested = DipAccessRequest(
      id: 'requested',
      unitId: 'unit',
      requestedBy: 'reader',
      reason: 'Research',
      status: DipAccessStatus.requested,
      watermark: 'internal',
      requestedExpiresAt: _createdAt.add(const Duration(days: 7)),
      createdAt: _createdAt,
    );
    final rejected = DipAccessRequest(
      id: 'rejected',
      unitId: 'confidential-unit',
      requestedBy: 'reader',
      reason: 'Research',
      status: DipAccessStatus.rejected,
      rejectedReason: 'Not authorized',
      createdAt: _createdAt.add(const Duration(seconds: 1)),
    );
    database.insertDipAccessRequest(requested);
    database.insertDipAccessRequest(rejected);

    expect(database.dipAccessRequestById('requested'), isNotNull);
    expect(database.dipAccessRequestById('missing'), isNull);
    expect(database.dipAccessRequests().map((item) => item.id), ['requested']);
    expect(database.dipAccessRequests(unitId: 'confidential-unit'), isEmpty);
    expect(
      database.dipAccessRequests(includeClosed: true).map((item) => item.id),
      ['rejected', 'requested'],
    );

    final approved = DipAccessRequest(
      id: requested.id,
      unitId: requested.unitId,
      requestedBy: requested.requestedBy,
      reason: requested.reason,
      status: DipAccessStatus.approved,
      watermark: requested.watermark,
      requestedExpiresAt: requested.requestedExpiresAt,
      approvedBy: 'archivist',
      approvedAt: _createdAt.add(const Duration(hours: 1)),
      createdAt: requested.createdAt,
    );
    database.updateDipAccessRequest(approved);
    final loaded = database.dipAccessRequestById('requested')!;
    expect(loaded.status, DipAccessStatus.approved);
    expect(loaded.approvedBy, 'archivist');
    expect(loaded.approvedAt, approved.approvedAt);
    expect(loaded.requestedExpiresAt, approved.requestedExpiresAt);

    database.updateDipAccessRequest(DipAccessRequest(
      id: approved.id,
      unitId: approved.unitId,
      requestedBy: approved.requestedBy,
      reason: approved.reason,
      status: DipAccessStatus.revoked,
      watermark: approved.watermark,
      requestedExpiresAt: approved.requestedExpiresAt,
      approvedBy: approved.approvedBy,
      approvedAt: approved.approvedAt,
      rejectedReason: 'Access withdrawn',
      createdAt: approved.createdAt,
    ));
    expect(database.dipAccessRequests(), isEmpty);
    expect(database.dipAccessRequests(includeClosed: true), hasLength(2));
  });

  test('interoperability packages persist, list, and update', () async {
    final root = await _temporaryRoot('a7-interop-package-');
    final database = ArchiveDatabase(root);
    addTearDown(() async {
      await database.close();
      await root.delete(recursive: true);
    });
    await database.open();
    database.ensureOrganization('Organization');

    final older = InteroperabilityPackage(
      id: 'older',
      packageType: StandardPackageType.sip,
      direction: StandardPackageDirection.import,
      rootPath: '/packages/older',
      manifestSha256: _sha256,
      status: StandardPackageStatus.validating,
      detailsJson: '{"source":"test"}',
      createdAt: _createdAt,
    );
    final newer = InteroperabilityPackage(
      id: 'newer',
      packageType: StandardPackageType.dip,
      direction: StandardPackageDirection.export,
      rootPath: '/packages/newer',
      manifestSha256: _sha256,
      status: StandardPackageStatus.valid,
      detailsJson: '{"files":1}',
      createdAt: _createdAt.add(const Duration(seconds: 1)),
    );
    database.insertInteroperabilityPackage(older);
    database.insertInteroperabilityPackage(newer);

    expect(database.interoperabilityPackageById('missing'), isNull);
    expect(
        database.interoperabilityPackageById('older')?.createdAt, _createdAt);
    expect(database.interoperabilityPackages().map((item) => item.id),
        ['newer', 'older']);
    expect(database.interoperabilityPackages(limit: 1).single.id, 'newer');
    expect(database.interoperabilityPackages(limit: 0), isEmpty);

    final completed = InteroperabilityPackage(
      id: newer.id,
      packageType: newer.packageType,
      direction: newer.direction,
      rootPath: newer.rootPath,
      manifestSha256: newer.manifestSha256,
      status: StandardPackageStatus.completed,
      detailsJson: '{"files":1,"valid":true}',
      createdAt: newer.createdAt,
    );
    database.updateInteroperabilityPackage(completed);
    final loaded = database.interoperabilityPackageById('newer')!;
    expect(loaded.status, StandardPackageStatus.completed);
    expect(loaded.detailsJson, completed.detailsJson);
    expect(loaded.direction, StandardPackageDirection.export);
  });

  test('restore relocation updates interoperability package paths', () async {
    final root = await _temporaryRoot('a7-interop-relocate-');
    final database = ArchiveDatabase(root);
    await database.open();
    _seed(database);
    database.insertInteroperabilityPackage(InteroperabilityPackage(
      id: 'standard-package',
      packageType: StandardPackageType.aip,
      direction: StandardPackageDirection.export,
      rootPath: p.join(root.path, 'packages', 'aip'),
      manifestSha256: _sha256,
      status: StandardPackageStatus.completed,
      detailsJson: '{}',
      createdAt: _createdAt,
    ));
    final restoredRoot = Directory(p.join(root.path, 'restored'));
    final snapshotFile = File(p.join(restoredRoot.path, 'archive.sqlite3'));
    await database.snapshotTo(snapshotFile);
    await database.close();
    await ArchiveDatabase.relocatePackageRoots(
        snapshotFile, root.path, restoredRoot.path);
    final restored = ArchiveDatabase(restoredRoot);
    addTearDown(restored.close);
    await restored.open();
    expect(restored.interoperabilityPackageById('standard-package')?.rootPath,
        p.join(restoredRoot.path, 'packages', 'aip'));
  });

  test('v4 data survives a standalone snapshot', () async {
    final root = await _temporaryRoot('a7-interop-snapshot-');
    final database = ArchiveDatabase(root);
    addTearDown(() async {
      await database.close();
      await root.delete(recursive: true);
    });
    await database.open();
    _seed(database, confidential: true);
    database.upsertContentIndex(ContentIndexEntry(
      contentId: 'content',
      text: 'snapshot searchable text',
      sourceSha256: _sha256,
      extractor: 'plain-text',
      status: ContentIndexStatus.indexed,
      updatedAt: _createdAt,
    ));
    final request = DipAccessRequest(
      id: 'request',
      unitId: 'unit',
      requestedBy: 'reader',
      reason: 'Snapshot',
      status: DipAccessStatus.approved,
      approvedBy: 'archivist',
      approvedAt: _createdAt,
      createdAt: _createdAt,
    );
    database.insertDipAccessRequest(request);
    final standardPackage = InteroperabilityPackage(
      id: 'standard-package',
      packageType: StandardPackageType.aip,
      direction: StandardPackageDirection.export,
      rootPath: '/packages/aip',
      manifestSha256: _sha256,
      status: StandardPackageStatus.completed,
      detailsJson: '{"snapshot":true}',
      createdAt: _createdAt,
    );
    database.insertInteroperabilityPackage(standardPackage);
    final revokedAt = _createdAt.add(const Duration(hours: 1));
    database.insertPackage(ArchivePackage(
      id: 'package',
      accessionId: 'accession',
      type: ArchivePackageType.dip,
      rootPath: '/packages/dip',
      manifestPath: '/packages/dip/manifest.json',
      status: ArchiveJobStatus.completed,
      createdAt: _createdAt,
      accessRequestId: request.id,
      revokedAt: revokedAt,
    ));

    final snapshotRoot = Directory(p.join(root.path, "snap'shot"));
    final snapshotFile = File(p.join(snapshotRoot.path, 'archive.sqlite3'));
    await database.snapshotTo(snapshotFile);
    await database.close();

    final snapshot = ArchiveDatabase(snapshotRoot);
    addTearDown(snapshot.close);
    await snapshot.open();
    expect(snapshot.userVersion, 7);
    expect(snapshot.indexedContentCount(), 1);
    expect(
      snapshot.searchContent(
          'searchable', [AccessLevel.internal]).single['content_id'],
      'content',
    );
    expect(snapshot.dipAccessRequestById('request')?.status,
        DipAccessStatus.approved);
    expect(
        snapshot.interoperabilityPackageById('standard-package')?.detailsJson,
        '{"snapshot":true}');
    final package = snapshot.packageById('package');
    expect(package.accessRequestId, 'request');
    expect(package.revokedAt, revokedAt);
  });
}

Future<Directory> _temporaryRoot(String prefix) =>
    Directory.systemTemp.createTemp(prefix);

void _seed(ArchiveDatabase database, {bool confidential = false}) {
  database.ensureOrganization('Organization');
  final repository = database.ensureDefaultRepository();
  database.insertAccession(Accession(
    id: 'accession',
    repositoryId: repository.id,
    title: 'Accession',
    source: 'source',
    status: AccessionStatus.accepted,
    createdAt: _createdAt,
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
    createdAt: _createdAt,
  ));
  database.insertContent(ContentObject(
    id: 'content',
    unitId: 'unit',
    name: 'content.txt',
    mime: 'text/plain',
    size: 7,
    sha256: _sha256,
    createdAt: _createdAt,
    accessLevel: AccessLevel.internal,
  ));
  if (confidential) {
    database.insertUnit(ArchivalUnit(
      id: 'confidential-unit',
      repositoryId: repository.id,
      accessionId: 'accession',
      parentId: null,
      level: ArchivalLevel.file,
      archiveNumber: 'F0002',
      title: 'Confidential unit',
      description: 'Description',
      accessLevel: AccessLevel.confidential,
      createdAt: _createdAt,
    ));
    database.insertContent(ContentObject(
      id: 'confidential-content',
      unitId: 'confidential-unit',
      name: 'confidential.txt',
      mime: 'text/plain',
      size: 7,
      sha256: _sha256,
      createdAt: _createdAt,
      accessLevel: AccessLevel.confidential,
    ));
  }
  database.insertContent(ContentObject(
    id: 'pending-content',
    unitId: 'unit',
    name: 'pending.txt',
    mime: 'text/plain',
    size: 7,
    sha256: _sha256,
    createdAt: _createdAt,
    accessLevel: AccessLevel.internal,
  ));
}

void _createV3Database(Directory root) {
  final handle = sqlite3.open(p.join(root.path, 'archive.sqlite3'));
  try {
    handle.execute(_v3Schema);
    handle.execute(
      "INSERT INTO organizations(id, name) VALUES('org', 'Legacy organization')",
    );
    handle.execute(
      "INSERT INTO repositories(id, organization_id, code, name) VALUES('repo', 'org', 'LOCAL', 'Repository')",
    );
    handle.execute(
      "INSERT INTO accessions(id, organization_id, repository_id, title, source, status, created_at, created_by) VALUES('accession', 'org', 'repo', 'Accession', 'source', 'accepted', 1700000000000, 'admin')",
    );
    handle.execute(
      "INSERT INTO archival_units(id, organization_id, repository_id, accession_id, parent_id, level, archive_number, title, description, access_level, created_at) VALUES('unit', 'org', 'repo', 'accession', NULL, 'file', 'F0001', 'Legacy unit', 'Description', 'internal', 1700000000000)",
    );
    handle.execute(
      "INSERT INTO content_objects(id, organization_id, unit_id, name, mime, size, sha256, created_at, access_level) VALUES('content', 'org', 'unit', 'legacy.txt', 'text/plain', 7, '$_sha256', 1700000000000, 'internal')",
    );
    handle.execute(
      "INSERT INTO archive_packages(id, organization_id, accession_id, unit_id, type, root_path, manifest_path, status, created_at) VALUES('package', 'org', 'accession', 'unit', 'aip', '/legacy/package', '/legacy/package/manifest.json', 'completed', 1700000000000)",
    );
    handle.execute('PRAGMA user_version = 3');
  } finally {
    handle.dispose();
  }
}

const _v3Schema = '''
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
    disposed_at INTEGER,
    disposition_id TEXT,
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
    access_level TEXT NOT NULL,
    format_id TEXT NOT NULL DEFAULT 'unknown',
    format_name TEXT NOT NULL DEFAULT '未知格式',
    risk_level TEXT NOT NULL DEFAULT 'unknown',
    trust_state TEXT NOT NULL DEFAULT 'legacyUnassessed',
    security_state TEXT NOT NULL DEFAULT 'notScanned',
    antivirus_scanned INTEGER NOT NULL DEFAULT 0,
    assessment_json TEXT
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
''';
