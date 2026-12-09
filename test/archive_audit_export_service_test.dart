import 'dart:convert';
import 'dart:io';

import 'package:archive7/core/archive/archive_audit_export_service.dart';
import 'package:archive7/core/archive/archive_audit_key_store.dart';
import 'package:archive7/core/archive/archive_database.dart';
import 'package:archive7/core/archive/archive_models.dart';
import 'package:archive7/core/archive/archive_support.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory root;
  late ArchiveDatabase database;
  late _MemoryAuditSecrets secrets;
  late ArchiveAuditKeyStore keys;
  late ArchiveAuditExportService service;
  late Directory destination;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('a7-audit-export-');
    database = ArchiveDatabase(Directory(p.join(root.path, 'db')));
    await database.open();
    database.ensureOrganization('测试档案馆');
    secrets = _MemoryAuditSecrets();
    keys = ArchiveAuditKeyStore(
      Directory(p.join(root.path, 'keys')),
      secrets: secrets,
    );
    service = ArchiveAuditExportService(
      database: database,
      keyStore: keys,
      archiveRoot: Directory(p.join(root.path, 'db')),
    );
    destination = Directory(p.join(root.path, 'exports'));
    await destination.create();
  });

  tearDown(() async {
    await database.close();
    await root.delete(recursive: true);
  });

  test('exports a signed package and independently verifies it', () async {
    _events(database);
    final events = database.auditAll();
    final result = await service.exportAudit(
      events: events,
      scopeType: AuditExportScope.organization,
      scopeId: database.organization.id,
      destinationParent: destination,
      actor: '审计员',
      retentionProof: {'hold': 'active', 'dueAt': '2027-01-01T00:00:00Z'},
    );

    expect(p.basename(result.directory.path), startsWith('archive7-audit-'));
    expect(
      result.directory
          .listSync()
          .map((entity) => p.basename(entity.path))
          .toSet(),
      {
        'audit-events.json',
        'retention-proof.json',
        'manifest.json',
        'manifest.sig',
        'public-key.hex',
      },
    );
    final manifest = _json(result.directory, 'manifest.json');
    expect(manifest['schemaVersion'], 'archive7.audit-export/1');
    expect(manifest['organization'], {
      'id': database.organization.id,
      'name': '测试档案馆',
    });
    expect(manifest['scope'], {
      'type': 'organization',
      'id': database.organization.id,
    });
    expect(manifest['exportedBy'], '审计员');
    expect(manifest['eventCount'], 3);
    expect(manifest['chainLength'], 3);
    expect(manifest['chainHead'], events.last.eventHash);
    expect(manifest['chainValid'], isTrue);
    expect(
        manifest['eventsSha256'],
        sha256
            .convert(File(_file(result.directory, 'audit-events.json'))
                .readAsBytesSync())
            .toString());
    expect(manifest['keyId'], await keys.keyId());
    expect(_json(result.directory, 'retention-proof.json'), {
      'hold': 'active',
      'dueAt': '2027-01-01T00:00:00Z',
    });
    expect(manifest['publicKey'], await keys.publicKeyHex());
    expect(manifest, isNot(contains('signature')));

    final signed = Map<String, Object?>.from(manifest)..remove('signature');
    expect(
      await keys.verify(
        message: utf8.encode(canonicalJson(signed)),
        signature:
            (await File(_file(result.directory, 'manifest.sig')).readAsString())
                .trim(),
        publicKey: await keys.publicKeyHex(),
      ),
      isTrue,
    );
    final verification = await service.verifyAuditExport(result.directory);
    expect(verification.valid, isTrue);
    expect(verification.authenticated, isFalse);
    expect(verification.errors, isEmpty);
    final authenticated = await service.verifyAuditExport(
      result.directory,
      trustedPublicKey: result.publicKeyHex,
    );
    expect(authenticated.valid, isTrue);
    expect(authenticated.authenticated, isTrue);
    final wrongPin = await service.verifyAuditExport(
      result.directory,
      trustedPublicKey: List.filled(64, '0').join(),
    );
    expect(wrongPin.valid, isFalse);
    expect(wrongPin.errors,
        contains('Package public key does not match the trusted key'));
    expect(verification.eventsSha256, result.eventsSha256);
    expect(verification.chainHead, events.last.eventHash);
    expect(verification.chainLength, 3);
    expect(verification.eventCount, 3);
    expect(database.auditExportById(result.id)!.manifestSha256,
        result.manifestSha256);
    expect(database.auditExports().single.id, result.id);
  });

  test('detects tampered events, manifest, signature and truncated tails',
      () async {
    _events(database);
    final result = await _export(service, destination, database);
    final eventsFile = File(_file(result.directory, 'audit-events.json'));
    final originalEvents = await eventsFile.readAsString();

    final events = jsonDecode(originalEvents) as List;
    (events.first as Map)['actor'] = '攻击者';
    await eventsFile.writeAsString(jsonEncode(events));
    var verification = await service.verifyAuditExport(result.directory);
    expect(verification.valid, isFalse);
    expect(verification.errors.join('\n'), contains('Events file hash'));
    expect(verification.errors.join('\n'), contains('hash does not match'));
    await eventsFile.writeAsString(originalEvents);

    final proofFile = File(_file(result.directory, 'retention-proof.json'));
    final originalProof = await proofFile.readAsString();
    await proofFile.writeAsString('{"hold":"released"}');
    verification = await service.verifyAuditExport(result.directory);
    expect(verification.valid, isFalse);
    expect(verification.errors.join('\n'), contains('Retention proof hash'));
    await proofFile.writeAsString(originalProof);

    final manifestFile = File(_file(result.directory, 'manifest.json'));
    final originalManifest = await manifestFile.readAsString();
    final manifest = jsonDecode(originalManifest) as Map<String, dynamic>;
    manifest['exportedBy'] = '攻击者';
    await manifestFile.writeAsString(jsonEncode(manifest));
    verification = await service.verifyAuditExport(result.directory);
    expect(verification.valid, isFalse);
    expect(verification.errors,
        contains('Manifest signature verification failed'));
    await manifestFile.writeAsString(originalManifest);

    final signatureFile = File(_file(result.directory, 'manifest.sig'));
    final signature =
        base64.decode((await signatureFile.readAsString()).trim());
    signature[0] ^= 1;
    await signatureFile.writeAsString('${base64.encode(signature)}\n');
    verification = await service.verifyAuditExport(result.directory);
    expect(verification.valid, isFalse);
    expect(verification.errors,
        contains('Manifest signature verification failed'));
    expect(database.auditExports(), hasLength(1),
        reason: 'Verification must not insert export records');
    expect(
        (await service.verifyAuditExport(result.directory)).errors.join('\n'),
        contains('Manifest signature verification failed'));

    final fresh = await service.exportAudit(
      events: database.auditAll(),
      scopeType: AuditExportScope.organization,
      scopeId: database.organization.id,
      destinationParent: destination,
    );
    final freshEvents = File(_file(fresh.directory, 'audit-events.json'));
    final list = jsonDecode(await freshEvents.readAsString()) as List;
    list.removeLast();
    await freshEvents.writeAsString(jsonEncode(list));
    verification = await service.verifyAuditExport(fresh.directory);
    expect(verification.valid, isFalse);
    expect(verification.errors.join('\n'), contains('Events file hash'));
    expect(verification.errors.join('\n'), contains('Manifest chain head'));
    expect(verification.errors.join('\n'), contains('Manifest chain length'));
    expect(verification.errors.join('\n'), contains('Manifest event count'));
  });

  test('checks requested scope, count, length and head', () async {
    _events(database);
    final events = database.auditAll();
    final result = await _export(service, destination, database);
    final valid = await service.verifyAuditExport(
      result.directory,
      scopeType: AuditExportScope.organization,
      scopeId: database.organization.id,
      eventCount: events.length,
      chainLength: events.length,
      chainHead: events.last.eventHash,
    );
    expect(valid.valid, isTrue);
    for (final options in [
      (
        AuditExportScope.unit,
        database.organization.id,
        3,
        3,
        events.last.eventHash
      ),
      (
        AuditExportScope.organization,
        'wrong-scope',
        3,
        3,
        events.last.eventHash
      ),
      (
        AuditExportScope.organization,
        database.organization.id,
        2,
        3,
        events.last.eventHash
      ),
      (
        AuditExportScope.organization,
        database.organization.id,
        3,
        2,
        events.last.eventHash
      ),
      (
        AuditExportScope.organization,
        database.organization.id,
        3,
        3,
        List.filled(64, '0').join()
      ),
    ]) {
      final checked = await service.verifyAuditExport(
        result.directory,
        scopeType: options.$1,
        scopeId: options.$2,
        eventCount: options.$3,
        chainLength: options.$4,
        chainHead: options.$5,
      );
      expect(checked.valid, isFalse);
      expect(checked.errors, isNotEmpty);
    }
  });

  test('rejects traversal, symlinks, extra and missing package entries',
      () async {
    _events(database);
    final result = await _export(service, destination, database);
    final extra = File(p.join(result.directory.path, 'extra.txt'));
    await extra.writeAsString('extra');
    expect((await service.verifyAuditExport(result.directory)).errors,
        contains('Extra package entry: extra.txt'));
    await extra.delete();

    final manifestFile = File(_file(result.directory, 'manifest.json'));
    final manifestBytes = await manifestFile.readAsBytes();
    await manifestFile.delete();
    final outside = File(p.join(root.path, 'outside.json'));
    await outside.writeAsBytes(manifestBytes);
    await Link(manifestFile.path).create(outside.path);
    expect((await service.verifyAuditExport(result.directory)).errors,
        contains('Package entry is not a regular file: manifest.json'));
    await Link(manifestFile.path).delete();
    await manifestFile.writeAsBytes(manifestBytes);

    await File(_file(result.directory, 'manifest.sig')).delete();
    expect((await service.verifyAuditExport(result.directory)).errors,
        contains('Missing package entry: manifest.sig'));
    final nested = Directory(p.join(result.directory.path, 'nested'));
    await nested.create();
    expect(() => safeRelativePath('../outside'), throwsFormatException);
  });

  test('signs compliance reports and detects report or signature tampering',
      () async {
    _events(database);
    final events = database.auditAll();
    expect(database.verifyAuditChain(), isTrue,
        reason: 'Baseline verifies only after persisted timestamps are reread');
    final result = await service.generateComplianceReport(
      destinationParent: destination,
      actor: '合规专员',
      details: {
        'audit': {'checked': true, 'sample': '年度摘要'},
        'controls': {'retention': true},
      },
    );
    expect(
      result.directory
          .listSync()
          .map((entity) => p.basename(entity.path))
          .toSet(),
      {'compliance-report.json', 'compliance-report.sig', 'public-key.hex'},
    );
    final report = _json(result.directory, 'compliance-report.json');
    expect(report['schemaVersion'], 'archive7.compliance-report/1');
    expect(report['generatedBy'], '合规专员');
    expect(report['evidenceModel'],
        'live-observation-not-historical-reconstruction');
    expect(
        report['snapshotSha256'],
        sha256
            .convert(utf8.encode(canonicalJson(report['details'])))
            .toString());
    expect(report['keyId'], await keys.keyId());
    expect(report['publicKey'], await keys.publicKeyHex());
    expect(report['audit'], {'checked': true, 'sample': '年度摘要'});
    expect(report['auditSummary']['eventCount'], events.length);
    expect(report['auditSummary']['chainHead'], events.last.eventHash);
    expect(report['auditSummary']['chainValid'], isTrue);
    expect(report['disclaimer'], contains('not legal certification'));
    final hashMaterial = Map<String, Object?>.from(report)
      ..remove('reportSha256');
    expect(report['reportSha256'], result.reportSha256);
    expect(result.reportSha256,
        sha256.convert(utf8.encode(canonicalJson(hashMaterial))).toString());
    expect(
      await keys.verify(
        message: utf8.encode(canonicalJson(report)),
        signature: (await File(_file(result.directory, 'compliance-report.sig'))
                .readAsString())
            .trim(),
        publicKey: report['publicKey'] as String,
      ),
      isTrue,
    );
    expect(
        await service.verifyComplianceReport(
          result.directory,
          chainHead: events.last.eventHash,
          details: {
            'controls': {'retention': true},
            'audit': {'sample': '年度摘要', 'checked': true},
          },
        ),
        isTrue);
    expect(database.complianceReportById(result.id)!.reportSha256,
        result.reportSha256);
    expect(database.complianceReports(), hasLength(1));

    final reportFile = File(_file(result.directory, 'compliance-report.json'));
    final original = await reportFile.readAsString();
    final tampered = jsonDecode(original) as Map<String, dynamic>;
    tampered['audit'] = {'checked': false};
    await reportFile.writeAsString(jsonEncode(tampered));
    expect(await service.verifyComplianceReport(result.directory), isFalse);
    await reportFile.writeAsString(original);
    final wrongHash = jsonDecode(original) as Map<String, dynamic>;
    wrongHash['reportSha256'] = List.filled(64, '0').join();
    await reportFile.writeAsString(jsonEncode(wrongHash));
    expect(await service.verifyComplianceReport(result.directory), isFalse);
    await reportFile.writeAsString(original);

    final signatureFile =
        File(_file(result.directory, 'compliance-report.sig'));
    final signatureText = await signatureFile.readAsString();
    final signature = base64.decode(signatureText.trim());
    signature[0] ^= 1;
    await signatureFile.writeAsString(base64.encode(signature));
    expect(await service.verifyComplianceReport(result.directory), isFalse);
    await signatureFile.writeAsString(signatureText);
    expect(
        await service.verifyComplianceReport(
          result.directory,
          chainHead: List.filled(64, '0').join(),
        ),
        isFalse);
    expect(database.complianceReports(), hasLength(1));
    expect(
        await service.verifyComplianceReport(
          result.directory,
          trustedPublicKey: result.publicKeyHex,
        ),
        isTrue);
    expect(
        await service.verifyComplianceReport(
          result.directory,
          trustedPublicKey: List.filled(64, '0').join(),
        ),
        isFalse);
  });

  test('rejects export destinations that resolve inside the archive root',
      () async {
    _events(database);
    final linkedParent = Directory(p.join(root.path, 'linked-exports'));
    await Link(linkedParent.path).create(database.root.path);
    await expectLater(
      service.exportAudit(
        events: database.auditAll(),
        scopeType: AuditExportScope.organization,
        scopeId: database.organization.id,
        destinationParent: linkedParent,
      ),
      throwsA(isA<FileSystemException>()),
    );
    expect(database.auditExports(), isEmpty);
  });

  test('verification uses the embedded public key without private key material',
      () async {
    _events(database);
    final result = await _export(service, destination, database);
    final verification = await service.verifyAuditExport(result.directory);
    expect(verification.valid, isTrue);
    final external = ArchiveAuditKeyStore(
      Directory(p.join(root.path, 'external')),
      secrets: _MemoryAuditSecrets(),
    );
    final copied = Directory(p.join(root.path, 'copied'));
    await result.directory.rename(copied.path);
    if (await keys.root.exists()) {
      await keys.root.delete(recursive: true);
    }
    secrets.values.clear();
    expect((await service.verifyAuditExport(copied)).valid, isTrue);
    final manifest = _json(copied, 'manifest.json');
    expect(
      await external.verify(
        message: utf8.encode(canonicalJson(manifest)),
        signature:
            (await File(_file(copied, 'manifest.sig')).readAsString()).trim(),
        publicKey: manifest['publicKey'] as String,
      ),
      isTrue,
    );
  });
}

