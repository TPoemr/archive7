import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'archive_classification_service.dart';
import 'archive_database.dart';
import 'archive_email_source.dart';
import 'archive_models.dart';
import 'archive_oa_source.dart';
import 'archive_professional_index_service.dart';
import 'archive_process_runner.dart';
import 'archive_scanner_source.dart';
import 'archive_support.dart';

typedef ArchiveContentIngestCallback = Future<ArchiveIngestResult> Function(
  ArchiveIngestRequest request, {
  String? taskId,
  bool Function()? shouldCancel,
  void Function(ArchiveProgress)? onProgress,
});

class ArchiveContentIntakeService {
  ArchiveContentIntakeService({
    required ArchiveDatabase database,
    required ArchiveProfessionalIndexService contentIndex,
    required ArchiveClassificationService classifier,
    required ArchiveContentIngestCallback ingest,
    ArchiveEmailSource? emailSource,
    ArchiveOaSource? oaSource,
    ArchiveScannerSource? scannerSource,
  })  : _database = database,
        _contentIndex = contentIndex,
        _classifier = classifier,
        _ingest = ingest,
        _email = emailSource ?? ArchiveEmailSource(),
        _oa = oaSource ?? ArchiveOaSource(),
        _scanner = scannerSource ?? ArchiveScannerSource();

  final ArchiveDatabase _database;
  final ArchiveProfessionalIndexService _contentIndex;
  final ArchiveClassificationService _classifier;
  final ArchiveContentIngestCallback _ingest;
  final ArchiveEmailSource _email;
  final ArchiveOaSource _oa;
  final ArchiveScannerSource _scanner;

  Future<List<String>> scannerDevices() => _scanner.discoverDevices();

  Future<ContentIntakeRecord> importEmail(
    File file,
    ArchiveContentIntakeOptions options, {
    String? taskId,
    bool Function()? shouldCancel,
    void Function(ArchiveProgress)? onProgress,
  }) async {
    final PreparedContentIntake prepared;
    try {
      prepared = await _prepareEmail(file);
    } catch (error) {
      if (shouldCancel?.call() ?? false) rethrow;
      return _recordFailure(
        sourceType: ContentSourceType.email,
        sourceRef: 'email:unparsed',
        title: p.basename(file.path),
        options: options,
        error: error,
      );
    }
    return _ingestPrepared(
      prepared,
      options,
      taskId: taskId,
      shouldCancel: shouldCancel,
      onProgress: onProgress,
    );
  }

  Future<ContentIntakeRecord> importOa(
    Directory package,
    ArchiveContentIntakeOptions options, {
    String? taskId,
    bool Function()? shouldCancel,
    void Function(ArchiveProgress)? onProgress,
  }) async {
    final PreparedContentIntake prepared;
    try {
      prepared = await _oa.prepare(package);
    } catch (error) {
      if (shouldCancel?.call() ?? false) rethrow;
      return _recordFailure(
        sourceType: ContentSourceType.oa,
        sourceRef: 'oa:unparsed',
        title: p.basename(package.path),
        options: options,
        error: error,
      );
    }
    return _ingestPrepared(
      prepared,
      options,
      taskId: taskId,
      shouldCancel: shouldCancel,
      onProgress: onProgress,
    );
  }

  Future<ContentIntakeRecord> captureScan(
    String device,
    ArchiveContentIntakeOptions options, {
    required int dpi,
    required ScanColorMode mode,
    required ScanOutputFormat format,
    String? taskId,
    bool Function()? shouldCancel,
    void Function(ArchiveProgress)? onProgress,
  }) async {
    final PreparedContentIntake prepared;
    try {
      prepared = await _scanner.capture(
        device: device,
        dpi: dpi,
        mode: mode,
        format: format,
        title: options.title,
      );
    } catch (error) {
      if (shouldCancel?.call() ?? false) rethrow;
      return _recordFailure(
        sourceType: ContentSourceType.scanner,
        sourceRef: 'SANE:$device',
        title: '扫描文书',
        options: options,
        error: error,
      );
    }
    return _ingestPrepared(
      prepared,
      options,
      taskId: taskId,
      shouldCancel: shouldCancel,
      onProgress: onProgress,
    );
  }

