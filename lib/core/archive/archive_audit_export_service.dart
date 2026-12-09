import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../platform/private_path.dart';

import '../crypto/ed25519.dart';
import 'archive_audit_key_store.dart';
import 'archive_database.dart';
import 'archive_models.dart';
import 'archive_support.dart';

const _manifestSchemaVersion = 'archive7.audit-export/1';
const _reportSchemaVersion = 'archive7.compliance-report/1';
const _exportFiles = {
  'audit-events.json',
  'retention-proof.json',
  'manifest.json',
  'manifest.sig',
  'public-key.hex',
};
const _reportFiles = {
  'compliance-report.json',
  'compliance-report.sig',
  'public-key.hex',
};
const _reportDisclaimer =
    'Internal operational evidence only; not legal certification or an '
    'independent compliance attestation.';

/// Immutable result of writing and recording an audit package.
class AuditExportResult {
  const AuditExportResult({
    required this.id,
    required this.directory,
    required this.record,
    required this.manifestSha256,
    required this.eventsSha256,
    required this.publicKeyHex,
    required this.keyId,
  });

  final String id;
  final Directory directory;
  final AuditExportRecord record;
  final String manifestSha256;
  final String eventsSha256;
  final String publicKeyHex;
  final String keyId;
}

/// Immutable result of verifying a package against its embedded key.
class AuditVerificationResult {
  const AuditVerificationResult({
    required this.valid,
    required this.eventsSha256,
    required this.chainHead,
    required this.chainLength,
    required this.eventCount,
    required this.errors,
    required this.authenticated,
  });

  final bool valid;
  final bool authenticated;
  final String? eventsSha256;
  final String? chainHead;
  final int? chainLength;
  final int? eventCount;
  final List<String> errors;
}

/// Immutable result of writing and recording an internal compliance report.
class ComplianceReportResult {
  const ComplianceReportResult({
    required this.id,
    required this.directory,
    required this.record,
    required this.reportSha256,
    required this.publicKeyHex,
    required this.keyId,
  });

  final String id;
  final Directory directory;
  final ComplianceReportRecord record;
  final String reportSha256;
  final String publicKeyHex;
  final String keyId;
}

/// Exports, signs and independently verifies audit evidence. Verification always
/// proves internal consistency; authenticity additionally requires a public key
/// pinned outside the package. Private key material is never read.
class ArchiveAuditExportService {
  ArchiveAuditExportService({
    required ArchiveDatabase database,
    required ArchiveAuditKeyStore keyStore,
    required Directory archiveRoot,
  })  : _database = database,
        _keyStore = keyStore,
        _archiveRoot = archiveRoot.absolute;

  final ArchiveDatabase _database;
  final ArchiveAuditKeyStore _keyStore;
  final Directory _archiveRoot;

  static final _zeroHash = List<String>.filled(64, '0').join();

  String _keyIdFor(String publicKey) => 'a7-audit-'
      '${sha256.convert(utf8.encode(publicKey)).toString().substring(0, 24)}';

