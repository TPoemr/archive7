import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'archive_database.dart';
import 'archive_ead_codec.dart';
import 'archive_models.dart';
import 'archive_object_store.dart';
import 'archive_standards_models.dart';
import 'archive_standards_package_service.dart';
import 'archive_support.dart';

class InteroperabilityExportResult {
  const InteroperabilityExportResult({
    required this.record,
    required this.validation,
  });

  final InteroperabilityPackage record;
  final StandardPackageValidationResult validation;
}

class InteroperabilityImportResult {
  const InteroperabilityImportResult({
    required this.accessionId,
    required this.units,
    required this.objects,
    required this.package,
    required this.validation,
  });

  final String accessionId;
  final List<ArchivalUnit> units;
  final List<ContentObject> objects;
  final ArchivePackage package;
  final StandardPackageValidationResult validation;
}

class ArchiveInteroperabilityService {
  ArchiveInteroperabilityService({
    required this.root,
    required this.database,
    required this.objectStore,
    ArchiveStandardsPackageService? standards,
  }) : standards = standards ?? ArchiveStandardsPackageService();

  final Directory root;
  final ArchiveDatabase database;
  final ArchiveObjectStore objectStore;
  final ArchiveStandardsPackageService standards;

  String exportEadDescription(String accessionId,
          {List<AccessLevel>? accessLevels}) =>
      exportEad(_documentForAccession(accessionId, accessLevels: accessLevels));

  Future<InteroperabilityExportResult> exportPackage(
    String accessionId,
    StandardPackageType type,
    Directory destinationParent,
  ) async {
    if (type == StandardPackageType.dip) {
      throw const FormatException('Standard export supports SIP and AIP only');
    }
    final accession = database.accessionById(accessionId);
    final document = _documentForAccession(accessionId);
    final validation =
        await standards.writeStandardPackage(document, destinationParent, type);
    final bundle = destinationParent
        .listSync()
        .whereType<Directory>()
        .where((item) =>
            p.basename(item.path).startsWith('archive7-${type.name}-'))
        .toList()
      ..sort((a, b) => b.path.compareTo(a.path));
    final record = InteroperabilityPackage(
      id: newArchiveId('interop'),
      packageType: type,
      direction: StandardPackageDirection.export,
      rootPath: bundle.isEmpty ? destinationParent.path : bundle.first.path,
      manifestSha256: validation.manifestSha256,
      status: StandardPackageStatus.completed,
      detailsJson: canonicalJson({
        'accessionId': accession.id,
        'fileCount': validation.fileCount,
        'totalBytes': validation.totalBytes,
      }),
      createdAt: DateTime.now().toUtc(),
    );
    database.insertInteroperabilityPackage(record);
    database.appendAudit(
      actor: 'admin',
      action: 'interop.export',
      subjectType: 'accession',
      subjectId: accessionId,
      payload: {'type': type.name, 'manifestSha256': validation.manifestSha256},
    );
    return InteroperabilityExportResult(record: record, validation: validation);
  }

  Future<StandardPackageValidationResult> validatePackage(
          Directory bundle, StandardPackageType type) =>
      standards.validateStandardPackage(bundle, type);

