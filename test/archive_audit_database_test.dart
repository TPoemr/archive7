import 'dart:io';

import 'package:archive7/core/archive/archive_database.dart';
import 'package:archive7/core/archive/archive_models.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

const _sha256 =
    'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
const _head =
    'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
final _createdAt = DateTime.utc(2026, 3, 4, 5, 6, 7, 8, 9);

void main() {
  test('fresh database creates v7 audit, compliance and physical tables',
      () async {
    final root = await _temporaryRoot('a7-audit-fresh-');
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
      expect(
        _tableColumns(handle, 'audit_exports'),
        [
          'id',
          'organization_id',
          'scope_type',
          'scope_id',
          'root_path',
          'manifest_sha256',
          'signature',
          'event_count',
          'chain_head',
          'chain_length',
          'created_at',
        ],
      );
      expect(
        _tableColumns(handle, 'audit_anchors'),
        [
          'id',
          'organization_id',
          'target_type',
          'target_uri',
          'chain_head',
          'chain_length',
          'anchored_at',
          'receipt_json',
          'receipt_sha256',
          'signature',
          'status',
        ],
      );
      expect(
        _tableColumns(handle, 'compliance_reports'),
        [
          'id',
          'organization_id',
          'root_path',
          'report_sha256',
          'signature',
          'chain_head',
          'created_at',
        ],
      );
      final indexes = handle
          .select("SELECT name FROM sqlite_master WHERE type = 'index'")
          .map((row) => row['name'] as String)
          .toSet();
      expect(
        indexes,
        containsAll({
          'idx_audit_exports_scope',
          'idx_audit_exports_latest',
          'idx_audit_anchors_target',
          'idx_audit_anchors_latest',
          'idx_audit_anchors_status',
          'idx_compliance_reports_latest',
        }),
      );
      expect(handle.select('PRAGMA foreign_key_check'), isEmpty);
    } finally {
      handle.dispose();
    }
  });

  test('v4 migrates to v7 without changing existing records or audit chain',
      () async {
    final root = await _temporaryRoot('a7-audit-v4-');
    final before = await _createV4Fixture(root);
    final database = ArchiveDatabase(root);
    addTearDown(() async {
      await database.close();
      await root.delete(recursive: true);
    });
    await database.open();

    expect(database.userVersion, 7);
    expect(database.organization.name, 'Legacy organization');
    expect(database.unitById('unit').title, 'Legacy unit');
    expect(database.contentForUnit('unit').single.sha256, _sha256);
    expect(database.auditAll().map(_auditFields), before);
    expect(database.verifyAuditChain(), isTrue);
    expect(database.getSetting('audit.chainHead'), before.single['eventHash']);
    expect(database.getSetting('audit.chainLength'), '1');
    expect(database.auditExports(), isEmpty);
    expect(database.auditAnchors(), isEmpty);
    expect(database.complianceReports(), isEmpty);

    final appended = database.appendAudit(
      actor: 'admin',
      action: 'verify',
      subjectType: 'unit',
      subjectId: 'unit',
    );
    expect(appended.sequence, 2);
    expect(appended.previousHash, before.single['eventHash']);
    expect(database.verifyAuditChain(), isTrue);
  });

  test('failed v4 to v5 migration rolls back all v5 tables and preserves rows',
      () async {
    final root = await _temporaryRoot('a7-audit-rollback-');
    await _createV4Fixture(root);
    final fixture = sqlite3.open(p.join(root.path, 'archive.sqlite3'));
    fixture.execute('CREATE TABLE compliance_reports(dummy TEXT)');
    fixture.execute("INSERT INTO compliance_reports VALUES('untouched')");
    fixture.dispose();

    final database = ArchiveDatabase(root);
    await expectLater(database.open(), throwsA(isA<SqliteException>()));
    expect(database.isOpen, isFalse);

    final handle = sqlite3.open(p.join(root.path, 'archive.sqlite3'),
        mode: OpenMode.readOnly);
    try {
      expect(handle.select('PRAGMA user_version').single.values.single, 4);
      expect(_hasTable(handle, 'audit_exports'), isFalse);
      expect(_hasTable(handle, 'audit_anchors'), isFalse);
      expect(
        handle
            .select('SELECT dummy FROM compliance_reports')
            .single
            .values
            .single,
        'untouched',
      );
      expect(
        handle
            .select('SELECT title FROM archival_units WHERE id = ?', ['unit'])
            .single
            .values
            .single,
        'Legacy unit',
      );
      expect(
        handle
            .select('SELECT event_hash FROM audit_events')
            .single
            .values
            .single,
        isNotEmpty,
      );
    } finally {
      handle.dispose();
      await root.delete(recursive: true);
    }
  });

  test('v8 and newer databases are rejected without modification', () async {
    for (final version in [8, 9]) {
      final root = await _temporaryRoot('a7-audit-v$version-');
      final fixture = sqlite3.open(p.join(root.path, 'archive.sqlite3'));
      fixture.execute('CREATE TABLE sentinel(value TEXT)');
      fixture.execute("INSERT INTO sentinel VALUES('untouched')");
      fixture.execute('PRAGMA user_version = $version');
      fixture.dispose();

      final database = ArchiveDatabase(root);
      await expectLater(
        database.open(),
        throwsA(isA<StateError>().having(
          (error) => error.message,
          'message',
          contains('version $version'),
        )),
      );
      expect(database.isOpen, isFalse);

      final handle = sqlite3.open(p.join(root.path, 'archive.sqlite3'),
          mode: OpenMode.readOnly);
      try {
        expect(
            handle.select('PRAGMA user_version').single.values.single, version);
        expect(_hasTable(handle, 'audit_exports'), isFalse);
        expect(
          handle.select('SELECT value FROM sentinel').single.values.single,
          'untouched',
        );
      } finally {
        handle.dispose();
        await root.delete(recursive: true);
      }
    }
  });

  test('audit records persist, filter by organization, limit, and update',
      () async {
    final root = await _temporaryRoot('a7-audit-records-');
    final database = ArchiveDatabase(root);
    addTearDown(() async {
      await database.close();
      await root.delete(recursive: true);
    });
    await database.open();
    database.ensureOrganization('Organization');
    final exports = [
      _export('export-old', createdAt: _createdAt),
      _export('export-new',
          createdAt: _createdAt.add(const Duration(microseconds: 1))),
      _export('export-middle',
          createdAt: _createdAt.add(const Duration(seconds: 1))),
    ];
    final anchors = [
      _anchor('anchor-old', anchoredAt: _createdAt),
      _anchor('anchor-new',
          anchoredAt: _createdAt.add(const Duration(microseconds: 1))),
    ];
    final reports = [
      _report('report-old', createdAt: _createdAt),
      _report('report-new',
          createdAt: _createdAt.add(const Duration(microseconds: 1))),
    ];
    for (final record in exports) {
      database.insertAuditExport(record);
    }
    for (final record in anchors) {
      database.insertAuditAnchor(record);
    }
    for (final record in reports) {
      database.insertComplianceReport(record);
    }

    expect(database.auditExports().map((record) => record.id),
        ['export-middle', 'export-new', 'export-old']);
    expect(database.auditExports(limit: 2).map((record) => record.id),
        ['export-middle', 'export-new']);
    expect(database.auditExports(limit: 0), isEmpty);
    expect(database.auditExportById('export-old'), isNotNull);
    expect(_exportFields(database.auditExportById('export-old')!),
        _exportFields(exports.first));
    expect(database.auditExportById('missing'), isNull);
    expect(database.auditAnchors().map((record) => record.id),
        ['anchor-new', 'anchor-old']);
    expect(database.auditAnchors(limit: 1).single.id, 'anchor-new');
    expect(database.auditAnchors(limit: -1), isEmpty);
    expect(_anchorFields(database.auditAnchorById('anchor-old')!),
        _anchorFields(anchors.first));
    expect(database.auditAnchorById('missing'), isNull);
    expect(database.complianceReports().map((record) => record.id),
        ['report-new', 'report-old']);
    expect(database.complianceReports(limit: 1).single.id, 'report-new');
    expect(database.complianceReports(limit: 0), isEmpty);
    expect(_reportFields(database.complianceReportById('report-old')!),
        _reportFields(reports.first));
    expect(database.complianceReportById('missing'), isNull);

    final updated = AuditAnchorRecord(
      id: 'anchor-old',
      targetType: AuditAnchorType.https,
      targetUri: 'https://example.test/receipt/1',
      chainHead: _sha256,
      chainLength: 9,
      anchoredAt: _createdAt.add(const Duration(seconds: 2)),
      receiptJson: '{"verified":true}',
      receiptSha256: _sha256,
      signature: 'updated-signature',
      status: AuditRecordStatus.verified,
    );
    database.updateAuditAnchor(updated);
    expect(_anchorFields(database.auditAnchorById(updated.id)!),
        _anchorFields(updated));
    expect(database.auditAnchors().first.id, updated.id);
    expect(
      () => database.updateAuditAnchor(updated.copyWith(id: 'missing')),
      throwsStateError,
    );

    final handle = sqlite3.open(p.join(root.path, 'archive.sqlite3'));
    try {
      handle.execute("INSERT INTO organizations VALUES('other', 'Other')");
      handle.execute(
        "INSERT INTO audit_exports VALUES('foreign-export', 'other', 'unit', 'unit', '/foreign', '$_sha256', 'signature', 0, '$_head', 0, 0)",
      );
      handle.execute(
        "INSERT INTO audit_anchors VALUES('foreign-anchor', 'other', 'file', '/foreign', '$_head', 0, 0, '{}', '$_sha256', 'signature', 'completed')",
      );
      handle.execute(
        "INSERT INTO compliance_reports VALUES('foreign-report', 'other', '/foreign', '$_sha256', 'signature', '$_head', 0)",
      );
    } finally {
      handle.dispose();
    }
    expect(database.auditExportById('foreign-export'), isNull);
    expect(database.auditAnchorById('foreign-anchor'), isNull);
    expect(database.complianceReportById('foreign-report'), isNull);
    expect(database.auditExports(), hasLength(3));
    expect(database.auditAnchors(), hasLength(2));
    expect(database.complianceReports(), hasLength(2));
    expect(
      () => database.updateAuditAnchor(updated.copyWith(id: 'foreign-anchor')),
      throwsStateError,
    );
  });

  test('v5 records and audit chain survive a standalone snapshot', () async {
    final root = await _temporaryRoot('a7-audit-snapshot-');
    final database = ArchiveDatabase(root);
    addTearDown(database.close);
    await database.open();
    database.ensureOrganization('Organization');
    final event = database.appendAudit(
      actor: 'admin',
      action: 'export',
      subjectType: 'organization',
      subjectId: database.organization.id,
    );
    final export =
        _export('export', chainHead: event.eventHash, chainLength: 1);
    final anchor =
        _anchor('anchor', chainHead: event.eventHash, chainLength: 1);
    final report = _report('report', chainHead: event.eventHash);
    database.insertAuditExport(export);
    database.insertAuditAnchor(anchor);
    database.insertComplianceReport(report);
    expect(database.verifyAuditChain(), isTrue);

    final snapshotRoot = await _temporaryRoot('a7-audit-snapshot-copy-');
    final snapshotFile = File(p.join(snapshotRoot.path, 'archive.sqlite3'));
    await database.snapshotTo(snapshotFile);
    await database.close();
    expect(snapshotFile.existsSync(), isTrue);
    expect(File('${snapshotFile.path}-wal').existsSync(), isFalse);
    await root.delete(recursive: true);

    final snapshot = ArchiveDatabase(snapshotRoot);
    addTearDown(() async {
      await snapshot.close();
      await snapshotRoot.delete(recursive: true);
    });
    await snapshot.open();
    expect(snapshot.userVersion, 7);
    expect(snapshot.verifyAuditChain(), isTrue);
    expect(snapshot.auditAll().single.eventHash, event.eventHash);
    expect(_exportFields(snapshot.auditExportById(export.id)!),
        _exportFields(export));
    expect(_anchorFields(snapshot.auditAnchorById(anchor.id)!),
        _anchorFields(anchor));
    expect(_reportFields(snapshot.complianceReportById(report.id)!),
        _reportFields(report));
  });
}