  Future<AuditExportResult> exportAudit({
    required List<AuditEvent> events,
    required AuditExportScope scopeType,
    required String scopeId,
    required Directory destinationParent,
    String actor = 'admin',
    Map<String, Object?>? retentionProof,
  }) async {
    final normalizedScope = scopeId.trim();
    if (normalizedScope.isEmpty) {
      throw ArgumentError.value(scopeId, 'scopeId', 'Scope is required');
    }
    if (!_database.isOpen) throw StateError('Archive database is not open');
    final chain = _validateChain(events);
    if (!chain.valid) {
      throw FormatException('Invalid audit chain: ${chain.errors.join('; ')}');
    }
    final now = DateTime.now().toUtc();
    final exportedAt = now.toIso8601String();
    final eventDocuments = [for (final event in events) _eventJson(event)];
    final eventBytes = utf8.encode(canonicalJson(eventDocuments));
    final eventsSha256 = sha256.convert(eventBytes).toString();
    final retentionBytes =
        utf8.encode(canonicalJson(retentionProof ?? const <String, Object?>{}));
    final retentionProofSha256 = sha256.convert(retentionBytes).toString();
    final publicKey = await _keyStore.publicKeyHex();
    final keyId = await _keyStore.keyId();
    final organization = _database.organization;
    final manifest = <String, Object?>{
      'schemaVersion': _manifestSchemaVersion,
      'organization': {'id': organization.id, 'name': organization.name},
      'scope': {'type': scopeType.name, 'id': normalizedScope},
      'exportedAt': exportedAt,
      'exportedBy': actor,
      'eventCount': events.length,
      'chainHead': chain.head,
      'chainLength': chain.length,
      'chainValid': chain.valid,
      'eventsSha256': eventsSha256,
      'retentionProofSha256': retentionProofSha256,
      'keyId': keyId,
      'publicKey': publicKey,
    };
    final signature =
        await _keyStore.sign(utf8.encode(canonicalJson(manifest)));
    final id = newArchiveId('audit-export');
    final directory = await _createBundle(
      destinationParent,
      'archive7-audit-${_timestamp(now)}-$id',
    );
    var recorded = false;
    try {
      await File(p.join(directory.path, 'audit-events.json'))
          .writeAsBytes(eventBytes, flush: true);
      await File(p.join(directory.path, 'retention-proof.json'))
          .writeAsBytes(retentionBytes, flush: true);
      await writeJsonAtomic(
          File(p.join(directory.path, 'manifest.json')), manifest);
      await _writeTextAtomic(
        File(p.join(directory.path, 'manifest.sig')),
        '$signature\n',
      );
      await _writeTextAtomic(
        File(p.join(directory.path, 'public-key.hex')),
        '$publicKey\n',
      );
      await syncDirectory(directory);
      final manifestSha256 =
          sha256.convert(utf8.encode(canonicalJson(manifest))).toString();
      _database.insertAuditExport(AuditExportRecord(
        id: id,
        scopeType: scopeType,
        scopeId: normalizedScope,
        rootPath: directory.absolute.path,
        manifestSha256: manifestSha256,
        signature: signature,
        eventCount: events.length,
        chainHead: chain.head,
        chainLength: chain.length,
        createdAt: now,
      ));
      recorded = true;
      return AuditExportResult(
        id: id,
        directory: directory,
        record: _database.auditExportById(id)!,
        manifestSha256: manifestSha256,
        eventsSha256: eventsSha256,
        publicKeyHex: publicKey,
        keyId: keyId,
      );
    } catch (_) {
      if (!recorded && await directory.exists()) {
        await directory.delete(recursive: true);
      }
      rethrow;
    }
  }