  Future<ContentIntakeRecord> importScanFiles(
    List<File> files,
    ArchiveContentIntakeOptions options, {
    String? taskId,
    bool Function()? shouldCancel,
    void Function(ArchiveProgress)? onProgress,
  }) async {
    final PreparedContentIntake prepared;
    try {
      prepared = await _scanner.prepareFiles(files, title: options.title);
    } catch (error) {
      if (shouldCancel?.call() ?? false) rethrow;
      return _recordFailure(
        sourceType: ContentSourceType.scanner,
        sourceRef: 'scanned-files:unparsed',
        title: '扫描文件',
        options: options,
        error: error,
      );
    }
    return _ingestPrepared(
      prepared,
      options,
      taskId: taskId,
      shouldCancel: shouldCancel,
      onProgress: onProgress,
    );
  }

  Future<PreparedContentIntake> _prepareEmail(File file) async {
    final parsed = await _email.parse(file);
    final workspace = await createArchivePrivateDirectory(
      parent: Directory.systemTemp,
      prefix: 'a7-email-intake-',
    );
    try {
      final sourceBytes = await file.readAsBytes();
      final sourceHash = sha256.convert(sourceBytes).toString();
      final originalName =
          _uniqueName(workspace, 'email-source${_extension(file.path)}');
      await copyFileStream(file, File(p.join(workspace.path, originalName)));
      final files = <Map<String, Object?>>[
        {
          'fileName': originalName,
          'role': 'original-mime',
          'size': sourceBytes.length,
          'sha256': sourceHash,
        }
      ];
      if (parsed.body.isNotEmpty) {
        final body = File(p.join(workspace.path, 'email-body.txt'));
        final bodyBytes = utf8.encode(parsed.body);
        await body.writeAsBytes(bodyBytes, flush: true);
        files.add({
          'fileName': p.basename(body.path),
          'role': 'extracted-text',
          'size': bodyBytes.length,
          'sha256': sha256.convert(bodyBytes).toString(),
        });
      }
      for (final attachment in parsed.attachments) {
        final name = _uniqueName(workspace, attachment.filename);
        final target = File(p.join(workspace.path, name));
        await target.writeAsBytes(attachment.bytes, flush: true);
        files.add({
          'fileName': name,
          'role': 'attachment',
          'mime': attachment.mime,
          'size': attachment.bytes.length,
          'sha256': sha256.convert(attachment.bytes).toString(),
        });
      }
      final subject = parsed.subject.trim();
      final title = _cleanTitle(
          subject.isEmpty ? p.basenameWithoutExtension(file.path) : subject);
      return PreparedContentIntake(
        directory: workspace,
        sourceType: ContentSourceType.email,
        sourceRef:
            parsed.messageId.isEmpty ? 'email:$sourceHash' : parsed.messageId,
        title: title,
        proof: {
          'schemaVersion': 'archive7.email-intake-proof/1',
          'sourceSha256': sourceHash,
          'messageId': parsed.messageId,
          'subject': subject,
          'from': parsed.from,
          'to': parsed.to,
          'date': parsed.date,
          'files': files,
          'warnings': parsed.warnings,
        },
        metadata: {
          'source':
              'EMAIL:${parsed.messageId.isEmpty ? sourceHash : parsed.messageId}',
          'creator': parsed.from,
          'date': parsed.date,
        },
      );
    } catch (_) {
      await deleteArchiveDirectoryNoFollow(workspace);
      rethrow;
    }
  }