List<AuditEvent> _events(ArchiveDatabase database) => [
      database.appendAudit(
        actor: 'admin',
        action: 'archive.created',
        subjectType: 'organization',
        subjectId: database.organization.id,
      ),
      database.appendAudit(
        actor: 'archivist',
        action: 'unit.created',
        subjectType: 'unit',
        subjectId: 'unit-1',
        payload: {'title': '凭证'},
      ),
      database.appendAudit(
        actor: 'reviewer',
        action: 'unit.reviewed',
        subjectType: 'unit',
        subjectId: 'unit-1',
      ),
    ];

Future<AuditExportResult> _export(
  ArchiveAuditExportService service,
  Directory destination,
  ArchiveDatabase database,
) =>
    service.exportAudit(
      events: database.auditAll(),
      scopeType: AuditExportScope.organization,
      scopeId: database.organization.id,
      destinationParent: destination,
    );

String _file(Directory directory, String name) =>
    p.join(directory.path, safeRelativePath(name));

Map<String, dynamic> _json(Directory directory, String name) =>
    jsonDecode(File(_file(directory, name)).readAsStringSync())
        as Map<String, dynamic>;

class _MemoryAuditSecrets implements ArchiveAuditSecretStore {
  final Map<String, String> values = {};

  @override
  Future<String?> lookup(String target) async => values[target];

  @override
  Future<bool> save(String target, String secret, {String note = ''}) async {
    values[target] = secret;
    return true;
  }
}