Future<Directory> _temporaryRoot(String prefix) async =>
    Directory.systemTemp.createTemp(prefix);

Future<List<Map<String, Object?>>> _createV4Fixture(Directory root) async {
  final database = ArchiveDatabase(root);
  await database.open();
  database.ensureOrganization('Legacy organization');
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
    title: 'Legacy unit',
    description: 'Description',
    accessLevel: AccessLevel.internal,
    createdAt: _createdAt,
  ));
  database.insertContent(ContentObject(
    id: 'content',
    unitId: 'unit',
    name: 'legacy.txt',
    mime: 'text/plain',
    size: 7,
    sha256: _sha256,
    createdAt: _createdAt,
    accessLevel: AccessLevel.internal,
  ));
  database.appendAudit(
    actor: 'admin',
    action: 'create',
    subjectType: 'unit',
    subjectId: 'unit',
  );
  final handle = sqlite3.open(p.join(root.path, 'archive.sqlite3'));
  try {
    for (final table in [
      'audit_exports',
      'audit_anchors',
      'compliance_reports',
      'content_intakes',
      'classification_suggestions',
      'physical_dispositions',
    ]) {
      handle.execute('DROP TABLE $table');
    }
    handle.execute('PRAGMA user_version = 4');
  } finally {
    handle.dispose();
  }
  final events = database.auditAll().map(_auditFields).toList();
  await database.close();
  return events;
}