  Future<ContentIntakeRecord> _ingestPrepared(
    PreparedContentIntake prepared,
    ArchiveContentIntakeOptions options, {
    String? taskId,
    bool Function()? shouldCancel,
    void Function(ArchiveProgress)? onProgress,
  }) async {
    final metadata = prepared.metadata;
    final metadataAccess = AccessLevel.values
        .byName(metadata['accessLevel'] ?? options.accessLevel.name);
    final accessLevel = _moreRestrictive(options.accessLevel, metadataAccess);
    final keywords = <String>{
      ...options.keywords,
      ..._splitKeywords(metadata['keywords'] ?? ''),
    }.take(24).toList(growable: false);
    final title =
        _cleanTitle(options.title.isEmpty ? prepared.title : options.title);
    final intakeId = newArchiveId('content-intake');
    final sourceLabel =
        '${metadata['source'] ?? prepared.sourceType.name} | intake:$intakeId';
    final initialProof = Map<String, Object?>.from(prepared.proof)
      ..['ingestSourceLabel'] = sourceLabel;
    final initialProofJson = canonicalJson(initialProof);
    var record = ContentIntakeRecord(
      id: intakeId,
      sourceType: prepared.sourceType,
      sourceRef: prepared.sourceRef,
      title: title,
      status: ContentIntakeStatus.received,
      proofJson: initialProofJson,
      proofSha256: sha256.convert(utf8.encode(initialProofJson)).toString(),
      unitIdsJson: '[]',
      objectIdsJson: '[]',
      error: '',
      createdAt: DateTime.now().toUtc(),
      createdBy: options.actor,
    );
    _database.transaction(() {
      _database.insertContentIntake(record);
      _database.appendAudit(
        actor: options.actor,
        action: 'content.intake_received',
        subjectType: 'organization',
        subjectId: _database.organization.id,
        payload: {
          'intakeId': record.id,
          'sourceType': record.sourceType.name,
          'proofSha256': record.proofSha256,
        },
      );
    });
    ArchiveIngestResult? archived;
    try {
      final result = await _ingest(
        ArchiveIngestRequest(
          repositoryId: options.repositoryId,
          accessionTitle: title,
          source: prepared.directory.path,
          sourceLabel: sourceLabel,
          category: metadata['category'] ?? '',
          fondsCode: options.fondsCode,
          seriesCode: options.seriesCode,
          title: title,
          description: options.description.isNotEmpty
              ? options.description
              : (metadata['description'] ?? ''),
          creator: options.creator.isNotEmpty
              ? options.creator
              : (metadata['creator'] ?? ''),
          date:
              options.date.isNotEmpty ? options.date : (metadata['date'] ?? ''),
          keywords: keywords.join(','),
          accessLevel: accessLevel,
          actor: options.actor,
          retention: '',
          acknowledgeDegraded: options.acknowledgeDegraded,
          requireAntivirus: options.requireAntivirus,
        ),
        taskId: taskId,
        shouldCancel: shouldCancel,
        onProgress: onProgress,
      );
      archived = result;
      final linkedProof = Map<String, Object?>.from(initialProof)
        ..addAll({
          'ingest': {
            'packageId': result.package.id,
            'trustState': result.trustState.name,
            'warnings': result.warnings,
          },
          'unitIds': [for (final unit in result.units) unit.id],
          'objectIds': [for (final object in result.objects) object.id],
        });
      final linkedJson = canonicalJson(linkedProof);
      record = ContentIntakeRecord(
        id: record.id,
        sourceType: record.sourceType,
        sourceRef: record.sourceRef,
        title: record.title,
        status: ContentIntakeStatus.ingested,
        proofJson: linkedJson,
        proofSha256: sha256.convert(utf8.encode(linkedJson)).toString(),
        unitIdsJson: canonicalJson([for (final unit in result.units) unit.id]),
        objectIdsJson:
            canonicalJson([for (final object in result.objects) object.id]),
        error: '',
        createdAt: record.createdAt,
        createdBy: record.createdBy,
      );
      _database.transaction(() {
        _database.updateContentIntake(record);
        _database.appendAudit(
          actor: options.actor,
          action: 'content.intake',
          subjectType: 'accession',
          subjectId: result.package.accessionId,
          payload: {
            'intakeId': record.id,
            'sourceType': record.sourceType.name,
            'sourceRef': record.sourceRef,
            'proofSha256': record.proofSha256,
            'objectCount': result.objects.length,
          },
        );
      });
      final indexRun = await _contentIndex.index(result.objects);
      final proof = Map<String, Object?>.from(linkedProof)
        ..['index'] = {
          'indexed': indexRun.indexed,
          'skipped': indexRun.skipped,
          'failed': indexRun.failed,
        };
      final proofJson = canonicalJson(proof);
      record = ContentIntakeRecord(
        id: record.id,
        sourceType: record.sourceType,
        sourceRef: record.sourceRef,
        title: record.title,
        status: ContentIntakeStatus.ingested,
        proofJson: proofJson,
        proofSha256: sha256.convert(utf8.encode(proofJson)).toString(),
        unitIdsJson: record.unitIdsJson,
        objectIdsJson: record.objectIdsJson,
        error: '',
        createdAt: record.createdAt,
        createdBy: record.createdBy,
      );
      _database.updateContentIntake(record);
      await _generateSuggestions(
          result, record, prepared.sourceType, options.actor);
      return record;
    } catch (error) {
      final completed = archived;
      if (completed != null && record.status == ContentIntakeStatus.ingested) {
        final proof = _decodeProof(record.proofJson)
          ..['postProcessingFailure'] = {
            'error': error.toString(),
            'recordedAt': DateTime.now().toUtc().toIso8601String(),
          };
        final proofJson = canonicalJson(proof);
        record = ContentIntakeRecord(
          id: record.id,
          sourceType: record.sourceType,
          sourceRef: record.sourceRef,
          title: record.title,
          status: ContentIntakeStatus.ingested,
          proofJson: proofJson,
          proofSha256: sha256.convert(utf8.encode(proofJson)).toString(),
          unitIdsJson: record.unitIdsJson,
          objectIdsJson: record.objectIdsJson,
          error: '',
          createdAt: record.createdAt,
          createdBy: record.createdBy,
        );
        _database.transaction(() {
          _database.updateContentIntake(record);
          _database.appendAudit(
            actor: options.actor,
            action: 'content.intake_postprocess_failed',
            subjectType: 'accession',
            subjectId: completed.package.accessionId,
            payload: {'intakeId': record.id, 'error': error.toString()},
          );
        });
        if (shouldCancel?.call() ?? false) rethrow;
        return record;
      }
      final proof = Map<String, Object?>.from(initialProof)
        ..['failure'] = {
          'error': error.toString(),
          'recordedAt': DateTime.now().toUtc().toIso8601String(),
        };
      final proofJson = canonicalJson(proof);
      final failed = ContentIntakeRecord(
        id: record.id,
        sourceType: record.sourceType,
        sourceRef: record.sourceRef,
        title: record.title,
        status: ContentIntakeStatus.failed,
        proofJson: proofJson,
        proofSha256: sha256.convert(utf8.encode(proofJson)).toString(),
        unitIdsJson: '[]',
        objectIdsJson: '[]',
        error: error.toString(),
        createdAt: record.createdAt,
        createdBy: record.createdBy,
      );
      _database.transaction(() {
        _database.updateContentIntake(failed);
        _database.appendAudit(
          actor: options.actor,
          action: 'content.intake_failed',
          subjectType: 'organization',
          subjectId: _database.organization.id,
          payload: {
            'intakeId': failed.id,
            'sourceType': failed.sourceType.name,
            'error': error.toString(),
          },
        );
      });
      if (shouldCancel?.call() ?? false) rethrow;
      return failed;
    } finally {
      await _cleanup(prepared);
    }
  }

