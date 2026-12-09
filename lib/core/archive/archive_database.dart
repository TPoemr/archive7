import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import 'archive_models.dart';
import 'archive_support.dart';

class ArchiveDatabase {
  ArchiveDatabase(this.root);

  final Directory root;
  late final Database _database;
  late final String _organizationId;
  bool _ftsAvailable = false;
  bool _contentFtsAvailable = false;
  bool _open = false;

  bool get isOpen => _open;
  bool get ftsAvailable => _ftsAvailable;
  int get userVersion => _open
      ? _database.select('PRAGMA user_version').single.values.single as int
      : 0;

  Future<void> open() async {
    if (_open) return;
    await root.create(recursive: true);
    _database = sqlite3.open(p.join(root.path, 'archive.sqlite3'));
    _database.execute('PRAGMA foreign_keys = ON');
    _database.execute('PRAGMA journal_mode = WAL');
    _database.execute('PRAGMA synchronous = FULL');
    _database.execute('PRAGMA busy_timeout = 5000');
    final observedVersion =
        _database.select('PRAGMA user_version').single.values.single as int;
    if (observedVersion > 7) {
      _database.dispose();
      throw StateError('Unsupported archive database version $observedVersion');
    }
    if (observedVersion < 7) {
      _database.execute('BEGIN IMMEDIATE');
      try {
        final version =
            _database.select('PRAGMA user_version').single.values.single as int;
        if (version > 7) {
          throw StateError('Unsupported archive database version $version');
        }
        if (version < 7) {
          if (version == 0) {
            _createSchema();
          } else if (version == 1) {
            _migrateV1ToV2();
            _migrateV2ToV3();
            _migrateV3ToV4();
            _migrateV4ToV5();
            _migrateV5ToV6();
            _migrateV6ToV7();
          } else if (version == 2) {
            _migrateV2ToV3();
            _migrateV3ToV4();
            _migrateV4ToV5();
            _migrateV5ToV6();
            _migrateV6ToV7();
          } else if (version == 3) {
            _migrateV3ToV4();
            _migrateV4ToV5();
            _migrateV5ToV6();
            _migrateV6ToV7();
          } else if (version == 4) {
            _migrateV4ToV5();
            _migrateV5ToV6();
            _migrateV6ToV7();
          } else if (version == 5) {
            _migrateV5ToV6();
            _migrateV6ToV7();
          } else {
            _migrateV6ToV7();
          }
          _database.execute('PRAGMA user_version = 7');
        }
        _database.execute('COMMIT');
      } catch (_) {
        _database.execute('ROLLBACK');
        _database.dispose();
        rethrow;
      }
    }
    final organizations =
        _database.select('SELECT id FROM organizations LIMIT 1');
    if (organizations.isNotEmpty) {
      _organizationId = organizations.single.values.single.toString();
    }
    _open = true;
    _contentFtsAvailable = _database
        .select(
          "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'archive_content_fts'",
        )
        .isNotEmpty;
    _createSearchIndex();
  }

  void _createSchema() {
    _database.execute('''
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
        created_at INTEGER NOT NULL,
        source_sha256 TEXT,
        tool TEXT,
        validation_state TEXT NOT NULL DEFAULT 'legacyUnassessed',
        details_json TEXT NOT NULL DEFAULT '{}',
        supersedes_id TEXT REFERENCES representations(id)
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
        watermark TEXT,
        access_request_id TEXT,
        revoked_at INTEGER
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
    ''');
    _createV2Schema();
    _createV3Schema();
    _createV4Schema();
    _createV5Schema();
    _createV6Schema();
    _createV7Schema();
  }

  void _migrateV1ToV2() {
    _database.execute('''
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
      UPDATE representations
         SET source_sha256 = (
               SELECT b.sha256 FROM bitstreams b
                WHERE b.id = representations.bitstream_id
                  AND b.organization_id = representations.organization_id
             )
       WHERE role = 'original'
         AND source_sha256 IS NULL;
    ''');
    _createV2Schema();
    _database.execute('PRAGMA user_version = 2');
  }

  void _createV2Schema() {
    _database.execute('''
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
        enabled INTEGER NOT NULL DEFAULT 1 CHECK(enabled IN (0, 1)),
        created_at INTEGER NOT NULL,
        UNIQUE(organization_id, root_path)
      );
      CREATE TABLE fixity_runs (
        id TEXT PRIMARY KEY,
        organization_id TEXT NOT NULL REFERENCES organizations(id),
        status TEXT NOT NULL,
        started_at INTEGER NOT NULL,
        total INTEGER NOT NULL CHECK(total >= 0),
        checked INTEGER NOT NULL CHECK(checked >= 0),
        damaged INTEGER NOT NULL CHECK(damaged >= 0),
        repaired INTEGER NOT NULL CHECK(repaired >= 0),
        failed INTEGER NOT NULL CHECK(failed >= 0),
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
        checked_at INTEGER NOT NULL,
        UNIQUE(run_id, bitstream_id)
      );
      CREATE INDEX idx_content_assessment ON content_objects(organization_id, trust_state, security_state);
      CREATE INDEX idx_representations_content ON representations(organization_id, content_id, role);
      CREATE INDEX idx_representations_supersedes ON representations(organization_id, supersedes_id);
      CREATE INDEX idx_preservation_reports_unit ON preservation_reports(organization_id, subject_id, created_at);
      CREATE INDEX idx_representation_events_unit ON representation_events(organization_id, content_id, created_at);
      CREATE INDEX idx_replicas_enabled ON replicas(organization_id, enabled);
      CREATE INDEX idx_fixity_runs_latest ON fixity_runs(organization_id, started_at DESC);
      CREATE UNIQUE INDEX idx_fixity_runs_active ON fixity_runs(organization_id) WHERE status = 'running';
      CREATE INDEX idx_fixity_findings_run ON fixity_findings(organization_id, run_id, checked_at);
      CREATE INDEX idx_fixity_findings_bitstream ON fixity_findings(organization_id, bitstream_id);
    ''');
  }

  void _migrateV2ToV3() {
    _database.execute('''
      ALTER TABLE archival_units ADD COLUMN disposed_at INTEGER;
      ALTER TABLE archival_units ADD COLUMN disposition_id TEXT;
    ''');
    _createV3Schema();
  }

  void _createV3Schema() {
    _database.execute('''
      CREATE TABLE archive_operators (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL UNIQUE,
        role TEXT NOT NULL,
        active INTEGER NOT NULL DEFAULT 1 CHECK(active IN (0, 1)),
        created_at INTEGER NOT NULL
      );
      CREATE TABLE retention_policies (
        id TEXT PRIMARY KEY,
        code TEXT NOT NULL UNIQUE,
        name TEXT NOT NULL,
        trigger TEXT NOT NULL,
        years INTEGER NOT NULL CHECK(years >= 0),
        permanent INTEGER NOT NULL CHECK(permanent IN (0, 1)),
        created_at INTEGER NOT NULL
      );
      CREATE TABLE retention_assignments (
        unit_id TEXT PRIMARY KEY REFERENCES archival_units(id),
        policy_id TEXT NOT NULL REFERENCES retention_policies(id),
        trigger_date INTEGER,
        due_at INTEGER,
        status TEXT NOT NULL,
        assigned_by TEXT NOT NULL,
        assigned_at INTEGER NOT NULL
      );
      CREATE TABLE retention_events (
        id TEXT PRIMARY KEY,
        unit_id TEXT NOT NULL REFERENCES archival_units(id),
        event_type TEXT NOT NULL,
        occurred_at INTEGER NOT NULL,
        actor TEXT NOT NULL,
        details_json TEXT NOT NULL
      );
      CREATE TABLE legal_holds (
        id TEXT PRIMARY KEY,
        unit_id TEXT NOT NULL REFERENCES archival_units(id),
        reason TEXT NOT NULL,
        created_by TEXT NOT NULL,
        created_at INTEGER NOT NULL,
        released_by TEXT,
        released_at INTEGER,
        release_reason TEXT
      );
      CREATE TABLE disposition_requests (
        id TEXT PRIMARY KEY,
        unit_id TEXT NOT NULL REFERENCES archival_units(id),
        policy_snapshot_json TEXT NOT NULL,
        due_at INTEGER NOT NULL,
        requested_by TEXT NOT NULL,
        requested_at INTEGER NOT NULL,
        status TEXT NOT NULL,
        approval1_by TEXT,
        approval1_at INTEGER,
        approval2_by TEXT,
        approval2_at INTEGER,
        executed_by TEXT,
        executed_at INTEGER,
        certificate_path TEXT,
        certificate_sha256 TEXT,
        snapshot_path TEXT
      );
      CREATE INDEX idx_units_disposed ON archival_units(disposed_at);
      CREATE INDEX idx_archive_operators_active ON archive_operators(active, name);
      CREATE INDEX idx_retention_policies_trigger ON retention_policies(trigger);
      CREATE INDEX idx_retention_assignments_policy ON retention_assignments(policy_id);
      CREATE INDEX idx_retention_assignments_due ON retention_assignments(status, due_at);
      CREATE INDEX idx_retention_events_unit ON retention_events(unit_id, occurred_at, id);
      CREATE INDEX idx_legal_holds_unit ON legal_holds(unit_id, created_at, id);
      CREATE INDEX idx_legal_holds_active ON legal_holds(unit_id) WHERE released_at IS NULL;
      CREATE INDEX idx_disposition_requests_unit ON disposition_requests(unit_id, requested_at, id);
      CREATE INDEX idx_disposition_requests_status ON disposition_requests(status, requested_at);
      CREATE UNIQUE INDEX idx_disposition_requests_active_unit ON disposition_requests(unit_id)
        WHERE status NOT IN ('executed', 'rejected');
    ''');
  }

  void _migrateV3ToV4() {
    _database.execute('''
      ALTER TABLE archive_packages ADD COLUMN access_request_id TEXT;
      ALTER TABLE archive_packages ADD COLUMN revoked_at INTEGER;
    ''');
    _createV4Schema();
  }

  void _createV4Schema() {
    _database.execute('''
      CREATE TABLE archive_content_index (
        content_id TEXT PRIMARY KEY REFERENCES content_objects(id),
        text TEXT NOT NULL,
        source_sha256 TEXT NOT NULL,
        extractor TEXT NOT NULL,
        status TEXT NOT NULL,
        updated_at INTEGER NOT NULL
      );
      CREATE VIRTUAL TABLE archive_content_fts USING fts5(
        content_id UNINDEXED,
        text,
        tokenize = 'unicode61'
      );
      CREATE TRIGGER archive_content_index_after_insert
      AFTER INSERT ON archive_content_index BEGIN
        INSERT INTO archive_content_fts(content_id, text)
        VALUES (new.content_id, new.text);
      END;
      CREATE TRIGGER archive_content_index_after_delete
      AFTER DELETE ON archive_content_index BEGIN
        DELETE FROM archive_content_fts WHERE content_id = old.content_id;
      END;
      CREATE TRIGGER archive_content_index_after_update
      AFTER UPDATE ON archive_content_index BEGIN
        DELETE FROM archive_content_fts WHERE content_id = old.content_id;
        INSERT INTO archive_content_fts(content_id, text)
        VALUES (new.content_id, new.text);
      END;
      CREATE TABLE dip_access_requests (
        id TEXT PRIMARY KEY,
        organization_id TEXT NOT NULL REFERENCES organizations(id),
        unit_id TEXT NOT NULL REFERENCES archival_units(id),
        requested_by TEXT NOT NULL,
        reason TEXT NOT NULL,
        status TEXT NOT NULL,
        watermark TEXT,
        requested_expires_at INTEGER,
        approved_by TEXT,
        approved_at INTEGER,
        rejected_reason TEXT,
        created_at INTEGER NOT NULL
      );
      CREATE TABLE interoperability_packages (
        id TEXT PRIMARY KEY,
        organization_id TEXT NOT NULL REFERENCES organizations(id),
        package_type TEXT NOT NULL,
        direction TEXT NOT NULL,
        root_path TEXT NOT NULL,
        manifest_sha256 TEXT NOT NULL,
        status TEXT NOT NULL,
        details_json TEXT NOT NULL,
        created_at INTEGER NOT NULL
      );
      CREATE INDEX idx_content_index_status
        ON archive_content_index(status, updated_at);
      CREATE INDEX idx_content_index_source
        ON archive_content_index(source_sha256);
      CREATE INDEX idx_packages_access_request
        ON archive_packages(organization_id, access_request_id);
      CREATE INDEX idx_dip_requests_unit
        ON dip_access_requests(organization_id, unit_id, created_at DESC);
      CREATE INDEX idx_dip_requests_status
        ON dip_access_requests(organization_id, status, created_at DESC);
      CREATE INDEX idx_interoperability_packages_latest
        ON interoperability_packages(organization_id, created_at DESC);
      CREATE INDEX idx_interoperability_packages_type
        ON interoperability_packages(
          organization_id, package_type, direction, status, created_at DESC
        );
    ''');
  }

  void _migrateV4ToV5() {
    _createV5Schema();
  }

  void _createV5Schema() {
    _database.execute('''
      CREATE TABLE audit_exports (
        id TEXT PRIMARY KEY,
        organization_id TEXT NOT NULL REFERENCES organizations(id),
        scope_type TEXT NOT NULL,
        scope_id TEXT NOT NULL,
        root_path TEXT NOT NULL,
        manifest_sha256 TEXT NOT NULL,
        signature TEXT NOT NULL,
        event_count INTEGER NOT NULL CHECK(event_count >= 0),
        chain_head TEXT NOT NULL,
        chain_length INTEGER NOT NULL CHECK(chain_length >= 0),
        created_at INTEGER NOT NULL
      );
      CREATE TABLE audit_anchors (
        id TEXT PRIMARY KEY,
        organization_id TEXT NOT NULL REFERENCES organizations(id),
        target_type TEXT NOT NULL,
        target_uri TEXT NOT NULL,
        chain_head TEXT NOT NULL,
        chain_length INTEGER NOT NULL CHECK(chain_length >= 0),
        anchored_at INTEGER NOT NULL,
        receipt_json TEXT NOT NULL,
        receipt_sha256 TEXT NOT NULL,
        signature TEXT NOT NULL,
        status TEXT NOT NULL
      );
      CREATE TABLE compliance_reports (
        id TEXT PRIMARY KEY,
        organization_id TEXT NOT NULL REFERENCES organizations(id),
        root_path TEXT NOT NULL,
        report_sha256 TEXT NOT NULL,
        signature TEXT NOT NULL,
        chain_head TEXT NOT NULL,
        created_at INTEGER NOT NULL
      );
      CREATE INDEX idx_audit_exports_scope
        ON audit_exports(organization_id, scope_type, scope_id, created_at DESC);
      CREATE INDEX idx_audit_exports_latest
        ON audit_exports(organization_id, created_at DESC, id DESC);
      CREATE INDEX idx_audit_anchors_target
        ON audit_anchors(organization_id, target_type, target_uri, anchored_at DESC);
      CREATE INDEX idx_audit_anchors_latest
        ON audit_anchors(organization_id, anchored_at DESC, id DESC);
      CREATE INDEX idx_audit_anchors_status
        ON audit_anchors(organization_id, status, anchored_at DESC);
      CREATE INDEX idx_compliance_reports_latest
        ON compliance_reports(organization_id, created_at DESC, id DESC);
    ''');
  }