List<String> _tableColumns(Database handle, String table) => handle
    .select('PRAGMA table_info($table)')
    .map((row) => row['name'] as String)
    .toList();

bool _hasTable(Database handle, String table) => handle.select(
      "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?",
      [table],
    ).isNotEmpty;

AuditExportRecord _export(
  String id, {
  DateTime? createdAt,
  String chainHead = _head,
  int chainLength = 1,
}) =>
    AuditExportRecord(
      id: id,
      scopeType: AuditExportScope.unit,
      scopeId: 'unit',
      rootPath: '/exports/$id',
      manifestSha256: _sha256,
      signature: 'signature-$id',
      eventCount: 3,
      chainHead: chainHead,
      chainLength: chainLength,
      createdAt: createdAt ?? _createdAt,
    );

AuditAnchorRecord _anchor(
  String id, {
  DateTime? anchoredAt,
  String chainHead = _head,
  int chainLength = 1,
}) =>
    AuditAnchorRecord(
      id: id,
      targetType: AuditAnchorType.file,
      targetUri: '/receipts/$id.json',
      chainHead: chainHead,
      chainLength: chainLength,
      anchoredAt: anchoredAt ?? _createdAt,
      receiptJson: '{"anchor":"$id"}',
      receiptSha256: _sha256,
      signature: 'signature-$id',
      status: AuditRecordStatus.completed,
    );