  Future<void> _generateSuggestions(
    ArchiveIngestResult result,
    ContentIntakeRecord record,
    ContentSourceType sourceType,
    String actor,
  ) async {
    try {
      for (final unit
          in result.units.where((item) => item.level == ArchivalLevel.item)) {
        await _classifier.generateForUnit(
          unit,
          intakeId: record.id,
          sourceType: sourceType,
        );
      }
      _database.appendAudit(
        actor: actor,
        action: 'classification.suggested',
        subjectType: 'accession',
        subjectId: result.package.accessionId,
        payload: {'intakeId': record.id, 'sourceType': sourceType.name},
      );
    } catch (error) {
      _database.appendAudit(
        actor: actor,
        action: 'classification.generate_failed',
        subjectType: 'accession',
        subjectId: result.package.accessionId,
        payload: {'intakeId': record.id, 'error': error.toString()},
      );
    }
  }

  Future<void> recoverInterruptedIntakes() async {
    for (final record
        in _database.contentIntakes(status: ContentIntakeStatus.received)) {
      try {
        final proof = _decodeProof(record.proofJson);
        final sourceLabel = proof['ingestSourceLabel'];
        if (sourceLabel is! String || sourceLabel.isEmpty) {
          throw const FormatException('Intake source label is missing');
        }
        final accessions = _database
            .accessionsFor(_database.organization.id)
            .where((item) => item.source == sourceLabel)
            .toList(growable: false);
        if (accessions.length != 1) {
          throw StateError('No unique completed accession found for intake');
        }
        final accession = accessions.single;
        final packages = _database
            .packagesForAccession(accession.id)
            .where((item) => item.status == ArchiveJobStatus.completed)
            .toList(growable: false);
        if (packages.length != 1) {
          throw StateError('No unique completed AIP found for intake');
        }
        final units = _database.unitsFor(
          _database.organization.id,
          accessionId: accession.id,
        );
        final objects = [
          for (final unit in units) ..._database.contentForUnit(unit.id),
        ];
        final indexRun = await _contentIndex.index(objects);
        final recoveredProof = Map<String, Object?>.from(proof)
          ..addAll({
            'recoveredAt': DateTime.now().toUtc().toIso8601String(),
            'ingest': {'packageId': packages.single.id, 'recovered': true},
            'unitIds': [for (final unit in units) unit.id],
            'objectIds': [for (final object in objects) object.id],
            'index': {
              'indexed': indexRun.indexed,
              'skipped': indexRun.skipped,
              'failed': indexRun.failed,
            },
          });
        final recoveredJson = canonicalJson(recoveredProof);
        final recovered = ContentIntakeRecord(
          id: record.id,
          sourceType: record.sourceType,
          sourceRef: record.sourceRef,
          title: record.title,
          status: ContentIntakeStatus.ingested,
          proofJson: recoveredJson,
          proofSha256: sha256.convert(utf8.encode(recoveredJson)).toString(),
          unitIdsJson: canonicalJson([for (final unit in units) unit.id]),
          objectIdsJson:
              canonicalJson([for (final object in objects) object.id]),
          error: '',
          createdAt: record.createdAt,
          createdBy: record.createdBy,
        );
        _database.transaction(() {
          _database.updateContentIntake(recovered);
          _database.appendAudit(
            actor: 'system',
            action: 'content.intake_recovered',
            subjectType: 'accession',
            subjectId: accession.id,
            payload: {'intakeId': record.id, 'packageId': packages.single.id},
          );
        });
        await _generateSuggestions(
          ArchiveIngestResult(
            package: packages.single,
            units: units,
            objects: objects,
            report: ValidationReport(
              id: 'recovered',
              packageId: packages.single.id,
              valid: true,
              fileCount: objects.length,
              totalBytes: objects.fold(0, (sum, item) => sum + item.size),
              errors: const [],
              createdAt: DateTime.now().toUtc(),
            ),
          ),
          recovered,
          record.sourceType,
          'system',
        );
      } catch (error) {
        final proof = _decodeProof(record.proofJson);
        final failedProof = Map<String, Object?>.from(proof)
          ..['recoveryError'] = error.toString();
        final failedJson = canonicalJson(failedProof);
        final failed = ContentIntakeRecord(
          id: record.id,
          sourceType: record.sourceType,
          sourceRef: record.sourceRef,
          title: record.title,
          status: ContentIntakeStatus.failed,
          proofJson: failedJson,
          proofSha256: sha256.convert(utf8.encode(failedJson)).toString(),
          unitIdsJson: '[]',
          objectIdsJson: '[]',
          error: 'Interrupted intake could not be recovered: $error',
          createdAt: record.createdAt,
          createdBy: record.createdBy,
        );
        _database.transaction(() {
          _database.updateContentIntake(failed);
          _database.appendAudit(
            actor: 'system',
            action: 'content.intake_recovery_failed',
            subjectType: 'organization',
            subjectId: _database.organization.id,
            payload: {'intakeId': record.id, 'error': error.toString()},
          );
        });
      }
    }
  }