  void _migrateV5ToV6() {
    _createV6Schema();
  }

  void _createV6Schema() {
    _database.execute('''
      CREATE TABLE content_intakes (
        id TEXT PRIMARY KEY,
        organization_id TEXT NOT NULL REFERENCES organizations(id),
        source_type TEXT NOT NULL,
        source_ref TEXT NOT NULL,
        title TEXT NOT NULL,
        status TEXT NOT NULL,
        proof_json TEXT NOT NULL,
        proof_sha256 TEXT NOT NULL,
        unit_ids_json TEXT NOT NULL,
        object_ids_json TEXT NOT NULL,
        error TEXT NOT NULL DEFAULT '',
        created_at INTEGER NOT NULL,
        created_by TEXT NOT NULL
      );
      CREATE TABLE classification_suggestions (
        id TEXT PRIMARY KEY,
        organization_id TEXT NOT NULL REFERENCES organizations(id),
        intake_id TEXT REFERENCES content_intakes(id),
        unit_id TEXT NOT NULL REFERENCES archival_units(id),
        suggested_title TEXT NOT NULL,
        suggested_category TEXT NOT NULL,
        suggested_keywords_json TEXT NOT NULL,
        suggested_access_level TEXT NOT NULL,
        confidence REAL NOT NULL CHECK(confidence >= 0 AND confidence <= 1),
        reasons_json TEXT NOT NULL,
        evidence_json TEXT NOT NULL,
        unit_fingerprint TEXT NOT NULL,
        status TEXT NOT NULL,
        correction_json TEXT NOT NULL,
        reviewed_by TEXT,
        reviewed_at INTEGER,
        created_at INTEGER NOT NULL
      );
      CREATE INDEX idx_content_intakes_latest
        ON content_intakes(organization_id, created_at DESC, id DESC);
      CREATE INDEX idx_content_intakes_source
        ON content_intakes(organization_id, source_type, created_at DESC);
      CREATE INDEX idx_classification_pending
        ON classification_suggestions(organization_id, status, created_at DESC);
      CREATE INDEX idx_classification_unit
        ON classification_suggestions(organization_id, unit_id, created_at DESC);
      CREATE INDEX idx_classification_intake
        ON classification_suggestions(organization_id, intake_id);
    ''');
  }

  void _migrateV6ToV7() {
    _createV7Schema();
  }

  void _createV7Schema() {
    _database.execute('''
      CREATE TABLE physical_dispositions (
        id TEXT PRIMARY KEY,
        organization_id TEXT NOT NULL REFERENCES organizations(id),
        unit_id TEXT NOT NULL REFERENCES archival_units(id),
        reason TEXT NOT NULL,
        recovery_days INTEGER NOT NULL CHECK(recovery_days BETWEEN 1 AND 30),
        policy_snapshot_json TEXT NOT NULL,
        due_at INTEGER NOT NULL,
        scope_fingerprint TEXT NOT NULL,
        restore_access INTEGER NOT NULL DEFAULT 1 CHECK(restore_access IN (0,1)),
        requested_by TEXT NOT NULL,
        requested_at INTEGER NOT NULL,
        status TEXT NOT NULL,
        approval1_by TEXT,
        approval1_at INTEGER,
        approval2_by TEXT,
        approval2_at INTEGER,
        recovery_path TEXT,
        recovery_sha256 TEXT,
        recovery_key_target TEXT,
        evidence_path TEXT,
        evidence_sha256 TEXT,
        purge_after INTEGER,
        content_purged INTEGER NOT NULL DEFAULT 0 CHECK(content_purged IN (0,1)),
        executed_by TEXT,
        executed_at INTEGER,
        error TEXT NOT NULL DEFAULT '',
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL
      );
      CREATE INDEX idx_physical_dispositions_latest
        ON physical_dispositions(organization_id, updated_at DESC, id DESC);
      CREATE INDEX idx_physical_dispositions_unit
        ON physical_dispositions(organization_id, unit_id, created_at DESC);
      CREATE INDEX idx_physical_dispositions_status
        ON physical_dispositions(organization_id, status, updated_at DESC);
      CREATE UNIQUE INDEX idx_physical_dispositions_active_unit
        ON physical_dispositions(unit_id)
        WHERE status IN ('requested','partiallyApproved','approved','recoveryWindow','purging','failed');
    ''');
  }

  void _createSearchIndex() {
    _ftsAvailable = false;
    final hasOrganization =
        _database.select('SELECT 1 FROM organizations LIMIT 1').isNotEmpty;
    try {
      _database.execute('''
        CREATE VIRTUAL TABLE IF NOT EXISTS archival_units_fts USING fts5(
          unit_id UNINDEXED,
          title,
          description,
          archive_number,
          keywords,
          creator,
          category,
          tokenize = 'unicode61'
        )
      ''');
      _ftsAvailable = true;
      if (hasOrganization) _rebuildSearchIndex();
    } on SqliteException {
      _ftsAvailable = false;
    }
  }

  void _rebuildSearchIndex() {
    if (!_ftsAvailable) return;
    _database.execute('DELETE FROM archival_units_fts');
    for (final unit in unitsFor(_organizationId)) {
      final metadata = metadataFor(_organizationId, 'unit', unit.id);
      _indexUnit(unit, metadata);
    }
  }

  void _indexUnit(ArchivalUnit unit, List<ArchiveMetadata> metadata) {
    if (!_ftsAvailable) return;
    _database
        .execute('DELETE FROM archival_units_fts WHERE unit_id = ?', [unit.id]);
    String value(String key) => metadata
        .where((item) => item.key == key)
        .map((item) => item.value)
        .join(' ');
    final contentNames = _database
        .select(
          'SELECT name FROM content_objects WHERE organization_id = ? AND unit_id = ? ORDER BY name',
          [_organizationId, unit.id],
        )
        .map((row) => row.values.single.toString())
        .join(' ');
    _database.execute(
      'INSERT INTO archival_units_fts(unit_id, title, description, archive_number, keywords, creator, category) VALUES(?, ?, ?, ?, ?, ?, ?)',
      [
        unit.id,
        '${unit.title} $contentNames ${value('date')}',
        unit.description,
        unit.archiveNumber,
        value('keywords'),
        value('creator'),
        value('category')
      ],
    );
  }

  Future<void> close() async {
    if (!_open) return;
    _database.dispose();
    _open = false;
  }

  Future<void> snapshotTo(File target) async {
    if (!_open) throw StateError('Archive database is not open');
    if (!_database.autocommit) {
      throw StateError('Cannot snapshot during an archive transaction');
    }
    final destination = File(p.absolute(target.path));
    final source = File(p.absolute(p.join(root.path, 'archive.sqlite3')));
    if (p.equals(destination.path, source.path)) {
      throw const FileSystemException(
          'Snapshot target must differ from source');
    }
    if (await destination.exists()) {
      throw FileSystemException(
          'Snapshot target already exists', destination.path);
    }
    await destination.parent.create(recursive: true);
    _database.execute('VACUUM INTO ?', [destination.path]);
    await syncFile(destination);
    await syncDirectory(destination.parent);
  }

  static Future<void> relocatePackageRoots(
      File database, String oldRoot, String newRoot) async {
    if (oldRoot.isEmpty || newRoot.isEmpty) {
      throw const FormatException('Package roots must not be empty');
    }
    final sourceContext = _pathContext(oldRoot);
    final destinationContext = _pathContext(newRoot);
    final sourceRoot = sourceContext.normalize(sourceContext.absolute(oldRoot));
    final destinationRoot =
        destinationContext.normalize(destinationContext.absolute(newRoot));
    if (sourceContext.equals(sourceRoot, destinationRoot)) return;
    if (!await database.exists()) {
      throw FileSystemException(
          'Archive database does not exist', database.path);
    }
    final handle =
        sqlite3.open(p.absolute(database.path), mode: OpenMode.readWrite);
    try {
      handle.execute('PRAGMA foreign_keys = ON');
      handle.execute('PRAGMA busy_timeout = 5000');
      handle.execute('BEGIN IMMEDIATE');
      try {
        final packages = handle.select(
            'SELECT id, root_path, manifest_path FROM archive_packages');
        for (final package in packages) {
          final rootPath = package['root_path'] as String;
          final manifestPath = package['manifest_path'] as String;
          final relocatedRoot = _relocatedPath(rootPath, sourceContext,
              sourceRoot, destinationContext, destinationRoot);
          final relocatedManifest = _relocatedPath(manifestPath, sourceContext,
              sourceRoot, destinationContext, destinationRoot);
          if (relocatedRoot == null && relocatedManifest == null) continue;
          handle.execute(
            'UPDATE archive_packages SET root_path = ?, manifest_path = ? WHERE id = ?',
            [
              relocatedRoot ?? rootPath,
              relocatedManifest ?? manifestPath,
              package['id'] as String,
            ],
          );
        }
        final hasInteroperability = handle
            .select(
                "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'interoperability_packages'")
            .isNotEmpty;
        if (hasInteroperability) {
          final records = handle
              .select('SELECT id, root_path FROM interoperability_packages');
          for (final record in records) {
            final rootPath = record['root_path'] as String;
            final relocated = _relocatedPath(rootPath, sourceContext,
                sourceRoot, destinationContext, destinationRoot);
            if (relocated == null) continue;
            handle.execute(
                'UPDATE interoperability_packages SET root_path = ? WHERE id = ?',
                [relocated, record['id'] as String]);
          }
        }
        handle.execute('COMMIT');
      } catch (_) {
        handle.execute('ROLLBACK');
        rethrow;
      }
    } finally {
      handle.dispose();
    }
  }

  static p.Context _pathContext(String value) {
    if (value.startsWith('/')) return p.posix;
    if (value.startsWith('\\') || RegExp(r'^[A-Za-z]:[\\/]').hasMatch(value)) {
      return p.windows;
    }
    return p.context;
  }

  static String? _relocatedPath(
    String value,
    p.Context sourceContext,
    String sourceRoot,
    p.Context destinationContext,
    String destinationRoot,
  ) {
    final normalized = sourceContext.normalize(sourceContext.absolute(value));
    if (!sourceContext.equals(normalized, sourceRoot) &&
        !sourceContext.isWithin(sourceRoot, normalized)) {
      return null;
    }
    if (sourceContext.equals(normalized, sourceRoot)) return destinationRoot;
    final relative = sourceContext.relative(normalized, from: sourceRoot);
    return destinationContext.normalize(destinationContext.joinAll([
      destinationRoot,
      ...sourceContext.split(relative),
    ]));
  }

  Organization ensureOrganization(String name) {
    final existing =
        _database.select('SELECT id, name FROM organizations LIMIT 1');
    if (existing.isNotEmpty) return _organization(existing.single);
    const id = 'organization-local';
    _database.execute(
        'INSERT INTO organizations(id, name) VALUES(?, ?)', [id, name]);
    _organizationId = id;
    return Organization(id: id, name: name);
  }

  Organization get organization {
    final row =
        _database.select('SELECT id, name FROM organizations LIMIT 1').single;
    return _organization(row);
  }

  Future<List<Repository>> repositories() async =>
      repositoriesFor(_organizationId);

  List<Repository> repositoriesFor(String organizationId) {
    return _database
        .select(
            'SELECT id, organization_id, code, name FROM repositories WHERE organization_id = ? ORDER BY code, id',
            [organizationId])
        .map(_repository)
        .toList();
  }

  Repository ensureDefaultRepository() {
    final existing = _database.select(
      'SELECT id, organization_id, code, name FROM repositories WHERE organization_id = ? AND code = ?',
      [_organizationId, 'LOCAL'],
    );
    if (existing.isNotEmpty) return _repository(existing.single);
    const id = 'repository-local';
    _database.execute(
      'INSERT INTO repositories(id, organization_id, code, name) VALUES(?, ?, ?, ?)',
      [id, _organizationId, 'LOCAL', '本地档案库'],
    );
    return Repository(
        id: id, organizationId: _organizationId, code: 'LOCAL', name: '本地档案库');
  }

  Repository repositoryById(String id) {
    final rows = _database.select(
      'SELECT id, organization_id, code, name FROM repositories WHERE organization_id = ? AND id = ?',
      [_organizationId, id],
    );
    if (rows.isEmpty) throw StateError('Repository not found');
    return _repository(rows.single);
  }

  ArchiveRole loadRole() {
    final rows = _database.select(
        'SELECT value FROM settings WHERE organization_id = ? AND key = ?',
        [_organizationId, 'role']);
    if (rows.isEmpty) return ArchiveRole.admin;
    return ArchiveRole.values.byName(rows.single.values.single.toString());
  }

  String? getSetting(String key) {
    final rows = _database.select(
        'SELECT value FROM settings WHERE organization_id = ? AND key = ?',
        [_organizationId, key]);
    return rows.isEmpty ? null : rows.single.values.single.toString();
  }

  void setSetting(String key, String value) {
    _database.execute(
      'INSERT INTO settings(organization_id, key, value) VALUES(?, ?, ?) ON CONFLICT(organization_id, key) DO UPDATE SET value = excluded.value',
      [_organizationId, key, value],
    );
  }

  void saveRole(ArchiveRole role) {
    _database.execute(
      'INSERT INTO settings(organization_id, key, value) VALUES(?, ?, ?) ON CONFLICT(organization_id, key) DO UPDATE SET value = excluded.value',
      [_organizationId, 'role', role.name],
    );
  }

  List<Accession> accessionsFor(String organizationId) {
    return _database
        .select(
            'SELECT id, repository_id, title, source, status, created_at, created_by FROM accessions WHERE organization_id = ? ORDER BY created_at DESC, id',
            [organizationId])
        .map(_accession)
        .toList();
  }

  Accession accessionById(String id) {
    final rows = _database.select(
      'SELECT id, repository_id, title, source, status, created_at, created_by FROM accessions WHERE organization_id = ? AND id = ?',
      [_organizationId, id],
    );
    if (rows.isEmpty) throw StateError('Accession not found');
    return _accession(rows.single);
  }

  void insertAccession(Accession accession) {
    _database.execute(
      'INSERT INTO accessions(id, organization_id, repository_id, title, source, status, created_at, created_by) VALUES(?, ?, ?, ?, ?, ?, ?, ?)',
      [
        accession.id,
        _organizationId,
        accession.repositoryId,
        accession.title,
        accession.source,
        accession.status.name,
        accession.createdAt.millisecondsSinceEpoch,
        accession.createdBy
      ],
    );
  }