  Future<AuditVerificationResult> verifyAuditExport(
    Directory directory, {
    AuditExportScope? scopeType,
    String? scopeId,
    int? eventCount,
    int? chainLength,
    String? chainHead,
    String? trustedPublicKey,
  }) async {
    final errors = <String>[];
    String? packagePublicKey;
    final pinnedKey = trustedPublicKey?.trim().toLowerCase();
    if (trustedPublicKey != null &&
        (pinnedKey == null || !_isPublicKey(pinnedKey))) {
      errors.add('Trusted Ed25519 public key is invalid');
    }
    AuditVerificationResult result(
            String? eventsSha256, String? head, int? length, int? count) =>
        AuditVerificationResult(
          valid: errors.isEmpty,
          eventsSha256: eventsSha256,
          chainHead: head,
          chainLength: length,
          eventCount: count,
          authenticated: pinnedKey != null &&
              errors.isEmpty &&
              packagePublicKey == pinnedKey,
          errors: List.unmodifiable(errors),
        );

    final root = directory.absolute;
    if (!await root.exists()) {
      errors.add('Audit package directory is missing');
      return result(null, null, null, null);
    }
    if (await FileSystemEntity.type(root.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      errors.add('Audit package root is not a regular directory');
      return result(null, null, null, null);
    }
    final expectedScope = scopeId?.trim();
    if (scopeId != null && (expectedScope == null || expectedScope.isEmpty)) {
      errors.add('Expected scope ID is empty');
    }
    if (eventCount != null && eventCount < 0) {
      errors.add('Expected count is negative');
    }
    if (chainLength != null && chainLength < 0) {
      errors.add('Expected chain length is negative');
    }

    final Map<String, Object?>? manifest;
    final List<int> eventBytes;
    final List<int> retentionBytes;
    final String? publicKey;
    String? signature;
    try {
      final entities = <String, FileSystemEntity>{};
      await for (final entity
          in root.list(recursive: true, followLinks: false)) {
        final relative =
            safeRelativePath(p.relative(entity.path, from: root.path));
        entities[relative] = entity;
      }
      final extras =
          entities.keys.where((name) => !_exportFiles.contains(name));
      final missing = _exportFiles.where((name) => !entities.containsKey(name));
      errors.addAll(extras.map((name) => 'Extra package entry: $name'));
      errors.addAll(missing.map((name) => 'Missing package entry: $name'));
      for (final entry in entities.entries) {
        if (!_exportFiles.contains(entry.key)) continue;
        if (entry.value is! File) {
          errors.add('Package entry is not a regular file: ${entry.key}');
        }
      }
      if (errors.isNotEmpty) return result(null, null, null, null);
      eventBytes =
          await File(p.join(root.path, 'audit-events.json')).readAsBytes();
      retentionBytes =
          await File(p.join(root.path, 'retention-proof.json')).readAsBytes();
      manifest = await _readObject(
          File(p.join(root.path, 'manifest.json')), errors, 'manifest.json');
      final keyText =
          await File(p.join(root.path, 'public-key.hex')).readAsString();
      publicKey = keyText.trim();
      packagePublicKey = publicKey;
      if (!_isPublicKey(publicKey)) {
        errors.add('Invalid Ed25519 public key');
      }
      signature =
          (await File(p.join(root.path, 'manifest.sig')).readAsString()).trim();
      if (signature.isEmpty) errors.add('Manifest signature is empty');
    } on FormatException catch (error) {
      errors.add(error.message);
      return result(null, null, null, null);
    } on FileSystemException catch (error) {
      errors.add(error.message);
      return result(null, null, null, null);
    }
    if (manifest == null || errors.isNotEmpty) {
      return result(null, null, null, null);
    }

    final signedManifest = Map<String, Object?>.from(manifest)
      ..remove('signature');
    final signedBytes = utf8.encode(canonicalJson(signedManifest));
    if (!await _verifySignature(
      message: signedBytes,
      signature: signature,
      publicKey: publicKey,
    )) {
      errors.add('Manifest signature verification failed');
    }
    if (manifest['schemaVersion'] != _manifestSchemaVersion) {
      errors.add('Unsupported manifest schema version');
    }
    if (manifest['keyId'] != _keyIdFor(publicKey)) {
      errors.add('Manifest key ID does not match the public key');
    }
    if (manifest['publicKey'] != publicKey) {
      errors.add('Manifest public key does not match public-key.hex');
    }
    if (pinnedKey != null && publicKey != pinnedKey) {
      errors.add('Package public key does not match the trusted key');
    }

    final organizationJson = manifest['organization'];
    if (organizationJson is! Map ||
        organizationJson['id'] is! String ||
        organizationJson['name'] is! String ||
        (organizationJson['id'] as String).isEmpty ||
        (organizationJson['name'] as String).isEmpty) {
      errors.add('Manifest organization is invalid');
    }
    final scope = manifest['scope'];
    final actualScope = scope is Map ? scope['id'] : null;
    final actualScopeType = scope is Map ? scope['type'] : null;
    if (scopeType != null && actualScopeType != scopeType.name) {
      errors.add('Manifest scope type does not match');
    }
    if (expectedScope != null && actualScope != expectedScope) {
      errors.add('Manifest scope ID does not match');
    }

    final List<AuditEvent> events;
    try {
      final decoded =
          jsonDecode(utf8.decode(eventBytes, allowMalformed: false));
      if (decoded is! List) {
        throw const FormatException('Events must be a JSON list');
      }
      events = decoded.map((entry) {
        if (entry is! Map<String, dynamic>) {
          throw const FormatException('Audit event must be a JSON object');
        }
        return AuditEvent(
          id: _string(entry, 'id'),
          sequence: _integer(entry, 'sequence'),
          actor: _string(entry, 'actor'),
          action: _string(entry, 'action'),
          subjectType: _string(entry, 'subjectType'),
          subjectId: _string(entry, 'subjectId'),
          payloadJson: _string(entry, 'payloadJson'),
          previousHash: _string(entry, 'previousHash'),
          eventHash: _string(entry, 'eventHash'),
          createdAt: _dateTime(entry, 'createdAt'),
        );
      }).toList(growable: false);
    } on FormatException catch (error) {
      errors.add('Invalid events JSON: ${error.message}');
      return result(null, null, null, null);
    }

    final actualEventsHash = sha256.convert(eventBytes).toString();
    if (manifest['eventsSha256'] != actualEventsHash) {
      errors.add('Events file hash does not match the manifest');
    }
    if (manifest['retentionProofSha256'] !=
        sha256.convert(retentionBytes).toString()) {
      errors.add('Retention proof hash does not match the manifest');
    }
    final chain = _validateChain(events);
    errors.addAll(chain.errors.map((error) => 'Audit chain: $error'));
    if (manifest['chainValid'] != chain.valid) {
      errors.add('Manifest chain validity does not match recomputation');
    }
    if (manifest['chainLength'] != chain.length) {
      errors.add('Manifest chain length does not match');
    }
    if (manifest['chainHead'] != chain.head) {
      errors.add('Manifest chain head does not match');
    }
    if (manifest['eventCount'] != events.length) {
      errors.add('Manifest event count does not match');
    }
    if (eventCount != null && events.length != eventCount) {
      errors.add('Event count does not match the requested value');
    }
    if (chainLength != null && chain.length != chainLength) {
      errors.add('Chain length does not match the requested value');
    }
    if (chainHead != null && chain.head != chainHead) {
      errors.add('Chain head does not match the requested value');
    }
    final exportedAt =
        DateTime.tryParse(manifest['exportedAt']?.toString() ?? '');
    if (exportedAt == null || exportedAt.toUtc() != exportedAt) {
      errors.add('Manifest exportedAt must be a UTC ISO-8601 timestamp');
    }
    return result(actualEventsHash, chain.head, chain.length, events.length);
  }

  Future<ComplianceReportResult> generateComplianceReport({
    required Map<String, Object?> details,
    required Directory destinationParent,
    String actor = 'admin',
  }) async {
    if (!_database.isOpen) throw StateError('Archive database is not open');
    final now = DateTime.now().toUtc();
    final snapshot = Map<String, Object?>.from(details);
    final snapshotSha256 =
        sha256.convert(utf8.encode(canonicalJson(snapshot))).toString();
    final events = _database.auditAll();
    final chain = _validateChain(events);
    final publicKey = await _keyStore.publicKeyHex();
    final keyId = await _keyStore.keyId();
    final organization = _database.organization;
    final report = <String, Object?>{
      'schemaVersion': _reportSchemaVersion,
      'generatedAt': now.toIso8601String(),
      'snapshotAsOf': snapshot['snapshotAsOf'],
      'snapshotSha256': snapshotSha256,
      'evidenceModel': 'live-observation-not-historical-reconstruction',
      'generatedBy': actor,
      'organization': {'id': organization.id, 'name': organization.name},
      'keyId': keyId,
      'publicKey': publicKey,
      'audit': details['audit'] ??
          details['auditSummary'] ??
          const <String, Object?>{},
      'auditSummary': {
        'eventCount': events.length,
        'chainHead': chain.head,
        'chainLength': chain.length,
        'chainValid': chain.valid && _database.verifyAuditChain(),
      },
      'details': snapshot,
      'disclaimer': _reportDisclaimer,
    };
    final reportHash =
        sha256.convert(utf8.encode(canonicalJson(report))).toString();
    report['reportSha256'] = reportHash;
    final signature = await _keyStore.sign(utf8.encode(canonicalJson(report)));
    final id = newArchiveId('compliance-report');
    final directory = await _createBundle(
      destinationParent,
      'archive7-compliance-${_timestamp(now)}-$id',
    );
    var recorded = false;
    try {
      await writeJsonAtomic(
          File(p.join(directory.path, 'compliance-report.json')), report);
      await _writeTextAtomic(
        File(p.join(directory.path, 'compliance-report.sig')),
        '$signature\n',
      );
      await _writeTextAtomic(
        File(p.join(directory.path, 'public-key.hex')),
        '$publicKey\n',
      );
      await syncDirectory(directory);
      _database.insertComplianceReport(ComplianceReportRecord(
        id: id,
        rootPath: directory.absolute.path,
        reportSha256: reportHash,
        signature: signature,
        chainHead: chain.head,
        createdAt: now,
      ));
      recorded = true;
      return ComplianceReportResult(
        id: id,
        directory: directory,
        record: _database.complianceReportById(id)!,
        reportSha256: reportHash,
        publicKeyHex: publicKey,
        keyId: keyId,
      );
    } catch (_) {
      if (!recorded && await directory.exists()) {
        await directory.delete(recursive: true);
      }
      rethrow;
    }
  }

  Future<bool> verifyComplianceReport(
    Directory directory, {
    String? chainHead,
    Map<String, Object?>? details,
    String? trustedPublicKey,
  }) async {
    final pinnedKey = trustedPublicKey?.trim().toLowerCase();
    if (trustedPublicKey != null &&
        (pinnedKey == null || !_isPublicKey(pinnedKey))) {
      return false;
    }
    try {
      final root = directory.absolute;
      final rootType =
          await FileSystemEntity.type(root.path, followLinks: false);
      if (rootType == FileSystemEntityType.notFound) {
        throw FileSystemException('Report directory is missing', root.path);
      }
      if (rootType != FileSystemEntityType.directory) {
        return false;
      }
      final entities = <String, FileSystemEntity>{};
      await for (final entity
          in root.list(recursive: true, followLinks: false)) {
        entities[safeRelativePath(p.relative(entity.path, from: root.path))] =
            entity;
      }
      if (entities.length != _reportFiles.length ||
          entities.keys.any((name) => !_reportFiles.contains(name)) ||
          entities.values.any((entity) => entity is! File)) {
        return false;
      }
      final errors = <String>[];
      final report = await _readObject(
          File(p.join(root.path, 'compliance-report.json')),
          errors,
          'compliance-report.json');
      if (report == null || errors.isNotEmpty) return false;
      final publicKey =
          (await File(p.join(root.path, 'public-key.hex')).readAsString())
              .trim();
      final signature = (await File(p.join(root.path, 'compliance-report.sig'))
              .readAsString())
          .trim();
      final hashMaterial = Map<String, Object?>.from(report)
        ..remove('reportSha256');
      if (sha256.convert(utf8.encode(canonicalJson(hashMaterial))).toString() !=
          report['reportSha256']) {
        return false;
      }
      if (report['details'] is! Map ||
          sha256
                  .convert(utf8.encode(canonicalJson(report['details'])))
                  .toString() !=
              report['snapshotSha256']) {
        return false;
      }
      final signed = Map<String, Object?>.from(report)..remove('signature');
      final bytes = utf8.encode(canonicalJson(signed));
      if (report['schemaVersion'] != _reportSchemaVersion ||
          report['publicKey'] != publicKey ||
          (pinnedKey != null && publicKey != pinnedKey) ||
          !_isPublicKey(publicKey) ||
          report['keyId'] != _keyIdFor(publicKey) ||
          report['disclaimer'] != _reportDisclaimer ||
          report['details'] is! Map ||
          (details != null &&
              canonicalJson(report['details']) != canonicalJson(details))) {
        return false;
      }
      final generatedAt =
          DateTime.tryParse(report['generatedAt']?.toString() ?? '');
      if (generatedAt == null || generatedAt.toUtc() != generatedAt) {
        return false;
      }
      if (chainHead != null && report['auditSummary'] is Map) {
        final summary = report['auditSummary'] as Map;
        if (summary['chainHead'] != chainHead) return false;
      }
      return _verifySignature(
        message: bytes,
        signature: signature,
        publicKey: publicKey,
      );
    } on FormatException {
      return false;
    } on FileSystemException {
      return false;
    }
  }

  Future<Directory> _createBundle(Directory parent, String name) async {
    final type = await FileSystemEntity.type(parent.path, followLinks: false);
    if (type != FileSystemEntityType.directory) {
      throw FileSystemException(
        'Destination parent must be a regular directory',
        parent.path,
      );
    }
    final resolvedParent = await _resolveExisting(parent);
    final resolvedRoot = await _archiveRoot.resolveSymbolicLinks();
    if (p.equals(resolvedRoot, resolvedParent) ||
        p.isWithin(resolvedRoot, resolvedParent)) {
      throw const FileSystemException(
          'Destination must be outside the archive root');
    }
    final directory = Directory(p.join(parent.path, name));
    await directory.create();
    try {
      protectPrivatePathSync(directory);
      final resolved = await directory.resolveSymbolicLinks();
      if (p.equals(resolvedRoot, resolved) ||
          p.isWithin(resolvedRoot, resolved)) {
        throw const FileSystemException(
            'Destination resolved inside the archive root');
      }
    } catch (_) {
      if (await directory.exists()) await directory.delete(recursive: true);
      rethrow;
    }
    return directory;
  }

  Future<String> _resolveExisting(Directory directory) async {
    var current = directory.absolute;
    final missing = <String>[];
    while (true) {
      if (await current.exists()) {
        final resolved = await current.resolveSymbolicLinks();
        return p.joinAll([resolved, ...missing.reversed]);
      }
      missing.add(p.basename(current.path));
      final parent = current.parent;
      if (p.equals(parent.path, current.path)) {
        throw const FileSystemException('Unable to resolve destination parent');
      }
      current = parent;
    }
  }

  Future<bool> _verifySignature({
    required List<int> message,
    required String signature,
    required String publicKey,
  }) async {
    try {
      return await _keyStore.verify(
        message: message,
        signature: signature,
        publicKey: publicKey,
      );
    } on Object {
      return _verifyEmbeddedKey(
        message: message,
        signature: signature,
        publicKey: publicKey,
      );
    }
  }

  bool _verifyEmbeddedKey({
    required List<int> message,
    required String signature,
    required String publicKey,
  }) {
    try {
      final signatureBytes = base64.decode(signature);
      final keyBytes = <int>[
        for (var index = 0; index < publicKey.length; index += 2)
          int.parse(publicKey.substring(index, index + 2), radix: 16),
      ];
      if (signatureBytes.length != 64 || keyBytes.length != 32) return false;
      return Ed25519.verifyEncoded(
        message: message,
        signature: signature,
        publicKey: publicKey,
      ).ok;
    } on FormatException {
      return false;
    }
  }

  Future<void> _writeTextAtomic(File file, String text) async {
    final temporary = File('${file.path}.${newArchiveId('tmp')}');
    try {
      await temporary.writeAsString(text, flush: true);
      await syncFile(temporary);
      await temporary.rename(file.path);
    } finally {
      if (await temporary.exists()) await temporary.delete();
    }
  }

  Future<Map<String, Object?>?> _readObject(
      File file, List<String> errors, String name) async {
    try {
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map<String, dynamic>) {
        errors.add('$name must contain a JSON object');
        return null;
      }
      return decoded;
    } on FormatException catch (error) {
      errors.add('Invalid $name: ${error.message}');
      return null;
    }
  }