ComplianceReportRecord _report(
  String id, {
  DateTime? createdAt,
  String chainHead = _head,
}) =>
    ComplianceReportRecord(
      id: id,
      rootPath: '/reports/$id.json',
      reportSha256: _sha256,
      signature: 'signature-$id',
      chainHead: chainHead,
      createdAt: createdAt ?? _createdAt,
    );

extension _AnchorCopy on AuditAnchorRecord {
  AuditAnchorRecord copyWith({String? id}) => AuditAnchorRecord(
        id: id ?? this.id,
        targetType: targetType,
        targetUri: targetUri,
        chainHead: chainHead,
        chainLength: chainLength,
        anchoredAt: anchoredAt,
        receiptJson: receiptJson,
        receiptSha256: receiptSha256,
        signature: signature,
        status: status,
      );
}

Map<String, Object?> _auditFields(AuditEvent event) => {
      'id': event.id,
      'sequence': event.sequence,
      'actor': event.actor,
      'action': event.action,
      'subjectType': event.subjectType,
      'subjectId': event.subjectId,
      'payloadJson': event.payloadJson,
      'previousHash': event.previousHash,
      'eventHash': event.eventHash,
      'createdAt': event.createdAt,
    };

Map<String, Object?> _exportFields(AuditExportRecord record) => {
      'id': record.id,
      'scopeType': record.scopeType,
      'scopeId': record.scopeId,
      'rootPath': record.rootPath,
      'manifestSha256': record.manifestSha256,
      'signature': record.signature,
      'eventCount': record.eventCount,
      'chainHead': record.chainHead,
      'chainLength': record.chainLength,
      'createdAt': record.createdAt,
    };

Map<String, Object?> _anchorFields(AuditAnchorRecord record) => {
      'id': record.id,
      'targetType': record.targetType,
      'targetUri': record.targetUri,
      'chainHead': record.chainHead,
      'chainLength': record.chainLength,
      'anchoredAt': record.anchoredAt,
      'receiptJson': record.receiptJson,
      'receiptSha256': record.receiptSha256,
      'signature': record.signature,
      'status': record.status,
    };

Map<String, Object?> _reportFields(ComplianceReportRecord record) => {
      'id': record.id,
      'rootPath': record.rootPath,
      'reportSha256': record.reportSha256,
      'signature': record.signature,
      'chainHead': record.chainHead,
      'createdAt': record.createdAt,
    };