  void updateAccessionStatus(String id, AccessionStatus status) {
    _database.execute(
      'UPDATE accessions SET status = ? WHERE organization_id = ? AND id = ?',
      [status.name, _organizationId, id],
    );
  }

  List<ArchivalUnit> unitsFor(
    String organizationId, {
    String? repositoryId,
    String? accessionId,
    List<AccessLevel>? accessLevels,
    bool includeDisposed = false,
  }) {
    final sql = StringBuffer(
        'SELECT id, repository_id, accession_id, parent_id, level, archive_number, title, description, access_level, created_at, disposed_at, disposition_id FROM archival_units WHERE organization_id = ?');
    final parameters = <Object?>[organizationId];
    if (!includeDisposed) {
      sql.write(' AND disposed_at IS NULL');
    }
    if (repositoryId != null) {
      sql.write(' AND repository_id = ?');
      parameters.add(repositoryId);
    }
    if (accessionId != null) {
      sql.write(' AND accession_id = ?');
      parameters.add(accessionId);
    }
    if (accessLevels != null) {
      if (accessLevels.isEmpty) return const [];
      sql.write(
          ' AND access_level IN (${accessLevels.map((_) => '?').join(',')})');
      parameters.addAll(accessLevels.map((level) => level.name));
    }
    sql.write(' ORDER BY archive_number, id');
    return _database.select(sql.toString(), parameters).map(_unit).toList();
  }

  ArchivalUnit unitById(String id,
      {List<AccessLevel>? accessLevels, bool includeDisposed = false}) {
    final units = unitsFor(_organizationId,
        accessLevels: accessLevels, includeDisposed: includeDisposed);
    final matches = units.where((unit) => unit.id == id);
    if (matches.isEmpty) {
      throw StateError('Archival unit not found or not visible');
    }
    return matches.single;
  }

  int countUnits({bool includeDisposed = false}) {
    final rows = _database.select(
      'SELECT COUNT(*) FROM archival_units WHERE organization_id = ?'
      '${includeDisposed ? '' : ' AND disposed_at IS NULL'}',
      [_organizationId],
    );
    return rows.single.values.single as int;
  }

  List<String> disposedUnitIds() {
    return _database
        .select(
            'SELECT id FROM archival_units WHERE organization_id = ? AND disposed_at IS NOT NULL ORDER BY id',
            [_organizationId])
        .map((row) => row.values.single as String)
        .toList(growable: false);
  }

  void _requireUpdatedRow(String errorMessage) {
    final count =
        _database.select('SELECT changes()').single.values.single as int;
    if (count == 0) throw StateError(errorMessage);
  }

  void markUnitDisposed(String unitId, String dispositionId, DateTime when) {
    _database.execute(
      'UPDATE archival_units SET disposed_at = ?, disposition_id = ? WHERE organization_id = ? AND id = ?',
      [
        when.toUtc().microsecondsSinceEpoch,
        dispositionId,
        _organizationId,
        unitId,
      ],
    );
    _requireUpdatedRow('Archival unit not found');
    if (_ftsAvailable) {
      _database.execute(
          'DELETE FROM archival_units_fts WHERE unit_id = ?', [unitId]);
    }
  }

  List<ArchiveOperator> operators() {
    return _database
        .select(
            'SELECT id, name, role, active, created_at FROM archive_operators ORDER BY name, id')
        .map(_operator)
        .toList(growable: false);
  }

  ArchiveOperator ensureOperator(String name, ArchiveRole role) {
    final normalized = name.trim();
    if (normalized.isEmpty) {
      throw const FormatException('Operator name is required');
    }
    final existing = _database.select(
        'SELECT id, name, role, active, created_at FROM archive_operators WHERE name = ?',
        [normalized]);
    if (existing.isNotEmpty) return _operator(existing.single);
    final operator = ArchiveOperator(
      id: newArchiveId('operator'),
      name: normalized,
      role: role,
      active: true,
      createdAt: DateTime.now().toUtc(),
    );
    _database.execute(
      'INSERT INTO archive_operators(id, name, role, active, created_at) VALUES(?, ?, ?, ?, ?)',
      [
        operator.id,
        operator.name,
        operator.role.name,
        operator.active ? 1 : 0,
        operator.createdAt.microsecondsSinceEpoch,
      ],
    );
    return operator;
  }

  void setOperatorActive(String id, bool active) {
    _database.execute(
      'UPDATE archive_operators SET active = ? WHERE id = ?',
      [active ? 1 : 0, id],
    );
    _requireUpdatedRow('Archive operator not found');
  }

  List<RetentionPolicy> retentionPolicies() {
    return _database
        .select(
            'SELECT id, code, name, trigger, years, permanent, created_at FROM retention_policies ORDER BY code, id')
        .map(_retentionPolicy)
        .toList(growable: false);
  }

  RetentionPolicy policyById(String id) {
    final rows = _database.select(
      'SELECT id, code, name, trigger, years, permanent, created_at FROM retention_policies WHERE id = ?',
      [id],
    );
    if (rows.isEmpty) throw StateError('Retention policy not found');
    return _retentionPolicy(rows.single);
  }

  void insertRetentionPolicy(RetentionPolicy policy) {
    _database.execute(
      'INSERT INTO retention_policies(id, code, name, trigger, years, permanent, created_at) VALUES(?, ?, ?, ?, ?, ?, ?)',
      [
        policy.id,
        policy.code,
        policy.name,
        policy.trigger.name,
        policy.years,
        policy.permanent ? 1 : 0,
        policy.createdAt.microsecondsSinceEpoch,
      ],
    );
  }

  RetentionAssignment? assignmentForUnit(String unitId) {
    final rows = _database.select(
      'SELECT unit_id, policy_id, trigger_date, due_at, status, assigned_by, assigned_at FROM retention_assignments WHERE unit_id = ?',
      [unitId],
    );
    return rows.isEmpty ? null : _retentionAssignment(rows.single);
  }

  void upsertRetentionAssignment(RetentionAssignment assignment) {
    _database.execute('''
      INSERT INTO retention_assignments(
        unit_id, policy_id, trigger_date, due_at, status, assigned_by, assigned_at
      ) VALUES(?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(unit_id) DO UPDATE SET
        policy_id = excluded.policy_id,
        trigger_date = excluded.trigger_date,
        due_at = excluded.due_at,
        status = excluded.status,
        assigned_by = excluded.assigned_by,
        assigned_at = excluded.assigned_at
    ''', [
      assignment.unitId,
      assignment.policyId,
      assignment.triggerDate?.toUtc().microsecondsSinceEpoch,
      assignment.dueAt?.toUtc().microsecondsSinceEpoch,
      assignment.status.name,
      assignment.assignedBy,
      assignment.assignedAt.microsecondsSinceEpoch,
    ]);
  }

  List<RetentionAssignment> allRetentionAssignments(
      {bool includeDisposed = false}) {
    return _database
        .select('''
          SELECT a.unit_id, a.policy_id, a.trigger_date, a.due_at,
                 a.status, a.assigned_by, a.assigned_at
            FROM retention_assignments a
            JOIN archival_units u ON u.id = a.unit_id
           WHERE u.organization_id = ?
             ${includeDisposed ? '' : 'AND u.disposed_at IS NULL'}
           ORDER BY a.unit_id
        ''', [_organizationId])
        .map(_retentionAssignment)
        .toList(growable: false);
  }

  void insertRetentionEvent(RetentionEvent event) {
    _database.execute(
      'INSERT INTO retention_events(id, unit_id, event_type, occurred_at, actor, details_json) VALUES(?, ?, ?, ?, ?, ?)',
      [
        event.id,
        event.unitId,
        event.eventType,
        event.occurredAt.microsecondsSinceEpoch,
        event.actor,
        event.detailsJson,
      ],
    );
  }

  List<RetentionEvent> retentionEventsForUnit(String unitId) {
    return _database.select('''
          SELECT id, unit_id, event_type, occurred_at, actor, details_json
            FROM retention_events WHERE unit_id = ? ORDER BY occurred_at, id
        ''', [unitId]).map(_retentionEvent).toList(growable: false);
  }

  List<LegalHold> holdsForUnit(String unitId) {
    return _database.select('''
          SELECT id, unit_id, reason, created_by, created_at,
                 released_by, released_at, release_reason
            FROM legal_holds WHERE unit_id = ? ORDER BY created_at, id
        ''', [unitId]).map(_legalHold).toList(growable: false);
  }

  List<LegalHold> allLegalHolds({bool activeOnly = false}) {
    return _database.select('''
          SELECT id, unit_id, reason, created_by, created_at,
                 released_by, released_at, release_reason
            FROM legal_holds
            ${activeOnly ? 'WHERE released_at IS NULL' : ''}
           ORDER BY created_at, id
        ''').map(_legalHold).toList(growable: false);
  }

  void insertLegalHold(LegalHold hold) {
    _database.execute('''
      INSERT INTO legal_holds(
        id, unit_id, reason, created_by, created_at,
        released_by, released_at, release_reason
      ) VALUES(?, ?, ?, ?, ?, ?, ?, ?)
    ''', [
      hold.id,
      hold.unitId,
      hold.reason,
      hold.createdBy,
      hold.createdAt.microsecondsSinceEpoch,
      hold.releasedBy,
      hold.releasedAt?.microsecondsSinceEpoch,
      hold.releaseReason,
    ]);
  }

  void releaseLegalHold(
      String id, String releasedBy, DateTime releasedAt, String reason) {
    _database.execute('''
      UPDATE legal_holds
         SET released_by = ?, released_at = ?, release_reason = ?
       WHERE id = ? AND released_at IS NULL
    ''', [
      releasedBy,
      releasedAt.toUtc().microsecondsSinceEpoch,
      reason,
      id,
    ]);
    _requireUpdatedRow('Active legal hold not found');
  }

  void insertPhysicalDisposition(PhysicalDispositionRecord record) {
    _database.execute('''
      INSERT INTO physical_dispositions(
        id, organization_id, unit_id, reason, recovery_days, policy_snapshot_json,
        due_at, scope_fingerprint, restore_access, requested_by, requested_at, status,
        approval1_by, approval1_at, approval2_by, approval2_at, recovery_path,
        recovery_sha256, recovery_key_target, evidence_path, evidence_sha256,
        purge_after, content_purged, executed_by, executed_at, error,
        created_at, updated_at
      ) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    ''', [
      record.id,
      _organizationId,
      record.unitId,
      record.reason,
      record.recoveryDays,
      record.policySnapshotJson,
      record.dueAt.microsecondsSinceEpoch,
      record.scopeFingerprint,
      record.restoreAccess ? 1 : 0,
      record.requestedBy,
      record.requestedAt.microsecondsSinceEpoch,
      record.status.name,
      record.approval1By,
      record.approval1At?.microsecondsSinceEpoch,
      record.approval2By,
      record.approval2At?.microsecondsSinceEpoch,
      record.recoveryPath,
      record.recoverySha256,
      record.recoveryKeyTarget,
      record.evidencePath,
      record.evidenceSha256,
      record.purgeAfter?.microsecondsSinceEpoch,
      record.contentPurged ? 1 : 0,
      record.executedBy,
      record.executedAt?.microsecondsSinceEpoch,
      record.error,
      record.createdAt.microsecondsSinceEpoch,
      record.updatedAt.microsecondsSinceEpoch,
    ]);
  }

  void updatePhysicalDisposition(PhysicalDispositionRecord record) {
    _database.execute('''
      UPDATE physical_dispositions
         SET status = ?, approval1_by = ?, approval1_at = ?, approval2_by = ?,
             approval2_at = ?, recovery_path = ?, recovery_sha256 = ?,
             recovery_key_target = ?, evidence_path = ?, evidence_sha256 = ?,
             purge_after = ?, content_purged = ?, executed_by = ?, executed_at = ?,
             error = ?, updated_at = ?
       WHERE organization_id = ? AND id = ?
    ''', [
      record.status.name,
      record.approval1By,
      record.approval1At?.microsecondsSinceEpoch,
      record.approval2By,
      record.approval2At?.microsecondsSinceEpoch,
      record.recoveryPath,
      record.recoverySha256,
      record.recoveryKeyTarget,
      record.evidencePath,
      record.evidenceSha256,
      record.purgeAfter?.microsecondsSinceEpoch,
      record.contentPurged ? 1 : 0,
      record.executedBy,
      record.executedAt?.microsecondsSinceEpoch,
      record.error,
      record.updatedAt.microsecondsSinceEpoch,
      _organizationId,
      record.id,
    ]);
    _requireUpdatedRow('Physical disposition not found');
  }

  PhysicalDispositionRecord? physicalDispositionById(String id) {
    final rows = _database.select(
        '$_physicalDispositionColumns WHERE organization_id = ? AND id = ?',
        [_organizationId, id]);
    return rows.isEmpty ? null : _physicalDisposition(rows.single);
  }

  List<PhysicalDispositionRecord> physicalDispositions({
    String? unitId,
    PhysicalDispositionStatus? status,
    int limit = 100,
  }) {
    if (limit <= 0) return const [];
    final conditions = <String>['organization_id = ?'];
    final parameters = <Object?>[_organizationId];
    if (unitId != null) {
      conditions.add('unit_id = ?');
      parameters.add(unitId);
    }
    if (status != null) {
      conditions.add('status = ?');
      parameters.add(status.name);
    }
    parameters.add(limit);
    return _database
        .select('''$_physicalDispositionColumns
          WHERE ${conditions.join(' AND ')}
          ORDER BY updated_at DESC, id DESC LIMIT ?''', parameters)
        .map(_physicalDisposition)
        .toList(growable: false);
  }

  PhysicalDispositionRecord? activePhysicalDispositionForUnit(String unitId) =>
      physicalDispositions(unitId: unitId, limit: 100).firstOrNull;

  List<ContentObject> contentForUnits(List<String> unitIds) {
    if (unitIds.isEmpty) return const [];
    final placeholders = unitIds.map((_) => '?').join(',');
    return _database
        .select('''SELECT c.id, c.unit_id, c.name, c.mime, c.size, c.sha256,
                 c.created_at, c.access_level, c.format_id, c.format_name,
                 c.risk_level, c.trust_state, c.security_state,
                 c.antivirus_scanned, c.assessment_json
            FROM content_objects c
           WHERE c.organization_id = ? AND c.unit_id IN ($placeholders)
           ORDER BY c.unit_id, c.name, c.id''', [_organizationId, ...unitIds])
        .map(_content)
        .toList(growable: false);
  }

  List<Bitstream> bitstreamsForUnits(List<String> unitIds) {
    if (unitIds.isEmpty) return const [];
    final placeholders = unitIds.map((_) => '?').join(',');
    return _database
        .select('''SELECT DISTINCT b.id, b.sha256, b.size, b.object_key
            FROM bitstreams b
            JOIN representations r ON r.bitstream_id = b.id
            JOIN content_objects c ON c.id = r.content_id
           WHERE b.organization_id = ? AND c.unit_id IN ($placeholders)
           ORDER BY b.sha256''', [_organizationId, ...unitIds])
        .map(_bitstream)
        .toList(growable: false);
  }