  _ChainResult _validateChain(List<AuditEvent> events) {
    final errors = <String>[];
    var previous = _zeroHash;
    for (var index = 0; index < events.length; index++) {
      final event = events[index];
      if (event.sequence != index + 1) {
        errors.add('Event ${index + 1} has sequence ${event.sequence}');
      }
      if (event.previousHash != previous) {
        errors.add('Event ${event.sequence} previous hash does not match');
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
      final calculated = sha256.convert(utf8.encode(material)).toString();
      if (calculated != event.eventHash) {
        errors.add('Event ${event.sequence} hash does not match');
      }
      previous = event.eventHash;
    }
    return _ChainResult(
      valid: errors.isEmpty,
      head: previous,
      length: events.length,
      errors: List.unmodifiable(errors),
    );
  }

  Map<String, Object?> _eventJson(AuditEvent event) => {
        'id': event.id,
        'sequence': event.sequence,
        'actor': event.actor,
        'action': event.action,
        'subjectType': event.subjectType,
        'subjectId': event.subjectId,
        'payloadJson': event.payloadJson,
        'previousHash': event.previousHash,
        'eventHash': event.eventHash,
        'createdAt': event.createdAt.toIso8601String(),
      };

  String _timestamp(DateTime time) => '${time.year.toString().padLeft(4, '0')}'
      '${time.month.toString().padLeft(2, '0')}'
      '${time.day.toString().padLeft(2, '0')}T'
      '${time.hour.toString().padLeft(2, '0')}'
      '${time.minute.toString().padLeft(2, '0')}'
      '${time.second.toString().padLeft(2, '0')}'
      '${time.microsecond.toString().padLeft(6, '0')}Z';

  bool _isPublicKey(String value) => RegExp(r'^[0-9a-f]{64}$').hasMatch(value);

  String _string(Map<String, dynamic> json, String key) {
    final value = json[key];
    if (value is! String) throw FormatException('$key must be a string');
    return value;
  }

  int _integer(Map<String, dynamic> json, String key) {
    final value = json[key];
    if (value is! int) throw FormatException('$key must be an integer');
    return value;
  }

  DateTime _dateTime(Map<String, dynamic> json, String key) {
    final value = _string(json, key);
    final parsed = DateTime.tryParse(value);
    if (parsed == null || parsed.toUtc() != parsed) {
      throw FormatException('$key must be a UTC ISO-8601 timestamp');
    }
    return parsed;
  }
}

class _ChainResult {
  const _ChainResult({
    required this.valid,
    required this.head,
    required this.length,
    required this.errors,
  });

  final bool valid;
  final String head;
  final int length;
  final List<String> errors;
}