  Future<InteroperabilityImportResult> importPackage(
    Directory bundle,
    StandardPackageType type,
    String repositoryId,
  ) async {
    if (type == StandardPackageType.dip) {
      throw const FormatException('Standard import supports SIP and AIP only');
    }
    database.repositoryById(repositoryId);
    final validation = await standards.validateStandardPackage(bundle, type);
    if (!validation.valid) {
      throw FormatException(
          'Invalid standard package: ${validation.errors.join('; ')}');
    }
    final document = await standards.readStandardPackage(bundle, type);
    if (document.units.isEmpty) {
      throw const FormatException(
          'Standard package contains no archival units');
    }
    final unitIds = document.units.map((unit) => unit.id).toSet();
    if (unitIds.length != document.units.length) {
      throw const FormatException(
          'Standard package contains duplicate unit IDs');
    }
    for (final unit in document.units) {
      if (unit.parentId != null && !unitIds.contains(unit.parentId)) {
        throw const FormatException('Standard package contains an orphan unit');
      }
      if (unit.archiveNumber.trim().isEmpty ||
          unit.archiveNumber.contains('\\')) {
        throw const FormatException(
            'Standard package contains an invalid archive number');
      }
      safeRelativePath('content/${unit.archiveNumber}');
    }
    final accessionId = newArchiveId('accession');
    final packageId = newArchiveId('aip');
    final createdAt = DateTime.now().toUtc();
    final packageRoot = Directory(p.join(root.path, 'packages', packageId));
    final temporary =
        Directory(p.join(root.path, 'packages', '.$packageId.tmp'));
    final bitstreams = <String, Bitstream>{};
    final units = <ArchivalUnit>[];
    final objects = <ContentObject>[];
    final representations = <Representation>[];
    var committed = false;
    try {
      await temporary.create(recursive: true);
      for (final source in document.objects) {
        final file = File(pathWithin(bundle, source.relativePath));
        final bitstream = await objectStore.put(file);
        if (bitstream.sha256 != source.sha256 ||
            bitstream.size != source.size) {
          throw const FormatException('Imported object hash or size mismatch');
        }
        bitstreams[bitstream.sha256] = bitstream;
      }
      for (final item in document.units) {
        units.add(ArchivalUnit(
          id: item.id,
          repositoryId: repositoryId,
          accessionId: accessionId,
          parentId: item.parentId,
          level: ArchivalLevel.values.byName(item.level),
          archiveNumber: item.archiveNumber,
          title: item.title,
          description: item.description,
          accessLevel: _access(item.accessLevel),
          createdAt: item.createdAt,
        ));
      }
      for (final item in document.objects) {
        final bitstream = bitstreams[item.sha256]!;
        final object = ContentObject(
          id: item.id,
          unitId: item.unitId,
          name: item.name,
          mime: item.mime,
          size: item.size,
          sha256: item.sha256,
          createdAt: createdAt,
          accessLevel: _access(_unitAccess(document, item.unitId)),
        );
        objects.add(object);
        representations.add(Representation(
          id: newArchiveId('representation'),
          contentId: object.id,
          role: RepresentationRole.original,
          bitstreamId: bitstream.id,
          format: object.mime,
          createdAt: createdAt,
          sourceSha256: object.sha256,
          tool: 'standard-import',
          validationState: ArchiveValidationState.validated,
          detailsJson: canonicalJson({'packageType': type.name}),
        ));
      }
      for (final bitstream in bitstreams.values) {
        await copyFileStream(objectStore.fileFor(bitstream),
            File(p.join(temporary.path, 'objects', bitstream.sha256)));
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
        'files': [
          for (final object in objects)
            {
              'relativePath':
                  'content/${_unitNumber(units, object.unitId)}/${object.name}',
              'name': object.name,
              'size': object.size,
              'sha256': object.sha256,
              'unitId': object.unitId,
              'contentId': object.id,
              'accessLevel': object.accessLevel.name,
              'representations': [
                for (final representation in representations
                    .where((item) => item.contentId == object.id))
                  {
                    'role': representation.role.name,
                    'sha256': bitstreams.values
                        .firstWhere((bitstream) =>
                            bitstream.id == representation.bitstreamId)
                        .sha256,
                    'size': bitstreams.values
                        .firstWhere((bitstream) =>
                            bitstream.id == representation.bitstreamId)
                        .size,
                    'format': representation.format,
                    'sourceSha256': representation.sourceSha256,
                    'tool': representation.tool,
                    'validationState': representation.validationState.name,
                  },
              ],
            },
        ],
      };
      await writeJsonAtomic(
          File(p.join(temporary.path, 'manifest.json')), manifest);
      await writeJsonAtomic(File(p.join(temporary.path, 'metadata.json')), {
        'schemaVersion': '2',
        'packageId': packageId,
        'organization': {'id': database.organization.id},
        'accession': {
          'id': accessionId,
          'title': document.units.first.title,
          'source': bundle.path,
          'createdAt': createdAt.toIso8601String(),
        },
        'units': [for (final unit in units) _unitJson(unit)],
      });
      await Directory(p.join(root.path, 'packages')).create(recursive: true);
      await temporary.rename(packageRoot.path);
      database.transaction(() {
        database.insertAccession(Accession(
          id: accessionId,
          repositoryId: repositoryId,
          title: document.units.first.title,
          source: bundle.path,
          status: AccessionStatus.ingested,
          createdAt: createdAt,
          createdBy: 'standard-import',
        ));
        for (final unit in units) {
          database.insertUnit(unit);
        }
        for (final unit in document.units) {
          for (final entry in unit.metadata.entries) {
            database.insertMetadata(ArchiveMetadata(
              id: newArchiveId('metadata'),
              subjectType: 'unit',
              subjectId: unit.id,
              schemaVersion: 'ead',
              key: entry.key,
              value: entry.value,
            ));
          }
        }
        for (final object in objects) {
          database.insertContent(object);
        }
        for (final unit in units) {
          database.reindexUnit(unit);
        }
        for (final bitstream in bitstreams.values) {
          database.insertBitstream(bitstream);
        }
        for (final representation in representations) {
          database.insertRepresentation(representation);
        }
        for (final event in document.events) {
          database.insertPreservationReport(PreservationReport(
            id: newArchiveId('premis-event'),
            kind: 'premis_event',
            subjectId: accessionId,
            title: event.type,
            status: 'imported',
            detailsJson: canonicalJson({
              'eventId': event.id,
              'detail': event.detail,
              'dateTime': event.dateTime.toIso8601String(),
            }),
            createdAt: event.dateTime,
          ));
        }
        database.insertPackage(ArchivePackage(
          id: packageId,
          accessionId: accessionId,
          type: ArchivePackageType.aip,
          rootPath: packageRoot.path,
          manifestPath: File(p.join(packageRoot.path, 'manifest.json')).path,
          status: ArchiveJobStatus.completed,
          createdAt: createdAt,
        ));
        database.appendAudit(
          actor: 'standard-import',
          action: 'interop.import',
          subjectType: 'accession',
          subjectId: accessionId,
          payload: {
            'packageType': type.name,
            'manifestSha256': validation.manifestSha256,
            'unitCount': units.length,
            'objectCount': objects.length,
          },
        );
      });
      committed = true;
      final record = InteroperabilityPackage(
        id: newArchiveId('interop'),
        packageType: type,
        direction: StandardPackageDirection.import,
        rootPath: bundle.path,
        manifestSha256: validation.manifestSha256,
        status: StandardPackageStatus.completed,
        detailsJson: canonicalJson({'accessionId': accessionId}),
        createdAt: DateTime.now().toUtc(),
      );
      database.insertInteroperabilityPackage(record);
      return InteroperabilityImportResult(
        accessionId: accessionId,
        units: units,
        objects: objects,
        package: database.packageById(packageId),
        validation: validation,
      );
    } catch (_) {
      if (!committed && await packageRoot.exists()) {
        await packageRoot.delete(recursive: true);
      }
      rethrow;
    } finally {
      if (await temporary.exists()) await temporary.delete(recursive: true);
    }
  }