  Set<String> bitstreamReferencesOutsideScope(
      List<String> bitstreamIds, List<String> unitIds) {
    if (bitstreamIds.isEmpty || unitIds.isEmpty) return const {};
    final bitstreamPlaceholders = bitstreamIds.map((_) => '?').join(',');
    final unitPlaceholders = unitIds.map((_) => '?').join(',');
    return _database
        .select('''SELECT DISTINCT r.bitstream_id
            FROM representations r
            JOIN content_objects c ON c.id = r.content_id
           WHERE r.organization_id = ? AND r.bitstream_id IN ($bitstreamPlaceholders)
             AND c.unit_id NOT IN ($unitPlaceholders)''',
            [_organizationId, ...bitstreamIds, ...unitIds])
        .map((row) => row.values.single.toString())
        .toSet();
  }

  void markPhysicalUnitsDisposed(
      List<String> unitIds, String dispositionId, DateTime when) {
    if (unitIds.isEmpty) return;
    final placeholders = unitIds.map((_) => '?').join(',');
    _database.execute(
        '''UPDATE archival_units
      SET disposed_at = ?, disposition_id = ?
      WHERE organization_id = ? AND id IN ($placeholders) AND disposed_at IS NULL''',
        [
          when.microsecondsSinceEpoch,
          dispositionId,
          _organizationId,
          ...unitIds
        ]);
  }

  void restorePhysicalUnits(List<String> unitIds, String dispositionId) {
    if (unitIds.isEmpty) return;
    final placeholders = unitIds.map((_) => '?').join(',');
    _database.execute('''UPDATE archival_units
      SET disposed_at = NULL, disposition_id = NULL
      WHERE organization_id = ? AND id IN ($placeholders) AND disposition_id = ?''',
        [_organizationId, ...unitIds, dispositionId]);
  }

  void purgePhysicalContent(
      List<String> unitIds, List<String> deletableBitstreamIds) {
    if (unitIds.isEmpty) return;
    final unitPlaceholders = unitIds.map((_) => '?').join(',');
    _database.execute('''DELETE FROM archive_content_index
      WHERE content_id IN (SELECT id FROM content_objects
        WHERE organization_id = ? AND unit_id IN ($unitPlaceholders))''',
        [_organizationId, ...unitIds]);
    _database.execute('''DELETE FROM representation_events
      WHERE content_id IN (SELECT id FROM content_objects
        WHERE organization_id = ? AND unit_id IN ($unitPlaceholders))''',
        [_organizationId, ...unitIds]);
    _database.execute('''DELETE FROM representations
      WHERE content_id IN (SELECT id FROM content_objects
        WHERE organization_id = ? AND unit_id IN ($unitPlaceholders))''',
        [_organizationId, ...unitIds]);
    _database.execute('''DELETE FROM content_objects
      WHERE organization_id = ? AND unit_id IN ($unitPlaceholders)''',
        [_organizationId, ...unitIds]);
    if (deletableBitstreamIds.isNotEmpty) {
      final bitstreamPlaceholders =
          deletableBitstreamIds.map((_) => '?').join(',');
      _database.execute('''DELETE FROM fixity_findings
        WHERE bitstream_id IN ($bitstreamPlaceholders)''',
          deletableBitstreamIds);
      _database.execute('''DELETE FROM bitstreams
        WHERE organization_id = ? AND id IN ($bitstreamPlaceholders)''',
          [_organizationId, ...deletableBitstreamIds]);
    }
  }

  DispositionRequest? activeDispositionForUnit(String unitId) {
    final rows = _database.select('''
      SELECT id, unit_id, policy_snapshot_json, due_at, requested_by,
             requested_at, status, approval1_by, approval1_at,
             approval2_by, approval2_at, executed_by, executed_at,
             certificate_path, certificate_sha256, snapshot_path
        FROM disposition_requests
       WHERE unit_id = ? AND status NOT IN ('executed', 'rejected')
       ORDER BY requested_at DESC, id DESC LIMIT 1
    ''', [unitId]);
    return rows.isEmpty ? null : _dispositionRequest(rows.single);
  }

  List<DispositionRequest> dispositionRequests({bool includeExecuted = false}) {
    return _database.select('''
          SELECT id, unit_id, policy_snapshot_json, due_at, requested_by,
                 requested_at, status, approval1_by, approval1_at,
                 approval2_by, approval2_at, executed_by, executed_at,
                 certificate_path, certificate_sha256, snapshot_path
            FROM disposition_requests
            ${includeExecuted ? '' : "WHERE status != 'executed'"}
           ORDER BY requested_at DESC, id DESC
        ''').map(_dispositionRequest).toList(growable: false);
  }

  DispositionRequest dispositionById(String id) {
    final rows = _database.select('''
      SELECT id, unit_id, policy_snapshot_json, due_at, requested_by,
             requested_at, status, approval1_by, approval1_at,
             approval2_by, approval2_at, executed_by, executed_at,
             certificate_path, certificate_sha256, snapshot_path
        FROM disposition_requests WHERE id = ?
    ''', [id]);
    if (rows.isEmpty) throw StateError('Disposition request not found');
    return _dispositionRequest(rows.single);
  }

  void insertDispositionRequest(DispositionRequest request) {
    _database.execute('''
      INSERT INTO disposition_requests(
        id, unit_id, policy_snapshot_json, due_at, requested_by,
        requested_at, status, approval1_by, approval1_at,
        approval2_by, approval2_at, executed_by, executed_at,
        certificate_path, certificate_sha256, snapshot_path
      ) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    ''', [
      request.id,
      request.unitId,
      request.policySnapshotJson,
      request.dueAt.microsecondsSinceEpoch,
      request.requestedBy,
      request.requestedAt.microsecondsSinceEpoch,
      request.status.name,
      request.approval1By,
      request.approval1At?.microsecondsSinceEpoch,
      request.approval2By,
      request.approval2At?.microsecondsSinceEpoch,
      request.executedBy,
      request.executedAt?.microsecondsSinceEpoch,
      request.certificatePath,
      request.certificateSha256,
      request.snapshotPath,
    ]);
  }

  void updateDispositionRequest(DispositionRequest request) {
    _database.execute('''
      UPDATE disposition_requests SET
        unit_id = ?, policy_snapshot_json = ?, due_at = ?, requested_by = ?,
        requested_at = ?, status = ?, approval1_by = ?, approval1_at = ?,
        approval2_by = ?, approval2_at = ?, executed_by = ?, executed_at = ?,
        certificate_path = ?, certificate_sha256 = ?, snapshot_path = ?
       WHERE id = ?
    ''', [
      request.unitId,
      request.policySnapshotJson,
      request.dueAt.microsecondsSinceEpoch,
      request.requestedBy,
      request.requestedAt.microsecondsSinceEpoch,
      request.status.name,
      request.approval1By,
      request.approval1At?.microsecondsSinceEpoch,
      request.approval2By,
      request.approval2At?.microsecondsSinceEpoch,
      request.executedBy,
      request.executedAt?.microsecondsSinceEpoch,
      request.certificatePath,
      request.certificateSha256,
      request.snapshotPath,
      request.id,
    ]);
    _requireUpdatedRow('Disposition request not found');
  }