  ContentIntakeRecord _recordFailure({
    required ContentSourceType sourceType,
    required String sourceRef,
    required String title,
    required ArchiveContentIntakeOptions options,
    required Object error,
  }) {
    final proof = <String, Object?>{
      'schemaVersion': 'archive7.content-intake-failure/1',
      'sourceType': sourceType.name,
      'sourceRef': sourceRef,
      'error': error.toString(),
      'recordedAt': DateTime.now().toUtc().toIso8601String(),
    };
    final proofJson = canonicalJson(proof);
    final record = ContentIntakeRecord(
      id: newArchiveId('content-intake'),
      sourceType: sourceType,
      sourceRef: sourceRef,
      title: _cleanTitle(title),
      status: ContentIntakeStatus.failed,
      proofJson: proofJson,
      proofSha256: sha256.convert(utf8.encode(proofJson)).toString(),
      unitIdsJson: '[]',
      objectIdsJson: '[]',
      error: error.toString(),
      createdAt: DateTime.now().toUtc(),
      createdBy: options.actor,
    );
    _database.transaction(() {
      _database.insertContentIntake(record);
      _database.appendAudit(
        actor: options.actor,
        action: 'content.intake_failed',
        subjectType: 'organization',
        subjectId: _database.organization.id,
        payload: {
          'intakeId': record.id,
          'sourceType': sourceType.name,
          'error': error.toString(),
        },
      );
    });
    return record;
  }