  StandardArchiveDocument _documentForAccession(String accessionId,
      {List<AccessLevel>? accessLevels}) {
    final units = database.unitsFor(database.organization.id,
        accessionId: accessionId,
        includeDisposed: false,
        accessLevels: accessLevels);
    final objects = <StandardArchiveObject>[];
    final events = <StandardArchiveEvent>[];
    for (final event in database.auditFor(accessionId)) {
      events.add(StandardArchiveEvent(
        id: event.id,
        type: event.action,
        detail: event.payloadJson,
        dateTime: event.createdAt,
      ));
    }
    for (final unit in units) {
      for (final object in database.contentForUnit(unit.id)) {
        final original = database
            .representationsForContent(object.id)
            .where((item) => item.role == RepresentationRole.original)
            .firstOrNull;
        if (original == null) continue;
        final bitstream = database.bitstreamById(original.bitstreamId);
        if (bitstream.sha256 != object.sha256 ||
            bitstream.size != object.size) {
          throw const FormatException(
              'Archived object does not match its bitstream');
        }
        objects.add(StandardArchiveObject(
          id: object.id,
          unitId: unit.id,
          name: object.name,
          mime: object.mime,
          size: object.size,
          sha256: object.sha256,
          relativePath: bitstream.objectKey,
        ));
      }
      for (final event in database.auditFor(unit.id)) {
        events.add(StandardArchiveEvent(
          id: event.id,
          type: event.action,
          detail: event.payloadJson,
          dateTime: event.createdAt,
        ));
      }
      if (unit.parentId == null) {
        for (final report in database
            .reportsForUnit(unit.id)
            .where((item) => item.kind == 'premis_event')) {
          final details = jsonDecode(report.detailsJson);
          if (details is! Map) continue;
          events.add(StandardArchiveEvent(
            id: details['eventId']?.toString() ?? report.id,
            type: report.title,
            detail: details['detail']?.toString() ?? '',
            dateTime: DateTime.tryParse(details['dateTime']?.toString() ?? '')
                    ?.toUtc() ??
                report.createdAt,
          ));
        }
      }
    }
    return StandardArchiveDocument(
      units: [
        for (final unit in units)
          StandardArchiveUnit(
            id: unit.id,
            parentId: units.any((item) => item.id == unit.parentId)
                ? unit.parentId
                : null,
            archiveNumber: unit.archiveNumber,
            title: unit.title,
            description: unit.description,
            level: unit.level.name,
            accessLevel: unit.accessLevel.name,
            createdAt: unit.createdAt,
            metadata: {
              for (final item in database.metadataFor(
                  database.organization.id, 'unit', unit.id))
                item.key: item.value,
            },
          ),
      ],
      objects: objects,
      events: events,
      metadata: const {},
      sourcePath: root.path,
    );
  }

  AccessLevel _access(String value) =>
      AccessLevel.values.where((item) => item.name == value).firstOrNull ??
      AccessLevel.internal;

  String _unitAccess(StandardArchiveDocument document, String unitId) =>
      document.units
          .where((unit) => unit.id == unitId)
          .map((unit) => unit.accessLevel)
          .firstOrNull ??
      'internal';

  String _unitNumber(List<ArchivalUnit> units, String unitId) => units
      .where((unit) => unit.id == unitId)
      .map((unit) => unit.archiveNumber)
      .first;

  Map<String, Object?> _unitJson(ArchivalUnit unit) => {
        'id': unit.id,
        'parentId': unit.parentId,
        'archiveNumber': unit.archiveNumber,
        'title': unit.title,
        'level': unit.level.name,
        'accessLevel': unit.accessLevel.name,
      };
}