  void insertUnit(ArchivalUnit unit) {
    _database.execute(
      'INSERT INTO archival_units(id, organization_id, repository_id, accession_id, parent_id, level, archive_number, title, description, access_level, created_at) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      [
        unit.id,
        _organizationId,
        unit.repositoryId,
        unit.accessionId,
        unit.parentId,
        unit.level.name,
        unit.archiveNumber,
        unit.title,
        unit.description,
        unit.accessLevel.name,
        unit.createdAt.millisecondsSinceEpoch
      ],
    );
  }

  void insertContent(ContentObject content) {
    final assessment = content.assessment;
    _database.execute(
      'INSERT INTO content_objects(id, organization_id, unit_id, name, mime, size, sha256, created_at, access_level, format_id, format_name, risk_level, trust_state, security_state, antivirus_scanned, assessment_json) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      [
        content.id,
        _organizationId,
        content.unitId,
        content.name,
        content.mime,
        content.size,
        content.sha256,
        content.createdAt.millisecondsSinceEpoch,
        content.accessLevel.name,
        assessment?.formatId ?? 'unknown',
        assessment?.formatName ?? '未知格式',
        (assessment?.risk ?? ArchiveRiskLevel.unknown).name,
        (assessment?.trustState ?? ArchiveTrustState.legacyUnassessed).name,
        (assessment?.securityState ?? ArchiveSecurityState.notScanned).name,
        assessment?.antivirusScanned == true ? 1 : 0,
        assessment == null ? null : canonicalJson(assessment.toJson()),
      ],
    );
    final unit = unitById(content.unitId);
    reindexUnit(unit);
  }

  List<ContentObject> contentForUnit(String unitId,
      {bool includeDescendants = false}) {
    final sql = includeDescendants
        ? '''WITH RECURSIVE descendants(id) AS (
             SELECT id FROM archival_units WHERE organization_id = ? AND id = ?
             UNION SELECT u.id FROM archival_units u JOIN descendants d ON u.parent_id = d.id WHERE u.organization_id = ?
           )
           SELECT c.id, c.unit_id, c.name, c.mime, c.size, c.sha256, c.created_at, c.access_level,
                  c.format_id, c.format_name, c.risk_level, c.trust_state, c.security_state,
                  c.antivirus_scanned, c.assessment_json
           FROM content_objects c JOIN descendants d ON c.unit_id = d.id
           WHERE c.organization_id = ? ORDER BY c.name, c.id'''
        : '''SELECT c.id, c.unit_id, c.name, c.mime, c.size, c.sha256, c.created_at, c.access_level,
                  c.format_id, c.format_name, c.risk_level, c.trust_state, c.security_state,
                  c.antivirus_scanned, c.assessment_json
           FROM content_objects c JOIN archival_units u ON c.unit_id = u.id
           WHERE c.organization_id = ? AND u.organization_id = ? AND c.unit_id = ? ORDER BY c.name, c.id''';
    final parameters = includeDescendants
        ? <Object?>[_organizationId, unitId, _organizationId, _organizationId]
        : <Object?>[_organizationId, _organizationId, unitId];
    return _database.select(sql, parameters).map(_content).toList();
  }

  void insertContentIntake(ContentIntakeRecord record) {
    _database.execute('''
      INSERT INTO content_intakes(
        id, organization_id, source_type, source_ref, title, status,
        proof_json, proof_sha256, unit_ids_json, object_ids_json, error,
        created_at, created_by
      ) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    ''', [
      record.id,
      _organizationId,
      record.sourceType.name,
      record.sourceRef,
      record.title,
      record.status.name,
      record.proofJson,
      record.proofSha256,
      record.unitIdsJson,
      record.objectIdsJson,
      record.error,
      record.createdAt.microsecondsSinceEpoch,
      record.createdBy,
    ]);
  }

  void updateContentIntake(ContentIntakeRecord record) {
    _database.execute('''
      UPDATE content_intakes
         SET status = ?, proof_json = ?, proof_sha256 = ?, unit_ids_json = ?,
             object_ids_json = ?, error = ?
       WHERE organization_id = ? AND id = ?
    ''', [
      record.status.name,
      record.proofJson,
      record.proofSha256,
      record.unitIdsJson,
      record.objectIdsJson,
      record.error,
      _organizationId,
      record.id,
    ]);
    _requireUpdatedRow('Content intake not found');
  }

  List<ContentIntakeRecord> contentIntakes({
    ContentSourceType? sourceType,
    ContentIntakeStatus? status,
    int limit = 100,
  }) {
    if (limit <= 0) return const [];
    final conditions = <String>['organization_id = ?'];
    final parameters = <Object?>[_organizationId];
    if (sourceType != null) {
      conditions.add('source_type = ?');
      parameters.add(sourceType.name);
    }
    if (status != null) {
      conditions.add('status = ?');
      parameters.add(status.name);
    }
    parameters.add(limit);
    return _database.select('''
          SELECT id, source_type, source_ref, title, status, proof_json,
                 proof_sha256, unit_ids_json, object_ids_json, error,
                 created_at, created_by
            FROM content_intakes
           WHERE ${conditions.join(' AND ')}
           ORDER BY created_at DESC, id DESC LIMIT ?
        ''', parameters).map(_contentIntake).toList(growable: false);
  }

  ContentIntakeRecord? contentIntakeById(String id) {
    final rows = _database.select('''
      SELECT id, source_type, source_ref, title, status, proof_json,
             proof_sha256, unit_ids_json, object_ids_json, error,
             created_at, created_by
        FROM content_intakes
       WHERE organization_id = ? AND id = ?
    ''', [_organizationId, id]);
    return rows.isEmpty ? null : _contentIntake(rows.single);
  }

  void insertClassificationSuggestion(ClassificationSuggestion suggestion) {
    _database.execute('''
      INSERT INTO classification_suggestions(
        id, organization_id, intake_id, unit_id, suggested_title,
        suggested_category, suggested_keywords_json, suggested_access_level,
        confidence, reasons_json, evidence_json, unit_fingerprint, status,
        correction_json, reviewed_by, reviewed_at, created_at
      ) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    ''', [
      suggestion.id,
      _organizationId,
      suggestion.intakeId,
      suggestion.unitId,
      suggestion.suggestedTitle,
      suggestion.suggestedCategory,
      canonicalJson(suggestion.suggestedKeywords),
      suggestion.suggestedAccessLevel.name,
      suggestion.confidence,
      suggestion.reasonsJson,
      suggestion.evidenceJson,
      suggestion.unitFingerprint,
      suggestion.status.name,
      suggestion.correctionJson,
      suggestion.reviewedBy,
      suggestion.reviewedAt?.microsecondsSinceEpoch,
      suggestion.createdAt.microsecondsSinceEpoch,
    ]);
  }

  List<ClassificationSuggestion> classificationSuggestions({
    String? unitId,
    String? intakeId,
    ClassificationSuggestionStatus? status,
    List<AccessLevel>? accessLevels,
    int limit = 100,
  }) {
    if (limit <= 0) return const [];
    final conditions = <String>['s.organization_id = ?'];
    final parameters = <Object?>[_organizationId];
    if (unitId != null) {
      conditions.add('s.unit_id = ?');
      parameters.add(unitId);
    }
    if (intakeId != null) {
      conditions.add('s.intake_id = ?');
      parameters.add(intakeId);
    }
    if (status != null) {
      conditions.add('s.status = ?');
      parameters.add(status.name);
    }
    if (accessLevels != null) {
      if (accessLevels.isEmpty) return const [];
      conditions.add(
          'u.access_level IN (${accessLevels.map((_) => '?').join(', ')})');
      parameters.addAll(accessLevels.map((level) => level.name));
    }
    parameters.add(limit);
    return _database.select('''
          SELECT ${_classificationSuggestionColumns('s')}
            FROM classification_suggestions s
            JOIN archival_units u ON u.id = s.unit_id
                                  AND u.organization_id = s.organization_id
           WHERE ${conditions.join(' AND ')}
           ORDER BY s.created_at DESC, s.id DESC LIMIT ?
        ''', parameters).map(_classificationSuggestion).toList(growable: false);
  }

  ClassificationSuggestion? classificationSuggestionById(
    String id, {
    List<AccessLevel>? accessLevels,
  }) {
    final conditions = <String>[
      's.organization_id = ?',
      's.id = ?',
    ];
    final parameters = <Object?>[_organizationId, id];
    if (accessLevels != null) {
      if (accessLevels.isEmpty) return null;
      conditions.add(
          'u.access_level IN (${accessLevels.map((_) => '?').join(', ')})');
      parameters.addAll(accessLevels.map((level) => level.name));
    }
    final rows = _database.select('''
      SELECT ${_classificationSuggestionColumns('s')}
        FROM classification_suggestions s
        JOIN archival_units u ON u.id = s.unit_id
                              AND u.organization_id = s.organization_id
       WHERE ${conditions.join(' AND ')}
    ''', parameters);
    return rows.isEmpty ? null : _classificationSuggestion(rows.single);
  }

  void updateClassificationSuggestion(ClassificationSuggestion suggestion) {
    _database.execute('''
      UPDATE classification_suggestions
         SET status = ?, correction_json = ?, reviewed_by = ?, reviewed_at = ?
       WHERE organization_id = ? AND id = ?
    ''', [
      suggestion.status.name,
      suggestion.correctionJson,
      suggestion.reviewedBy,
      suggestion.reviewedAt?.microsecondsSinceEpoch,
      _organizationId,
      suggestion.id,
    ]);
    _requireUpdatedRow('Classification suggestion not found');
  }

  void completeClassificationReview(
    ClassificationSuggestion suggestion, {
    required String expectedFingerprint,
  }) {
    _database.execute('''
      UPDATE classification_suggestions
         SET status = ?, correction_json = ?, reviewed_by = ?, reviewed_at = ?
       WHERE organization_id = ? AND id = ? AND status = ? AND unit_fingerprint = ?
    ''', [
      suggestion.status.name,
      suggestion.correctionJson,
      suggestion.reviewedBy,
      suggestion.reviewedAt?.microsecondsSinceEpoch,
      _organizationId,
      suggestion.id,
      ClassificationSuggestionStatus.pending.name,
      expectedFingerprint,
    ]);
    _requireUpdatedRow(
        'Classification suggestion changed or was already reviewed');
  }

  void updateUnitClassification(ArchivalUnit unit) {
    _database.execute('''
      UPDATE archival_units
         SET title = ?, description = ?, access_level = ?
       WHERE organization_id = ? AND id = ? AND disposed_at IS NULL
    ''', [
      unit.title,
      unit.description,
      unit.accessLevel.name,
      _organizationId,
      unit.id,
    ]);
    _requireUpdatedRow('Archival unit not found or disposed');
    reindexUnit(unit);
  }

  void upsertContentIndex(ContentIndexEntry entry) {
    _database.execute('''
      INSERT INTO archive_content_index(
        content_id, text, source_sha256, extractor, status, updated_at
      ) VALUES(?, ?, ?, ?, ?, ?)
      ON CONFLICT(content_id) DO UPDATE SET
        text = excluded.text,
        source_sha256 = excluded.source_sha256,
        extractor = excluded.extractor,
        status = excluded.status,
        updated_at = excluded.updated_at
    ''', [
      entry.contentId,
      entry.text,
      entry.sourceSha256,
      entry.extractor,
      entry.status.name,
      entry.updatedAt.toUtc().microsecondsSinceEpoch,
    ]);
  }

  ContentIndexEntry? contentIndexFor(String contentId) {
    final rows = _database.select('''
      SELECT i.content_id, i.text, i.source_sha256, i.extractor, i.status,
             i.updated_at
        FROM archive_content_index i
        JOIN content_objects c ON c.id = i.content_id
       WHERE c.organization_id = ? AND i.content_id = ?
    ''', [_organizationId, contentId]);
    return rows.isEmpty ? null : _contentIndexEntry(rows.single);
  }

  List<Map<String, Object?>> searchContent(
    String query,
    List<AccessLevel> accessLevels, {
    int limit = 100,
  }) {
    final normalized = query.trim();
    if (normalized.isEmpty || accessLevels.isEmpty || limit <= 0) {
      return const [];
    }
    final accessPlaceholders = accessLevels.map((_) => '?').join(',');
    if (_contentFtsAvailable) {
      final match = normalized
          .split(RegExp(r'\s+'))
          .where((part) => part.isNotEmpty)
          .map((part) => '"${part.replaceAll('"', '""')}"*')
          .join(' AND ');
      try {
        return _database
            .select('''
          SELECT c.id AS content_id, c.unit_id, c.name, c.mime, c.size,
                 c.sha256, c.access_level, i.text, i.source_sha256,
                 i.extractor, i.status, i.updated_at,
                 snippet(archive_content_fts, 1, '', '', '…', 32) AS snippet
            FROM archive_content_fts
            JOIN archive_content_index i ON i.content_id = archive_content_fts.content_id
            JOIN content_objects c ON c.id = i.content_id
           WHERE archive_content_fts MATCH ?
             AND c.organization_id = ?
             AND c.access_level IN ($accessPlaceholders)
             AND i.status = ?
           ORDER BY rank, c.id
           LIMIT ?
        ''', [
              match,
              _organizationId,
              ...accessLevels.map((level) => level.name),
              ContentIndexStatus.indexed.name,
              limit,
            ])
            .map(_contentSearchResult)
            .toList(growable: false);
      } on SqliteException {
        return _searchContentLike(normalized, accessLevels, limit);
      }
    }
    return _searchContentLike(normalized, accessLevels, limit);
  }

  List<Map<String, Object?>> _searchContentLike(
    String query,
    List<AccessLevel> accessLevels,
    int limit,
  ) {
    final placeholders = accessLevels.map((_) => '?').join(',');
    final pattern =
        '%${query.replaceAll(r'\', r'\\').replaceAll('%', r'\%').replaceAll('_', r'\_')}%';
    return _database
        .select('''
      SELECT c.id AS content_id, c.unit_id, c.name, c.mime, c.size,
             c.sha256, c.access_level, i.text, i.source_sha256,
             i.extractor, i.status, i.updated_at, i.text AS snippet
        FROM archive_content_index i
        JOIN content_objects c ON c.id = i.content_id
       WHERE c.organization_id = ?
         AND c.access_level IN ($placeholders)
         AND i.status = ?
         AND lower(i.text) LIKE lower(?) ESCAPE '\\'
       ORDER BY c.id
       LIMIT ?
    ''', [
          _organizationId,
          ...accessLevels.map((level) => level.name),
          ContentIndexStatus.indexed.name,
          pattern,
          limit,
        ])
        .map(_contentSearchResult)
        .toList(growable: false);
  }

  void deleteContentIndex(String contentId) {
    _database.execute('''
      DELETE FROM archive_content_index
       WHERE content_id = ?
         AND EXISTS(
           SELECT 1 FROM content_objects c
            WHERE c.id = archive_content_index.content_id
              AND c.organization_id = ?
         )
    ''', [contentId, _organizationId]);
  }

  int indexedContentCount({List<AccessLevel>? accessLevels}) {
    if (accessLevels != null && accessLevels.isEmpty) return 0;
    final sql = StringBuffer('''
      SELECT COUNT(*)
        FROM archive_content_index i
        JOIN content_objects c ON c.id = i.content_id
       WHERE c.organization_id = ? AND i.status = ?
    ''');
    final parameters = <Object?>[
      _organizationId,
      ContentIndexStatus.indexed.name,
    ];
    if (accessLevels != null) {
      sql.write(
          ' AND c.access_level IN (${accessLevels.map((_) => '?').join(',')})');
      parameters.addAll(accessLevels.map((level) => level.name));
    }
    final rows = _database.select(sql.toString(), parameters);
    return rows.single.values.single as int;
  }

  void insertBitstream(Bitstream bitstream) {
    _database.execute(
      'INSERT INTO bitstreams(id, organization_id, sha256, size, object_key) VALUES(?, ?, ?, ?, ?) ON CONFLICT(organization_id, sha256) DO NOTHING',
      [
        bitstream.id,
        _organizationId,
        bitstream.sha256,
        bitstream.size,
        bitstream.objectKey
      ],
    );
  }

  List<Bitstream> allBitstreams() {
    return _database
        .select(
            'SELECT id, sha256, size, object_key FROM bitstreams WHERE organization_id = ? ORDER BY id',
            [_organizationId])
        .map(_bitstream)
        .toList();
  }

  Bitstream bitstreamById(String id) {
    final rows = _database.select(
      'SELECT b.id, b.sha256, b.size, b.object_key FROM bitstreams b JOIN content_objects c ON c.unit_id IS NOT NULL JOIN archival_units u ON c.unit_id = u.id WHERE b.organization_id = ? AND u.organization_id = ? AND b.id = ? LIMIT 1',
      [_organizationId, _organizationId, id],
    );
    if (rows.isEmpty) throw StateError('Bitstream not found');
    return _bitstream(rows.single);
  }

  List<Bitstream> bitstreamsForContent(String contentId) {
    return _database
        .select(
            '''SELECT b.id, b.sha256, b.size, b.object_key FROM bitstreams b
                   JOIN representations r ON r.bitstream_id = b.id
                   JOIN content_objects c ON r.content_id = c.id
                   JOIN archival_units u ON c.unit_id = u.id
                   WHERE b.organization_id = ? AND r.organization_id = ? AND c.organization_id = ? AND u.organization_id = ? AND r.content_id = ?''',
            [
              _organizationId,
              _organizationId,
              _organizationId,
              _organizationId,
              contentId
            ])
        .map(_bitstream)
        .toList();
  }

  void insertRepresentation(Representation representation) {
    _database.execute(
      'INSERT INTO representations(id, organization_id, content_id, role, bitstream_id, format, created_at, source_sha256, tool, validation_state, details_json) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      [
        representation.id,
        _organizationId,
        representation.contentId,
        representation.role.name,
        representation.bitstreamId,
        representation.format,
        representation.createdAt.millisecondsSinceEpoch,
        representation.sourceSha256,
        representation.tool,
        representation.validationState.name,
        representation.detailsJson,
      ],
    );
  }

  List<Representation> representationsForContent(String contentId) {
    return _database
        .select(
            '''SELECT r.id, r.content_id, r.role, r.bitstream_id, r.format, r.created_at,
                          r.source_sha256, r.tool, r.validation_state, r.details_json
                   FROM representations r
                   JOIN content_objects c ON r.content_id = c.id JOIN archival_units u ON c.unit_id = u.id
                   WHERE r.organization_id = ? AND c.organization_id = ? AND u.organization_id = ? AND r.content_id = ?''',
            [_organizationId, _organizationId, _organizationId, contentId])
        .map(_representation)
        .toList();
  }

  List<Representation> representationsForUnits(List<String> unitIds) {
    if (unitIds.isEmpty) return const [];
    final placeholders = unitIds.map((_) => '?').join(',');
    return _database
        .select(
            '''SELECT r.id, r.content_id, r.role, r.bitstream_id, r.format, r.created_at,
                          r.source_sha256, r.tool, r.validation_state, r.details_json
                   FROM representations r
                   JOIN content_objects c ON r.content_id = c.id JOIN archival_units u ON c.unit_id = u.id
                   WHERE r.organization_id = ? AND c.organization_id = ? AND u.organization_id = ? AND c.unit_id IN ($placeholders)''',
            [_organizationId, _organizationId, _organizationId, ...unitIds])
        .map(_representation)
        .toList();
  }

  void insertPreservationReport(PreservationReport report) {
    _database.execute(
      'INSERT INTO preservation_reports(id, organization_id, kind, subject_id, title, status, details_json, created_at) VALUES(?, ?, ?, ?, ?, ?, ?, ?)',
      [
        report.id,
        _organizationId,
        report.kind,
        report.subjectId,
        report.title,
        report.status,
        report.detailsJson,
        report.createdAt.microsecondsSinceEpoch,
      ],
    );
  }

  List<PreservationReport> reportsForUnit(String unitId) {
    return _database
        .select(
            'SELECT id, kind, subject_id, title, status, details_json, created_at FROM preservation_reports WHERE organization_id = ? AND (subject_id = ? OR subject_id = (SELECT accession_id FROM archival_units WHERE organization_id = ? AND id = ?)) ORDER BY created_at DESC, id',
            [_organizationId, unitId, _organizationId, unitId])
        .map(_preservationReport)
        .toList();
  }

  void insertRepresentationEvent(RepresentationEvent event) {
    _database.execute(
      'INSERT INTO representation_events(id, organization_id, content_id, representation_id, action, details_json, created_at) VALUES(?, ?, ?, ?, ?, ?, ?)',
      [
        event.id,
        _organizationId,
        event.contentId,
        event.representationId,
        event.action,
        event.detailsJson,
        event.createdAt.microsecondsSinceEpoch,
      ],
    );
  }

  List<RepresentationEvent> eventsForUnit(String unitId) {
    return _database
        .select(
            '''SELECT e.id, e.content_id, e.representation_id, e.action, e.details_json, e.created_at
                 FROM representation_events e
                 JOIN content_objects c ON c.id = e.content_id
                WHERE e.organization_id = ? AND c.organization_id = ? AND c.unit_id = ?
                ORDER BY e.created_at, e.id''',
            [_organizationId, _organizationId, unitId])
        .map(_representationEvent)
        .toList();
  }

  void insertReplica(ArchiveReplica replica) {
    _database.execute(
      'INSERT INTO replicas(id, organization_id, name, root_path, enabled, created_at) VALUES(?, ?, ?, ?, ?, ?)',
      [
        replica.id,
        _organizationId,
        replica.name,
        replica.rootPath,
        replica.enabled ? 1 : 0,
        replica.createdAt.microsecondsSinceEpoch,
      ],
    );
  }

  List<ArchiveReplica> replicas() {
    return _database
        .select(
            'SELECT id, name, root_path, enabled, created_at FROM replicas WHERE organization_id = ? ORDER BY name, id',
            [_organizationId])
        .map(_replica)
        .toList();
  }

  void setReplicaEnabled(String id, bool enabled) {
    _database.execute(
      'UPDATE replicas SET enabled = ? WHERE organization_id = ? AND id = ?',
      [enabled ? 1 : 0, _organizationId, id],
    );
  }

  void deleteReplica(String id) {
    _database.execute(
        'DELETE FROM replicas WHERE organization_id = ? AND id = ?',
        [_organizationId, id]);
  }

  ArchiveFixityRun createFixityRun(String id) {
    final startedAt = DateTime.now().toUtc();
    _database.execute(
      'INSERT INTO fixity_runs(id, organization_id, status, started_at, total, checked, damaged, repaired, failed) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?)',
      [
        id,
        _organizationId,
        ArchiveJobStatus.running.name,
        startedAt.microsecondsSinceEpoch,
        0,
        0,
        0,
        0,
        0,
      ],
    );
    return ArchiveFixityRun(
      id: id,
      status: ArchiveJobStatus.running,
      startedAt: startedAt,
      total: 0,
      checked: 0,
      damaged: 0,
      repaired: 0,
      failed: 0,
    );
  }

  ArchiveFixityRun? activeFixityRun() {
    final rows = _database.select(
        'SELECT id, status, started_at, total, checked, damaged, repaired, failed, finished_at, error FROM fixity_runs WHERE organization_id = ? AND status = ? ORDER BY started_at DESC, id DESC LIMIT 1',
        [_organizationId, ArchiveJobStatus.running.name]);
    return rows.isEmpty ? null : _fixityRun(rows.single);
  }

  ArchiveFixityRun? fixityRunById(String id) {
    final rows = _database.select(
        'SELECT id, status, started_at, total, checked, damaged, repaired, failed, finished_at, error FROM fixity_runs WHERE organization_id = ? AND id = ?',
        [_organizationId, id]);
    return rows.isEmpty ? null : _fixityRun(rows.single);
  }

  void updateFixityRun(ArchiveFixityRun run) {
    _database.execute(
      'UPDATE fixity_runs SET status = ?, started_at = ?, total = ?, checked = ?, damaged = ?, repaired = ?, failed = ?, finished_at = ?, error = ? WHERE organization_id = ? AND id = ?',
      [
        run.status.name,
        run.startedAt.microsecondsSinceEpoch,
        run.total,
        run.checked,
        run.damaged,
        run.repaired,
        run.failed,
        run.finishedAt?.microsecondsSinceEpoch,
        run.error,
        _organizationId,
        run.id,
      ],
    );
  }

  void insertFixityFinding(ArchiveFixityFinding finding) {
    _database.execute(
      'INSERT INTO fixity_findings(id, organization_id, run_id, bitstream_id, status, detail, checked_at) VALUES(?, ?, ?, ?, ?, ?, ?)',
      [
        finding.id,
        _organizationId,
        finding.runId,
        finding.bitstreamId,
        finding.status.name,
        finding.detail,
        finding.checkedAt.microsecondsSinceEpoch,
      ],
    );
  }

  List<ArchiveFixityFinding> fixityFindingsForRun(String runId) {
    return _database
        .select(
            'SELECT id, run_id, bitstream_id, status, detail, checked_at FROM fixity_findings WHERE organization_id = ? AND run_id = ? ORDER BY checked_at, id',
            [_organizationId, runId])
        .map(_fixityFinding)
        .toList();
  }

  ArchiveFixityRun? latestFixityRun() {
    final rows = _database.select(
        'SELECT id, status, started_at, total, checked, damaged, repaired, failed, finished_at, error FROM fixity_runs WHERE organization_id = ? ORDER BY started_at DESC, id DESC LIMIT 1',
        [_organizationId]);
    return rows.isEmpty ? null : _fixityRun(rows.single);
  }

  void insertMetadata(ArchiveMetadata metadata) {
    _database.execute(
      'INSERT INTO archive_metadata(id, organization_id, subject_type, subject_id, schema_version, key, value) VALUES(?, ?, ?, ?, ?, ?, ?) ON CONFLICT(organization_id, subject_type, subject_id, key) DO UPDATE SET schema_version = excluded.schema_version, value = excluded.value',
      [
        metadata.id,
        _organizationId,
        metadata.subjectType,
        metadata.subjectId,
        metadata.schemaVersion,
        metadata.key,
        metadata.value
      ],
    );
  }

  List<ArchiveMetadata> metadataFor(
      String organizationId, String subjectType, String subjectId) {
    return _database
        .select(
            'SELECT id, subject_type, subject_id, schema_version, key, value FROM archive_metadata WHERE organization_id = ? AND subject_type = ? AND subject_id = ? ORDER BY key',
            [organizationId, subjectType, subjectId])
        .map(_metadata)
        .toList();
  }

  void reindexUnit(ArchivalUnit unit) {
    _indexUnit(unit, metadataFor(_organizationId, 'unit', unit.id));
  }

  List<ArchivalUnit> searchUnits(String query, List<AccessLevel> accessLevels) {
    final normalized = query.trim();
    if (normalized.isEmpty || accessLevels.isEmpty) return const [];
    final accessPlaceholders = accessLevels.map((_) => '?').join(',');
    if (_ftsAvailable) {
      final match = normalized
          .split(RegExp(r'\s+'))
          .where((part) => part.isNotEmpty)
          .map((part) => '"${part.replaceAll('"', '""')}"*')
          .join(' AND ');
      try {
        return _database
            .select(
                '''SELECT u.id, u.repository_id, u.accession_id, u.parent_id, u.level, u.archive_number, u.title, u.description, u.access_level, u.created_at, u.disposed_at, u.disposition_id
                       FROM archival_units u JOIN archival_units_fts f ON f.unit_id = u.id
                       WHERE u.organization_id = ? AND u.disposed_at IS NULL AND u.access_level IN ($accessPlaceholders) AND archival_units_fts MATCH ?
                       ORDER BY rank, u.archive_number''',
                [
                  _organizationId,
                  ...accessLevels.map((level) => level.name),
                  match
                ])
            .map(_unit)
            .toList();
      } on SqliteException {
        return _searchLike(normalized, accessLevels);
      }
    }
    return _searchLike(normalized, accessLevels);
  }

  List<ArchivalUnit> _searchLike(String query, List<AccessLevel> accessLevels) {
    final placeholders = accessLevels.map((_) => '?').join(',');
    final pattern = '%${query.replaceAll('%', r'\%').replaceAll('_', r'\_')}%';
    return _database
        .select(
            '''SELECT u.id, u.repository_id, u.accession_id, u.parent_id, u.level, u.archive_number, u.title, u.description, u.access_level, u.created_at, u.disposed_at, u.disposition_id
                   FROM archival_units u WHERE u.organization_id = ? AND u.disposed_at IS NULL AND u.access_level IN ($placeholders)
                   AND (lower(u.title) LIKE lower(?) ESCAPE '\\' OR lower(u.description) LIKE lower(?) ESCAPE '\\' OR lower(u.archive_number) LIKE lower(?) ESCAPE '\\'
                     OR EXISTS(SELECT 1 FROM archive_metadata m WHERE m.organization_id = u.organization_id AND m.subject_type = 'unit' AND m.subject_id = u.id AND lower(m.value) LIKE lower(?) ESCAPE '\\'))
                   ORDER BY u.archive_number''',
            [
              _organizationId,
              ...accessLevels.map((level) => level.name),
              pattern,
              pattern,
              pattern,
              pattern
            ])
        .map(_unit)
        .toList();
  }

  String allocateArchiveNumber({
    required String repositoryId,
    required ArchivalLevel level,
    required String code,
    required String? parentNumber,
  }) {
    repositoryById(repositoryId);
    final counterKey =
        'archive-number:${level.name}:${parentNumber ?? ''}:$code';
    final rows = _database.select(
      'SELECT value FROM archive_counters WHERE organization_id = ? AND repository_id = ? AND counter_key = ?',
      [_organizationId, repositoryId, counterKey],
    );
    var sequence = rows.isEmpty ? 0 : rows.single.values.single as int;
    while (true) {
      sequence++;
      final suffix = sequence.toString().padLeft(6, '0');
      final candidate = switch (level) {
        ArchivalLevel.fonds => sequence == 1 ? code : '$code-$suffix',
        ArchivalLevel.series =>
          sequence == 1 ? '$parentNumber/$code' : '$parentNumber/$code-$suffix',
        ArchivalLevel.file || ArchivalLevel.item => '$parentNumber/$suffix',
      };
      final duplicate = _database.select(
        'SELECT 1 FROM archival_units WHERE organization_id = ? AND repository_id = ? AND archive_number = ?',
        [_organizationId, repositoryId, candidate],
      );
      if (duplicate.isEmpty) {
        _database.execute(
          'INSERT INTO archive_counters(organization_id, repository_id, counter_key, value) VALUES(?, ?, ?, ?) ON CONFLICT(organization_id, repository_id, counter_key) DO UPDATE SET value = excluded.value',
          [_organizationId, repositoryId, counterKey, sequence],
        );
        return candidate;
      }
    }
  }

  T transaction<T>(T Function() action) {
    if (!_database.autocommit) throw StateError('Nested archive transaction');
    _database.execute('BEGIN IMMEDIATE');
    try {
      final result = action();
      _database.execute('COMMIT');
      return result;
    } catch (_) {
      _database.execute('ROLLBACK');
      rethrow;
    }
  }

  void insertDipAccessRequest(DipAccessRequest request) {
    _database.execute('''
      INSERT INTO dip_access_requests(
        id, organization_id, unit_id, requested_by, reason, status, watermark,
        requested_expires_at, approved_by, approved_at, rejected_reason,
        created_at
      ) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    ''', [
      request.id,
      _organizationId,
      request.unitId,
      request.requestedBy,
      request.reason,
      request.status.name,
      request.watermark,
      request.requestedExpiresAt?.toUtc().microsecondsSinceEpoch,
      request.approvedBy,
      request.approvedAt?.toUtc().microsecondsSinceEpoch,
      request.rejectedReason,
      request.createdAt.toUtc().microsecondsSinceEpoch,
    ]);
  }

  DipAccessRequest? dipAccessRequestById(String id) {
    final rows = _database.select(
        '$_dipAccessRequestColumns WHERE organization_id = ? AND id = ?',
        [_organizationId, id]);
    return rows.isEmpty ? null : _dipAccessRequest(rows.single);
  }

  List<DipAccessRequest> dipAccessRequests({
    String? unitId,
    bool includeClosed = false,
  }) {
    final sql = StringBuffer(_dipAccessRequestColumns)
      ..write(' WHERE organization_id = ?');
    final parameters = <Object?>[_organizationId];
    if (unitId != null) {
      sql.write(' AND unit_id = ?');
      parameters.add(unitId);
    }
    if (!includeClosed) {
      sql.write(" AND status NOT IN ('rejected', 'expired', 'revoked')");
    }
    sql.write(' ORDER BY created_at DESC, id DESC');
    return _database
        .select(sql.toString(), parameters)
        .map(_dipAccessRequest)
        .toList(growable: false);
  }

  void updateDipAccessRequest(DipAccessRequest request) {
    _database.execute('''
      UPDATE dip_access_requests SET
        unit_id = ?, requested_by = ?, reason = ?, status = ?, watermark = ?,
        requested_expires_at = ?, approved_by = ?, approved_at = ?,
        rejected_reason = ?, created_at = ?
       WHERE organization_id = ? AND id = ?
    ''', [
      request.unitId,
      request.requestedBy,
      request.reason,
      request.status.name,
      request.watermark,
      request.requestedExpiresAt?.toUtc().microsecondsSinceEpoch,
      request.approvedBy,
      request.approvedAt?.toUtc().microsecondsSinceEpoch,
      request.rejectedReason,
      request.createdAt.toUtc().microsecondsSinceEpoch,
      _organizationId,
      request.id,
    ]);
    _requireUpdatedRow('DIP access request not found');
  }

  void insertInteroperabilityPackage(InteroperabilityPackage package) {
    _database.execute('''
      INSERT INTO interoperability_packages(
        id, organization_id, package_type, direction, root_path,
        manifest_sha256, status, details_json, created_at
      ) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?)
    ''', [
      package.id,
      _organizationId,
      package.packageType.name,
      package.direction.name,
      package.rootPath,
      package.manifestSha256,
      package.status.name,
      package.detailsJson,
      package.createdAt.toUtc().microsecondsSinceEpoch,
    ]);
  }

  InteroperabilityPackage? interoperabilityPackageById(String id) {
    final rows = _database.select(
        '$_interoperabilityPackageColumns WHERE organization_id = ? AND id = ?',
        [_organizationId, id]);
    return rows.isEmpty ? null : _interoperabilityPackage(rows.single);
  }

  List<InteroperabilityPackage> interoperabilityPackages({int limit = 100}) {
    if (limit <= 0) return const [];
    return _database
        .select(
            '$_interoperabilityPackageColumns'
            ' WHERE organization_id = ? ORDER BY created_at DESC, id DESC LIMIT ?',
            [_organizationId, limit])
        .map(_interoperabilityPackage)
        .toList(growable: false);
  }

  void updateInteroperabilityPackage(InteroperabilityPackage package) {
    _database.execute('''
      UPDATE interoperability_packages SET
        package_type = ?, direction = ?, root_path = ?, manifest_sha256 = ?,
        status = ?, details_json = ?, created_at = ?
       WHERE organization_id = ? AND id = ?
    ''', [
      package.packageType.name,
      package.direction.name,
      package.rootPath,
      package.manifestSha256,
      package.status.name,
      package.detailsJson,
      package.createdAt.toUtc().microsecondsSinceEpoch,
      _organizationId,
      package.id,
    ]);
    _requireUpdatedRow('Interoperability package not found');
  }

  void insertAuditExport(AuditExportRecord record) {
    _database.execute('''
      INSERT INTO audit_exports(
        id, organization_id, scope_type, scope_id, root_path, manifest_sha256,
        signature, event_count, chain_head, chain_length, created_at
      ) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    ''', [
      record.id,
      _organizationId,
      record.scopeType.name,
      record.scopeId,
      record.rootPath,
      record.manifestSha256,
      record.signature,
      record.eventCount,
      record.chainHead,
      record.chainLength,
      record.createdAt.toUtc().microsecondsSinceEpoch,
    ]);
  }

  List<AuditExportRecord> auditExports({int limit = 100}) {
    if (limit <= 0) return const [];
    return _database
        .select(
            '$_auditExportColumns WHERE organization_id = ?'
            ' ORDER BY created_at DESC, id DESC LIMIT ?',
            [_organizationId, limit])
        .map(_auditExport)
        .toList(growable: false);
  }

  AuditExportRecord? auditExportById(String id) {
    final rows = _database.select(
        '$_auditExportColumns WHERE organization_id = ? AND id = ?',
        [_organizationId, id]);
    return rows.isEmpty ? null : _auditExport(rows.single);
  }

  void insertAuditAnchor(AuditAnchorRecord record) {
    _database.execute('''
      INSERT INTO audit_anchors(
        id, organization_id, target_type, target_uri, chain_head, chain_length,
        anchored_at, receipt_json, receipt_sha256, signature, status
      ) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    ''', [
      record.id,
      _organizationId,
      record.targetType.name,
      record.targetUri,
      record.chainHead,
      record.chainLength,
      record.anchoredAt.toUtc().microsecondsSinceEpoch,
      record.receiptJson,
      record.receiptSha256,
      record.signature,
      record.status.name,
    ]);
  }

  List<AuditAnchorRecord> auditAnchors({int limit = 100}) {
    if (limit <= 0) return const [];
    return _database
        .select(
            '$_auditAnchorColumns WHERE organization_id = ?'
            ' ORDER BY anchored_at DESC, id DESC LIMIT ?',
            [_organizationId, limit])
        .map(_auditAnchor)
        .toList(growable: false);
  }

  AuditAnchorRecord? auditAnchorById(String id) {
    final rows = _database.select(
        '$_auditAnchorColumns WHERE organization_id = ? AND id = ?',
        [_organizationId, id]);
    return rows.isEmpty ? null : _auditAnchor(rows.single);
  }

  void updateAuditAnchor(AuditAnchorRecord record) {
    _database.execute('''
      UPDATE audit_anchors SET
        target_type = ?, target_uri = ?, chain_head = ?, chain_length = ?,
        anchored_at = ?, receipt_json = ?, receipt_sha256 = ?, signature = ?,
        status = ?
       WHERE organization_id = ? AND id = ?
    ''', [
      record.targetType.name,
      record.targetUri,
      record.chainHead,
      record.chainLength,
      record.anchoredAt.toUtc().microsecondsSinceEpoch,
      record.receiptJson,
      record.receiptSha256,
      record.signature,
      record.status.name,
      _organizationId,
      record.id,
    ]);
    _requireUpdatedRow('Audit anchor not found');
  }

  void insertComplianceReport(ComplianceReportRecord record) {
    _database.execute('''
      INSERT INTO compliance_reports(
        id, organization_id, root_path, report_sha256, signature, chain_head,
        created_at
      ) VALUES(?, ?, ?, ?, ?, ?, ?)
    ''', [
      record.id,
      _organizationId,
      record.rootPath,
      record.reportSha256,
      record.signature,
      record.chainHead,
      record.createdAt.toUtc().microsecondsSinceEpoch,
    ]);
  }

  List<ComplianceReportRecord> complianceReports({int limit = 100}) {
    if (limit <= 0) return const [];
    return _database
        .select(
            '$_complianceReportColumns WHERE organization_id = ?'
            ' ORDER BY created_at DESC, id DESC LIMIT ?',
            [_organizationId, limit])
        .map(_complianceReport)
        .toList(growable: false);
  }

  ComplianceReportRecord? complianceReportById(String id) {
    final rows = _database.select(
        '$_complianceReportColumns WHERE organization_id = ? AND id = ?',
        [_organizationId, id]);
    return rows.isEmpty ? null : _complianceReport(rows.single);
  }

  void insertPackage(ArchivePackage package,
      {String? unitId, DateTime? expiresAt, String? watermark}) {
    _database.execute(
      'INSERT INTO archive_packages(id, organization_id, accession_id, unit_id, type, root_path, manifest_path, status, created_at, expires_at, watermark, access_request_id, revoked_at) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      [
        package.id,
        _organizationId,
        package.accessionId,
        unitId,
        package.type.name,
        package.rootPath,
        package.manifestPath,
        package.status.name,
        package.createdAt.millisecondsSinceEpoch,
        expiresAt?.millisecondsSinceEpoch,
        watermark,
        package.accessRequestId,
        package.revokedAt?.toUtc().microsecondsSinceEpoch,
      ],
    );
  }

  ArchivePackage packageById(String id) {
    final rows = _database.select(
      'SELECT id, accession_id, type, root_path, manifest_path, status, created_at, access_request_id, revoked_at FROM archive_packages WHERE organization_id = ? AND id = ?',
      [_organizationId, id],
    );
    if (rows.isEmpty) throw StateError('Archive package not found');
    return _package(rows.single);
  }

  List<ArchivePackage> packagesForAccession(String accessionId) {
    return _database
        .select(
            'SELECT id, accession_id, type, root_path, manifest_path, status, created_at, access_request_id, revoked_at FROM archive_packages WHERE organization_id = ? AND accession_id = ? ORDER BY created_at, id',
            [_organizationId, accessionId])
        .map(_package)
        .toList();
  }

  List<ArchivePackage> packagesForUnit(String unitId) {
    final unit = unitById(unitId, includeDisposed: true);
    return _database
        .select(
            '''SELECT p.id, p.accession_id, p.type, p.root_path, p.manifest_path, p.status, p.created_at, p.access_request_id, p.revoked_at FROM archive_packages p
                   LEFT JOIN archival_units u ON p.unit_id = u.id
                   WHERE p.organization_id = ? AND (u.organization_id = ? OR p.unit_id IS NULL) AND (p.unit_id = ? OR p.accession_id = ?) ORDER BY p.created_at, p.id''',
            [_organizationId, _organizationId, unitId, unit.accessionId])
        .map(_package)
        .toList();
  }

  void updatePackageStatus(String id, ArchiveJobStatus status) {
    _database.execute(
        'UPDATE archive_packages SET status = ? WHERE organization_id = ? AND id = ?',
        [status.name, _organizationId, id]);
  }

  void insertValidationReport(ValidationReport report) {
    _database.execute(
      'INSERT INTO validation_reports(id, organization_id, package_id, valid, file_count, total_bytes, errors_json, created_at) VALUES(?, ?, ?, ?, ?, ?, ?, ?)',
      [
        report.id,
        _organizationId,
        report.packageId,
        report.valid ? 1 : 0,
        report.fileCount,
        report.totalBytes,
        canonicalJson(report.errors),
        report.createdAt.millisecondsSinceEpoch
      ],
    );
  }

  AuditEvent appendAudit({
    required String actor,
    required String action,
    required String subjectType,
    required String subjectId,
    Map<String, Object?> payload = const {},
  }) {
    final last = _database.select(
        'SELECT sequence, event_hash FROM audit_events WHERE organization_id = ? ORDER BY sequence DESC LIMIT 1',
        [_organizationId]);
    final sequence = last.isEmpty ? 1 : (last.single.values.first as int) + 1;
    final previousHash = last.isEmpty
        ? List<String>.filled(64, '0').join()
        : last.single.values.last.toString();
    final createdAt = DateTime.now().toUtc();
    final id = newArchiveId('audit');
    final payloadJson = canonicalJson(payload);
    final material = canonicalJson({
      'id': id,
      'sequence': sequence,
      'actor': actor,
      'action': action,
      'subjectType': subjectType,
      'subjectId': subjectId,
      'payloadJson': payloadJson,
      'previousHash': previousHash,
      'createdAt': createdAt.toIso8601String(),
    });
    final eventHash = sha256.convert(utf8.encode(material)).toString();
    _database.execute(
      'INSERT INTO audit_events(id, organization_id, sequence, actor, action, subject_type, subject_id, payload_json, previous_hash, event_hash, created_at) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      [
        id,
        _organizationId,
        sequence,
        actor,
        action,
        subjectType,
        subjectId,
        payloadJson,
        previousHash,
        eventHash,
        createdAt.microsecondsSinceEpoch
      ],
    );
    _database.execute(
      'INSERT INTO settings(organization_id, key, value) VALUES(?, ?, ?) ON CONFLICT(organization_id, key) DO UPDATE SET value = excluded.value',
      [_organizationId, 'audit.chainLength', '$sequence'],
    );
    _database.execute(
      'INSERT INTO settings(organization_id, key, value) VALUES(?, ?, ?) ON CONFLICT(organization_id, key) DO UPDATE SET value = excluded.value',
      [_organizationId, 'audit.chainHead', eventHash],
    );
    return AuditEvent(
        id: id,
        sequence: sequence,
        actor: actor,
        action: action,
        subjectType: subjectType,
        subjectId: subjectId,
        payloadJson: payloadJson,
        previousHash: previousHash,
        eventHash: eventHash,
        createdAt: createdAt);
  }

  List<AuditEvent> auditFor(String subjectId) {
    return _database
        .select(
            'SELECT id, sequence, actor, action, subject_type, subject_id, payload_json, previous_hash, event_hash, created_at FROM audit_events WHERE organization_id = ? AND subject_id = ? ORDER BY sequence',
            [_organizationId, subjectId])
        .map(_audit)
        .toList();
  }

  List<AuditEvent> auditAll() {
    return _database
        .select(
            'SELECT id, sequence, actor, action, subject_type, subject_id, payload_json, previous_hash, event_hash, created_at FROM audit_events WHERE organization_id = ? ORDER BY sequence',
            [_organizationId])
        .map(_audit)
        .toList();
  }

  static bool verifyAuditChainFile(File file) {
    Database? database;
    try {
      database = sqlite3.open(p.absolute(file.path), mode: OpenMode.readOnly);
      final organization =
          database.select('SELECT id FROM organizations LIMIT 1');
      if (organization.isEmpty) {
        return database.select('SELECT 1 FROM audit_events LIMIT 1').isEmpty;
      }
      return _verifyAuditChain(
          database, organization.single.values.single.toString());
    } on SqliteException {
      return false;
    } on FileSystemException {
      return false;
    } finally {
      database?.dispose();
    }
  }

  bool verifyAuditChain() => _verifyAuditChain(_database, _organizationId);

  static bool _verifyAuditChain(Database database, String organizationId) {
    final events = database
        .select(
            'SELECT id, sequence, actor, action, subject_type, subject_id, payload_json, previous_hash, event_hash, created_at FROM audit_events WHERE organization_id = ? ORDER BY sequence',
            [organizationId])
        .map(_audit)
        .toList();
    final headRows = database.select(
        'SELECT value FROM settings WHERE organization_id = ? AND key = ?',
        [organizationId, 'audit.chainHead']);
    final lengthRows = database.select(
        'SELECT value FROM settings WHERE organization_id = ? AND key = ?',
        [organizationId, 'audit.chainLength']);
    if (headRows.isEmpty || lengthRows.isEmpty) return events.isEmpty;
    if (lengthRows.single.values.single.toString() != '${events.length}') {
      return false;
    }
    if (events.isNotEmpty &&
        headRows.single.values.single != events.last.eventHash) {
      return false;
    }
    String previous = List<String>.filled(64, '0').join();
    for (var index = 0; index < events.length; index++) {
      final event = events[index];
      if (event.sequence != index + 1 || event.previousHash != previous) {
        return false;
      }
      final material = canonicalJson({
        'id': event.id,
        'sequence': event.sequence,
        'actor': event.actor,
        'action': event.action,
        'subjectType': event.subjectType,
        'subjectId': event.subjectId,
        'payloadJson': event.payloadJson,
        'previousHash': event.previousHash,
        'createdAt': event.createdAt.toIso8601String(),
      });
      if (sha256.convert(utf8.encode(material)).toString() != event.eventHash) {
        return false;
      }
      previous = event.eventHash;
    }
    return true;
  }

  static DateTime _governanceDateTime(Object value) =>
      DateTime.fromMicrosecondsSinceEpoch(value as int, isUtc: true);

  static DateTime? _nullableGovernanceDateTime(Object? value) => value == null
      ? null
      : DateTime.fromMicrosecondsSinceEpoch(value as int, isUtc: true);

  ArchiveOperator _operator(Row row) => ArchiveOperator(
        id: row['id'] as String,
        name: row['name'] as String,
        role: ArchiveRole.values.byName(row['role'] as String),
        active: (row['active'] as int) == 1,
        createdAt: _governanceDateTime(row['created_at']!),
      );

  RetentionPolicy _retentionPolicy(Row row) => RetentionPolicy(
        id: row['id'] as String,
        code: row['code'] as String,
        name: row['name'] as String,
        trigger: RetentionTrigger.values.byName(row['trigger'] as String),
        years: row['years'] as int,
        permanent: (row['permanent'] as int) == 1,
        createdAt: _governanceDateTime(row['created_at']!),
      );

  RetentionAssignment _retentionAssignment(Row row) => RetentionAssignment(
        unitId: row['unit_id'] as String,
        policyId: row['policy_id'] as String,
        triggerDate: _nullableGovernanceDateTime(row['trigger_date']),
        dueAt: _nullableGovernanceDateTime(row['due_at']),
        status: RetentionStatus.values.byName(row['status'] as String),
        assignedBy: row['assigned_by'] as String,
        assignedAt: _governanceDateTime(row['assigned_at']!),
      );

  RetentionEvent _retentionEvent(Row row) => RetentionEvent(
        id: row['id'] as String,
        unitId: row['unit_id'] as String,
        eventType: row['event_type'] as String,
        occurredAt: _governanceDateTime(row['occurred_at']!),
        actor: row['actor'] as String,
        detailsJson: row['details_json'] as String,
      );

  LegalHold _legalHold(Row row) => LegalHold(
        id: row['id'] as String,
        unitId: row['unit_id'] as String,
        reason: row['reason'] as String,
        createdBy: row['created_by'] as String,
        createdAt: _governanceDateTime(row['created_at']!),
        releasedBy: row['released_by'] as String?,
        releasedAt: _nullableGovernanceDateTime(row['released_at']),
        releaseReason: row['release_reason'] as String?,
      );

  static const _physicalDispositionColumns = '''
    SELECT id, unit_id, reason, recovery_days, policy_snapshot_json, due_at,
           scope_fingerprint, restore_access, requested_by, requested_at, status,
           approval1_by, approval1_at, approval2_by, approval2_at,
           recovery_path, recovery_sha256, recovery_key_target, evidence_path,
           evidence_sha256, purge_after, content_purged, executed_by,
           executed_at, error, created_at, updated_at
      FROM physical_dispositions
  ''';

  PhysicalDispositionRecord _physicalDisposition(Row row) =>
      PhysicalDispositionRecord(
        id: row['id'] as String,
        unitId: row['unit_id'] as String,
        reason: row['reason'] as String,
        recoveryDays: row['recovery_days'] as int,
        policySnapshotJson: row['policy_snapshot_json'] as String,
        dueAt: _governanceDateTime(row['due_at']!),
        scopeFingerprint: row['scope_fingerprint'] as String,
        restoreAccess: (row['restore_access'] as int) == 1,
        requestedBy: row['requested_by'] as String,
        requestedAt: _governanceDateTime(row['requested_at']!),
        status:
            PhysicalDispositionStatus.values.byName(row['status'] as String),
        createdAt: _governanceDateTime(row['created_at']!),
        updatedAt: _governanceDateTime(row['updated_at']!),
        approval1By: row['approval1_by'] as String?,
        approval1At: _nullableGovernanceDateTime(row['approval1_at']),
        approval2By: row['approval2_by'] as String?,
        approval2At: _nullableGovernanceDateTime(row['approval2_at']),
        recoveryPath: row['recovery_path'] as String?,
        recoverySha256: row['recovery_sha256'] as String?,
        recoveryKeyTarget: row['recovery_key_target'] as String?,
        evidencePath: row['evidence_path'] as String?,
        evidenceSha256: row['evidence_sha256'] as String?,
        purgeAfter: _nullableGovernanceDateTime(row['purge_after']),
        contentPurged: (row['content_purged'] as int) == 1,
        executedBy: row['executed_by'] as String?,
        executedAt: _nullableGovernanceDateTime(row['executed_at']),
        error: row['error'] as String,
      );

  DispositionRequest _dispositionRequest(Row row) => DispositionRequest(
        id: row['id'] as String,
        unitId: row['unit_id'] as String,
        policySnapshotJson: row['policy_snapshot_json'] as String,
        dueAt: _governanceDateTime(row['due_at']!),
        requestedBy: row['requested_by'] as String,
        requestedAt: _governanceDateTime(row['requested_at']!),
        status: DispositionStatus.values.byName(row['status'] as String),
        approval1By: row['approval1_by'] as String?,
        approval1At: _nullableGovernanceDateTime(row['approval1_at']),
        approval2By: row['approval2_by'] as String?,
        approval2At: _nullableGovernanceDateTime(row['approval2_at']),
        executedBy: row['executed_by'] as String?,
        executedAt: _nullableGovernanceDateTime(row['executed_at']),
        certificatePath: row['certificate_path'] as String?,
        certificateSha256: row['certificate_sha256'] as String?,
        snapshotPath: row['snapshot_path'] as String?,
      );

  Organization _organization(Row row) =>
      Organization(id: row['id'] as String, name: row['name'] as String);

  Repository _repository(Row row) => Repository(
        id: row['id'] as String,
        organizationId: row['organization_id'] as String,
        code: row['code'] as String,
        name: row['name'] as String,
      );

  Accession _accession(Row row) => Accession(
        id: row['id'] as String,
        repositoryId: row['repository_id'] as String,
        title: row['title'] as String,
        source: row['source'] as String,
        status: AccessionStatus.values.byName(row['status'] as String),
        createdAt: DateTime.fromMillisecondsSinceEpoch(row['created_at'] as int,
            isUtc: true),
        createdBy: row['created_by'] as String,
      );

  ArchivalUnit _unit(Row row) => ArchivalUnit(
        id: row['id'] as String,
        repositoryId: row['repository_id'] as String,
        accessionId: row['accession_id'] as String,
        parentId: row['parent_id'] as String?,
        level: ArchivalLevel.values.byName(row['level'] as String),
        archiveNumber: row['archive_number'] as String,
        title: row['title'] as String,
        description: row['description'] as String,
        accessLevel: AccessLevel.values.byName(row['access_level'] as String),
        createdAt: DateTime.fromMillisecondsSinceEpoch(row['created_at'] as int,
            isUtc: true),
        disposedAt: row['disposed_at'] == null
            ? null
            : DateTime.fromMicrosecondsSinceEpoch(
                row['disposed_at'] as int,
                isUtc: true,
              ),
        dispositionId: row['disposition_id'] as String?,
      );

  ContentIndexEntry _contentIndexEntry(Row row) => ContentIndexEntry(
        contentId: row['content_id'] as String,
        text: row['text'] as String,
        sourceSha256: row['source_sha256'] as String,
        extractor: row['extractor'] as String,
        status: ContentIndexStatus.values.byName(row['status'] as String),
        updatedAt: DateTime.fromMicrosecondsSinceEpoch(row['updated_at'] as int,
            isUtc: true),
      );

  Map<String, Object?> _contentSearchResult(Row row) => {
        'content_id': row['content_id'],
        'unit_id': row['unit_id'],
        'name': row['name'],
        'mime': row['mime'],
        'size': row['size'],
        'sha256': row['sha256'],
        'access_level': row['access_level'],
        'text': row['text'],
        'source_sha256': row['source_sha256'],
        'extractor': row['extractor'],
        'status': row['status'],
        'updated_at': row['updated_at'],
        'snippet': row['snippet'],
      };

  static const _dipAccessRequestColumns = '''
    SELECT id, unit_id, requested_by, reason, status, watermark,
           requested_expires_at, approved_by, approved_at, rejected_reason,
           created_at
      FROM dip_access_requests
  ''';

  DipAccessRequest _dipAccessRequest(Row row) => DipAccessRequest(
        id: row['id'] as String,
        unitId: row['unit_id'] as String,
        requestedBy: row['requested_by'] as String,
        reason: row['reason'] as String,
        status: DipAccessStatus.values.byName(row['status'] as String),
        watermark: row['watermark'] as String?,
        requestedExpiresAt:
            _nullableGovernanceDateTime(row['requested_expires_at']),
        approvedBy: row['approved_by'] as String?,
        approvedAt: _nullableGovernanceDateTime(row['approved_at']),
        rejectedReason: row['rejected_reason'] as String?,
        createdAt: _governanceDateTime(row['created_at']!),
      );

  static const _interoperabilityPackageColumns = '''
    SELECT id, package_type, direction, root_path, manifest_sha256, status,
           details_json, created_at
      FROM interoperability_packages
  ''';

  InteroperabilityPackage _interoperabilityPackage(Row row) =>
      InteroperabilityPackage(
        id: row['id'] as String,
        packageType:
            StandardPackageType.values.byName(row['package_type'] as String),
        direction:
            StandardPackageDirection.values.byName(row['direction'] as String),
        rootPath: row['root_path'] as String,
        manifestSha256: row['manifest_sha256'] as String,
        status: StandardPackageStatus.values.byName(row['status'] as String),
        detailsJson: row['details_json'] as String,
        createdAt: _governanceDateTime(row['created_at']!),
      );

  static const _auditExportColumns = '''
    SELECT id, scope_type, scope_id, root_path, manifest_sha256, signature,
           event_count, chain_head, chain_length, created_at
      FROM audit_exports
  ''';

  AuditExportRecord _auditExport(Row row) => AuditExportRecord(
        id: row['id'] as String,
        scopeType: AuditExportScope.values.byName(row['scope_type'] as String),
        scopeId: row['scope_id'] as String,
        rootPath: row['root_path'] as String,
        manifestSha256: row['manifest_sha256'] as String,
        signature: row['signature'] as String,
        eventCount: row['event_count'] as int,
        chainHead: row['chain_head'] as String,
        chainLength: row['chain_length'] as int,
        createdAt: _governanceDateTime(row['created_at']!),
      );

  static const _auditAnchorColumns = '''
    SELECT id, target_type, target_uri, chain_head, chain_length, anchored_at,
           receipt_json, receipt_sha256, signature, status
      FROM audit_anchors
  ''';

  AuditAnchorRecord _auditAnchor(Row row) => AuditAnchorRecord(
        id: row['id'] as String,
        targetType: AuditAnchorType.values.byName(row['target_type'] as String),
        targetUri: row['target_uri'] as String,
        chainHead: row['chain_head'] as String,
        chainLength: row['chain_length'] as int,
        anchoredAt: _governanceDateTime(row['anchored_at']!),
        receiptJson: row['receipt_json'] as String,
        receiptSha256: row['receipt_sha256'] as String,
        signature: row['signature'] as String,
        status: AuditRecordStatus.values.byName(row['status'] as String),
      );

  static const _complianceReportColumns = '''
    SELECT id, root_path, report_sha256, signature, chain_head, created_at
      FROM compliance_reports
  ''';

  ComplianceReportRecord _complianceReport(Row row) => ComplianceReportRecord(
        id: row['id'] as String,
        rootPath: row['root_path'] as String,
        reportSha256: row['report_sha256'] as String,
        signature: row['signature'] as String,
        chainHead: row['chain_head'] as String,
        createdAt: _governanceDateTime(row['created_at']!),
      );

  static String _classificationSuggestionColumns(String alias) => '''
    $alias.id, $alias.intake_id, $alias.unit_id, $alias.suggested_title,
    $alias.suggested_category, $alias.suggested_keywords_json,
    $alias.suggested_access_level, $alias.confidence, $alias.reasons_json,
    $alias.evidence_json, $alias.unit_fingerprint, $alias.status,
    $alias.correction_json, $alias.reviewed_by, $alias.reviewed_at,
    $alias.created_at
  ''';

  ContentIntakeRecord _contentIntake(Row row) => ContentIntakeRecord(
        id: row['id'] as String,
        sourceType:
            ContentSourceType.values.byName(row['source_type'] as String),
        sourceRef: row['source_ref'] as String,
        title: row['title'] as String,
        status: ContentIntakeStatus.values.byName(row['status'] as String),
        proofJson: row['proof_json'] as String,
        proofSha256: row['proof_sha256'] as String,
        unitIdsJson: row['unit_ids_json'] as String,
        objectIdsJson: row['object_ids_json'] as String,
        error: row['error'] as String,
        createdAt: _governanceDateTime(row['created_at']!),
        createdBy: row['created_by'] as String,
      );

  ClassificationSuggestion _classificationSuggestion(Row row) =>
      ClassificationSuggestion(
        id: row['id'] as String,
        intakeId: row['intake_id'] as String?,
        unitId: row['unit_id'] as String,
        suggestedTitle: row['suggested_title'] as String,
        suggestedCategory: row['suggested_category'] as String,
        suggestedKeywords:
            (jsonDecode(row['suggested_keywords_json'] as String) as List)
                .cast<String>(),
        suggestedAccessLevel:
            AccessLevel.values.byName(row['suggested_access_level'] as String),
        confidence: (row['confidence'] as num).toDouble(),
        reasonsJson: row['reasons_json'] as String,
        evidenceJson: row['evidence_json'] as String,
        unitFingerprint: row['unit_fingerprint'] as String,
        status: ClassificationSuggestionStatus.values
            .byName(row['status'] as String),
        correctionJson: row['correction_json'] as String,
        reviewedBy: row['reviewed_by'] as String?,
        reviewedAt: row['reviewed_at'] == null
            ? null
            : _governanceDateTime(row['reviewed_at']!),
        createdAt: _governanceDateTime(row['created_at']!),
      );

  ContentObject _content(Row row) => ContentObject(
        id: row['id'] as String,
        unitId: row['unit_id'] as String,
        name: row['name'] as String,
        mime: row['mime'] as String,
        size: row['size'] as int,
        sha256: row['sha256'] as String,
        createdAt: DateTime.fromMillisecondsSinceEpoch(row['created_at'] as int,
            isUtc: true),
        accessLevel: AccessLevel.values.byName(row['access_level'] as String),
        assessment: _assessment(row['assessment_json'] as String?),
      );

  static ArchiveFileAssessment? _assessment(String? encoded) {
    if (encoded == null) return null;
    final decoded = jsonDecode(encoded);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('Invalid archive file assessment');
    }
    return ArchiveFileAssessment.fromJson(decoded);
  }

  Representation _representation(Row row) => Representation(
        id: row['id'] as String,
        contentId: row['content_id'] as String,
        role: RepresentationRole.values.byName(row['role'] as String),
        bitstreamId: row['bitstream_id'] as String,
        format: row['format'] as String,
        createdAt: DateTime.fromMillisecondsSinceEpoch(row['created_at'] as int,
            isUtc: true),
        sourceSha256: row['source_sha256'] as String?,
        tool: row['tool'] as String?,
        validationState: ArchiveValidationState.values
            .byName(row['validation_state'] as String),
        detailsJson: row['details_json'] as String,
      );

  PreservationReport _preservationReport(Row row) => PreservationReport(
        id: row['id'] as String,
        kind: row['kind'] as String,
        subjectId: row['subject_id'] as String,
        title: row['title'] as String,
        status: row['status'] as String,
        detailsJson: row['details_json'] as String,
        createdAt: DateTime.fromMicrosecondsSinceEpoch(row['created_at'] as int,
            isUtc: true),
      );

  RepresentationEvent _representationEvent(Row row) => RepresentationEvent(
        id: row['id'] as String,
        contentId: row['content_id'] as String,
        representationId: row['representation_id'] as String,
        action: row['action'] as String,
        detailsJson: row['details_json'] as String,
        createdAt: DateTime.fromMicrosecondsSinceEpoch(row['created_at'] as int,
            isUtc: true),
      );

  ArchiveReplica _replica(Row row) => ArchiveReplica(
        id: row['id'] as String,
        name: row['name'] as String,
        rootPath: row['root_path'] as String,
        enabled: (row['enabled'] as int) == 1,
        createdAt: DateTime.fromMicrosecondsSinceEpoch(row['created_at'] as int,
            isUtc: true),
      );

  ArchiveFixityRun _fixityRun(Row row) => ArchiveFixityRun(
        id: row['id'] as String,
        status: ArchiveJobStatus.values.byName(row['status'] as String),
        startedAt: DateTime.fromMicrosecondsSinceEpoch(row['started_at'] as int,
            isUtc: true),
        total: row['total'] as int,
        checked: row['checked'] as int,
        damaged: row['damaged'] as int,
        repaired: row['repaired'] as int,
        failed: row['failed'] as int,
        finishedAt: row['finished_at'] == null
            ? null
            : DateTime.fromMicrosecondsSinceEpoch(
                row['finished_at'] as int,
                isUtc: true,
              ),
        error: row['error'] as String?,
      );

  ArchiveFixityFinding _fixityFinding(Row row) => ArchiveFixityFinding(
        id: row['id'] as String,
        runId: row['run_id'] as String,
        bitstreamId: row['bitstream_id'] as String,
        status:
            ArchiveFixityFindingStatus.values.byName(row['status'] as String),
        detail: row['detail'] as String,
        checkedAt: DateTime.fromMicrosecondsSinceEpoch(row['checked_at'] as int,
            isUtc: true),
      );

  Bitstream _bitstream(Row row) => Bitstream(
        id: row['id'] as String,
        sha256: row['sha256'] as String,
        size: row['size'] as int,
        objectKey: row['object_key'] as String,
      );

  ArchiveMetadata _metadata(Row row) => ArchiveMetadata(
        id: row['id'] as String,
        subjectType: row['subject_type'] as String,
        subjectId: row['subject_id'] as String,
        schemaVersion: row['schema_version'] as String,
        key: row['key'] as String,
        value: row['value'] as String,
      );

  ArchivePackage _package(Row row) => ArchivePackage(
        id: row['id'] as String,
        accessionId: row['accession_id'] as String,
        type: ArchivePackageType.values.byName(row['type'] as String),
        rootPath: row['root_path'] as String,
        manifestPath: row['manifest_path'] as String,
        status: ArchiveJobStatus.values.byName(row['status'] as String),
        createdAt: DateTime.fromMillisecondsSinceEpoch(row['created_at'] as int,
            isUtc: true),
        accessRequestId: row['access_request_id'] as String?,
        revokedAt: _nullableGovernanceDateTime(row['revoked_at']),
      );

  static AuditEvent _audit(Row row) => AuditEvent(
        id: row['id'] as String,
        sequence: row['sequence'] as int,
        actor: row['actor'] as String,
        action: row['action'] as String,
        subjectType: row['subject_type'] as String,
        subjectId: row['subject_id'] as String,
        payloadJson: row['payload_json'] as String,
        previousHash: row['previous_hash'] as String,
        eventHash: row['event_hash'] as String,
        createdAt: DateTime.fromMicrosecondsSinceEpoch(row['created_at'] as int,
            isUtc: true),
      );
}