  static Map<String, Object?> _decodeProof(String encoded) {
    try {
      final decoded = jsonDecode(encoded);
      return decoded is Map<String, dynamic> ? decoded : {'rawProof': encoded};
    } on FormatException {
      return {'rawProof': encoded};
    }
  }

  static Future<void> _cleanup(PreparedContentIntake? prepared) async {
    if (prepared == null) return;
    try {
      await deleteArchiveDirectoryNoFollow(prepared.directory);
    } on FileSystemException {
      // The ingest result and audit record remain authoritative if temp cleanup fails.
    }
  }

  static String _uniqueName(Directory directory, String requested) {
    final base = p
        .basename(requested.replaceAll('\\', '/'))
        .replaceAll(RegExp(r'[\x00-\x1f<>:"|?*]'), '_');
    final safe =
        base.isEmpty || base == '.' || base == '..' ? 'attachment.bin' : base;
    var candidate = safe;
    var suffix = 1;
    while (File(p.join(directory.path, candidate)).existsSync()) {
      candidate =
          '${p.basenameWithoutExtension(safe)}-$suffix${p.extension(safe)}';
      suffix++;
    }
    return candidate;
  }

  static String _extension(String path) {
    final extension = p.extension(path);
    return RegExp(r'^\.[a-z0-9]{1,10}$', caseSensitive: false)
            .hasMatch(extension)
        ? extension
        : '.eml';
  }

  static List<String> _splitKeywords(String value) => value
      .split(RegExp(r'[,，;；\n]+'))
      .map((item) => item.trim())
      .where((item) => item.isNotEmpty)
      .take(24)
      .toList(growable: false);

  static AccessLevel _moreRestrictive(AccessLevel first, AccessLevel second) {
    int rank(AccessLevel level) => switch (level) {
          AccessLevel.public => 0,
          AccessLevel.internal => 1,
          AccessLevel.restricted => 2,
          AccessLevel.confidential => 3,
        };
    return rank(first) >= rank(second) ? first : second;
  }

  static String _cleanTitle(String value) {
    final clean = value.replaceAll(RegExp(r'[\x00-\x1f]'), ' ').trim();
    return clean.length <= 200 ? clean : clean.substring(0, 200);
  }
}
