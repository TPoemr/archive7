import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:xml/xml.dart';

import 'archive_ead_codec.dart';
import 'archive_formal_schema_validator.dart';
import 'archive_models.dart';
import 'archive_standards_models.dart';

const _metsNamespace = 'http://www.loc.gov/METS/';
const _premisNamespace = 'info:lc/xmlns/premis-v2';
const _legacyPremisNamespace = 'http://www.loc.gov/standards/premis/v2';
const _archive7Namespace = 'urn:archive7:standard-package:1';
const _xlinkNamespace = 'http://www.w3.org/1999/xlink';

class ArchiveStandardsPackageService {
  ArchiveStandardsPackageService(
      {ArchiveFormalSchemaValidator? formalValidator})
      : _formalValidator = formalValidator ?? ArchiveFormalSchemaValidator();

  final ArchiveFormalSchemaValidator _formalValidator;

  Future<StandardPackageValidationResult> writeStandardPackage(
    StandardArchiveDocument document,
    Directory destinationParent,
    StandardPackageType type,
  ) async {
    final parent = await _existingDirectory(destinationParent);
    final stamp = DateTime.now().toUtc().toIso8601String().replaceAll(':', '-');
    final bundle =
        Directory(p.join(parent.path, 'archive7-${type.name}-$stamp'));
    if (await bundle.exists()) {
      throw const FileSystemException(
          'Standard package destination already exists');
    }
    await bundle.create(recursive: true);
    try {
      final payload = Directory(p.join(bundle.path, 'data'));
      final metadata = Directory(p.join(payload.path, 'metadata'))
        ..createSync(recursive: true);
      Directory(p.join(payload.path, 'objects')).createSync(recursive: true);
      for (final object in document.objects) {
        final source = _sourceFile(document, object);
        if (!await source.exists()) {
          throw FileSystemException(
              'Standard package source is missing', source.path);
        }
        if (await source.length() != object.size ||
            await _hash(source) != object.sha256) {
          throw const FormatException(
              'Standard package source hash or size mismatch');
        }
        final target = File(_within(payload.path, 'objects/${object.sha256}'));
        await target.parent.create(recursive: true);
        await source.copy(target.path);
      }
      File(p.join(metadata.path, 'ead.xml'))
          .writeAsStringSync(exportEad(document));
      File(p.join(metadata.path, 'mets.xml'))
          .writeAsStringSync(_metsXml(document));
      File(p.join(metadata.path, 'premis.xml'))
          .writeAsStringSync(_premisXml(document));
      File(p.join(bundle.path, 'bagit.txt')).writeAsStringSync(
          'BagIt-Version: 0.97\nTag-File-Character-Encoding: UTF-8\n');
      final payloadBytes =
          document.objects.fold<int>(0, (sum, item) => sum + item.size) +
              ['ead.xml', 'mets.xml', 'premis.xml'].fold<int>(
                  0,
                  (sum, name) =>
                      sum + File(p.join(metadata.path, name)).lengthSync());
      File(p.join(bundle.path, 'bag-info.json'))
          .writeAsStringSync('${const JsonEncoder.withIndent('  ').convert({
            'packageType': type.name,
            'createdAt': DateTime.now().toUtc().toIso8601String(),
            'objectCount': document.objects.length,
            'payloadOxum': '$payloadBytes.${document.objects.length + 3}',
          })}\n');
      File(p.join(bundle.path, 'bag-info.txt')).writeAsStringSync(
          'Payload-Oxum: $payloadBytes.${document.objects.length + 3}\n'
          'Package-Type: ${type.name}\n'
          'Created-At: ${DateTime.now().toUtc().toIso8601String()}\n');
      final manifest = StringBuffer();
      for (final object in document.objects) {
        manifest.writeln('${object.sha256}  data/objects/${object.sha256}');
      }
      for (final name in ['ead.xml', 'mets.xml', 'premis.xml']) {
        final file = File(p.join(metadata.path, name));
        manifest.writeln('${await _hash(file)}  data/metadata/$name');
      }
      File(p.join(bundle.path, 'manifest-sha256.txt'))
          .writeAsStringSync(manifest.toString());
      final result = await validateStandardPackage(bundle, type);
      if (!result.valid) {
        throw FormatException(
            'Generated standard package is invalid: ${result.errors.join('; ')}');
      }
      return result;
    } catch (_) {
      if (await bundle.exists()) await bundle.delete(recursive: true);
      rethrow;
    }
  }

  Future<StandardPackageValidationResult> validateStandardPackage(
    Directory bundle,
    StandardPackageType type,
  ) async {
    final inspected = await _inspect(bundle, type, readDocument: false);
    return inspected.$1;
  }

  Future<StandardArchiveDocument> readStandardPackage(
    Directory bundle,
    StandardPackageType type,
  ) async {
    final inspected = await _inspect(bundle, type, readDocument: true);
    return inspected.$2!;
  }

  Future<(StandardPackageValidationResult, StandardArchiveDocument?)> _inspect(
    Directory bundle,
    StandardPackageType type, {
    required bool readDocument,
  }) async {
    final errors = <String>[];
    final warnings = <String>[];
    var fileCount = 0;
    var totalBytes = 0;
    var manifestHash = '';
    var formalAvailable = false;
    var formalValid = false;
    final schemaErrors = <String>[];
    final schemaWarnings = <String>[];
    var schemaVersions = const <String, String>{};
    StandardArchiveDocument? document;
    try {
      final root = await _existingDirectory(bundle);
      final bagit = File(p.join(root.path, 'bagit.txt'));
      final bagInfo = File(p.join(root.path, 'bag-info.json'));
      final manifest = File(p.join(root.path, 'manifest-sha256.txt'));
      if (!await bagit.exists()) {
        errors.add('bagit.txt is missing');
      } else {
        final declaration = <String, String>{};
        for (final line in await bagit.readAsLines()) {
          final colon = line.indexOf(':');
          if (colon <= 0) {
            errors.add('Invalid bagit.txt declaration');
            continue;
          }
          declaration[line.substring(0, colon).trim().toLowerCase()] =
              line.substring(colon + 1).trim();
        }
        if (declaration['bagit-version'] != '0.97') {
          errors.add('BagIt-Version must be 0.97');
        }
        if (declaration['tag-file-character-encoding']?.toUpperCase() !=
            'UTF-8') {
          errors.add('BagIt tag file encoding must be UTF-8');
        }
      }
      if (!await bagInfo.exists()) errors.add('bag-info.json is missing');
      if (!await manifest.exists()) {
        errors.add('manifest-sha256.txt is missing');
      } else {
        manifestHash = await _hash(manifest);
        final expected = <String, String>{};
        for (final line in await manifest.readAsLines()) {
          final match = RegExp(r'^([0-9a-f]{64})  (.+)$').firstMatch(line);
          if (match == null) {
            errors.add('Invalid BagIt manifest line');
            continue;
          }
          final path = match.group(2)!;
          try {
            final safe = _safePayload(path);
            if (expected.containsKey(safe)) {
              errors.add('Duplicate BagIt manifest path');
            } else {
              expected[safe] = match.group(1)!;
            }
          } on FormatException {
            errors.add('Unsafe BagIt manifest path');
          }
        }
        final actual = <String>{};
        await for (final entity
            in root.list(recursive: true, followLinks: false)) {
          final kind =
              await FileSystemEntity.type(entity.path, followLinks: false);
          if (kind == FileSystemEntityType.link) {
            errors.add('Symbolic links are not allowed');
            continue;
          }
          if (kind != FileSystemEntityType.file) continue;
          final relative = _relative(root.path, entity.path);
          if (relative.startsWith('data/')) actual.add(relative);
        }
        for (final path in expected.keys) {
          if (!actual.contains(path)) {
            errors.add('Missing payload file: $path');
            continue;
          }
          final file = File(_within(root.path, path));
          if (await _hash(file) != expected[path]) {
            errors.add('Payload hash mismatch: $path');
          }
        }
        for (final path in actual) {
          if (!expected.containsKey(path)) {
            errors.add('Unexpected payload file: $path');
          }
        }
        fileCount = expected.length;
        for (final path in expected.keys) {
          totalBytes += await File(_within(root.path, path)).length();
        }
      }
      if (errors.isEmpty) {
        try {
          final info = jsonDecode(await bagInfo.readAsString());
          if (info is! Map || info['packageType'] != type.name) {
            errors.add('BagIt package type does not match requested type');
          } else if (info['payloadOxum'] != '$totalBytes.$fileCount') {
            errors.add('BagIt Payload-Oxum does not match payload');
          }
          final bagInfoText = File(p.join(root.path, 'bag-info.txt'));
          if (await bagInfoText.exists()) {
            final fields = <String, String>{};
            for (final line in await bagInfoText.readAsLines()) {
              final colon = line.indexOf(':');
              if (colon > 0) {
                fields[line.substring(0, colon).trim().toLowerCase()] =
                    line.substring(colon + 1).trim();
              }
            }
            if (fields['payload-oxum'] != '$totalBytes.$fileCount') {
              errors.add(
                  'Standard bag-info.txt Payload-Oxum does not match payload');
            }
          }
          final ead = File(p.join(root.path, 'data', 'metadata', 'ead.xml'));
          final mets = File(p.join(root.path, 'data', 'metadata', 'mets.xml'));
          final premisFile =
              File(p.join(root.path, 'data', 'metadata', 'premis.xml'));
          final description = parseEad(await ead.readAsString());
          final objects = _parseMets(await mets.readAsString(), errors);
          for (final object in objects) {
            final payload = File(_within(root.path, object.relativePath));
            if (!await payload.exists() ||
                await payload.length() != object.size ||
                await _hash(payload) != object.sha256) {
              errors.add('METS fixity does not match payload bytes');
            }
          }
          final premisData =
              _parsePremis(await premisFile.readAsString(), errors);
          _validateLinkage(description, objects, premisData.events, errors);
          for (final object in objects) {
            final preserved = premisData.objects
                .where((item) => item.id == object.id)
                .firstOrNull;
            if (preserved == null ||
                preserved.sha256 != object.sha256 ||
                preserved.size != object.size) {
              errors.add('PREMIS object does not match METS file');
            }
          }
          document = StandardArchiveDocument(
            units: description.units,
            objects: objects,
            events: premisData.events,
            metadata: {...description.metadata, 'packageType': type.name},
            sourcePath: root.path,
          );
          if (errors.isEmpty && premisData.legacyNamespace) {
            const warning =
                'Legacy PREMIS namespace retained for structural compatibility; '
                'official PREMIS 2.0 XSD certification does not apply';
            schemaWarnings.add(warning);
            warnings.add(warning);
          } else if (errors.isEmpty) {
            try {
              final formal = await _formalValidator.validate(root);
              formalAvailable = formal.available;
              formalValid = formal.available && formal.valid;
              schemaVersions = formal.versions;
              schemaErrors.addAll(formal.errors);
              schemaWarnings.addAll(formal.warnings);
              errors.addAll(formal.errors);
              warnings.addAll(formal.warnings);
            } catch (error) {
              schemaWarnings
                  .add('Formal schema validation unavailable: $error');
              warnings.add('Formal schema validation unavailable: $error');
            }
          } else {
            const warning =
                'XSD validation was not run because structural validation failed';
            schemaWarnings.add(warning);
            warnings.add(warning);
          }
        } on FormatException catch (error) {
          errors.add('Metadata validation failed: ${error.message}');
        }
      }
    } on FileSystemException catch (error) {
      errors.add(error.message);
    } on FormatException catch (error) {
      errors.add(error.message);
    }
    final result = StandardPackageValidationResult(
      valid: errors.isEmpty,
      errors: List.unmodifiable(errors),
      warnings: List.unmodifiable(warnings),
      fileCount: fileCount,
      totalBytes: totalBytes,
      manifestSha256: manifestHash,
      formalValid: formalValid,
      schemaValidated: formalAvailable,
      schemaErrors: List.unmodifiable(schemaErrors),
      schemaWarnings: List.unmodifiable(schemaWarnings),
      schemaVersions: Map.unmodifiable(schemaVersions),
    );
    if (readDocument && !result.valid) {
      throw FormatException('Invalid standard package: ${errors.join('; ')}');
    }
    return (result, document);
  }

  List<StandardArchiveObject> _parseMets(String xml, List<String> errors) {
    final document = XmlDocument.parse(xml);
    final root = document.rootElement;
    if (root.name.local != 'mets' || root.namespaceUri != _metsNamespace) {
      throw const FormatException('Expected METS root and namespace');
    }
    final objects = <StandardArchiveObject>[];
    final byId = <String, StandardArchiveObject>{};
    for (final file in root
        .findAllElements('fileSec', namespace: _metsNamespace)
        .expand((element) =>
            element.findAllElements('file', namespace: _metsNamespace))) {
      final id = file.getAttribute('ID')?.trim() ?? '';
      final sha = file.getAttribute('CHECKSUM')?.trim() ?? '';
      final checksumType = file.getAttribute('CHECKSUMTYPE')?.trim() ?? '';
      final size = int.tryParse(file.getAttribute('SIZE') ?? '') ?? -1;
      final href = file
          .findElements('FLocat', namespace: _metsNamespace)
          .firstOrNull
          ?.getAttribute('href', namespace: _xlinkNamespace);
      if (id.isEmpty ||
          !isSha256(sha) ||
          checksumType != 'SHA-256' ||
          size < 0 ||
          href == null) {
        errors.add(
            'METS file entry is incomplete or uses an unsupported checksum');
        continue;
      }
      final object = StandardArchiveObject(
        id: id,
        unitId: '',
        name:
            file.getAttribute('originalName', namespace: _archive7Namespace) ??
                p.posix.basename(href),
        mime: file.getAttribute('MIMETYPE') ?? 'application/octet-stream',
        size: size,
        sha256: sha,
        relativePath: _safePayload(href),
      );
      objects.add(object);
      byId[id] = object;
    }
    void struct(XmlElement div, String? parentUnit) {
      final unitId = div.getAttribute('ID') ?? parentUnit;
      for (final fptr in div.findElements('fptr', namespace: _metsNamespace)) {
        final contentId = fptr.getAttribute('FILEID') ??
            fptr.getAttribute('CONTENTID');
        final object = contentId == null ? null : byId[contentId];
        if (contentId == null || object == null) {
          errors.add('METS struct references an unknown object');
        } else {
          byId[contentId] = _withUnit(object, unitId ?? '');
        }
      }
      for (final child in div.findElements('div', namespace: _metsNamespace)) {
        struct(child, unitId);
      }
    }

    for (final element in root
        .findAllElements('structMap', namespace: _metsNamespace)
        .expand((element) =>
            element.findElements('div', namespace: _metsNamespace))) {
      struct(element, null);
    }
    return [for (final object in objects) byId[object.id] ?? object];
  }

  ({
    List<StandardArchiveObject> objects,
    List<StandardArchiveEvent> events,
    bool legacyNamespace
  }) _parsePremis(String xml, List<String> errors) {
    final document = XmlDocument.parse(xml);
    final root = document.rootElement;
    final legacyNamespace = root.namespaceUri == _legacyPremisNamespace;
    if (root.name.local != 'premis' ||
        (root.namespaceUri != _premisNamespace && !legacyNamespace)) {
      throw const FormatException('Expected PREMIS v2 root and namespace');
    }
    if (!legacyNamespace && root.getAttribute('version') != '2.0') {
      errors.add('PREMIS root version must be 2.0');
    }
    final namespace =
        legacyNamespace ? _legacyPremisNamespace : _premisNamespace;
    final objects = <StandardArchiveObject>[];
    final objectElements = <XmlElement>[
      ...root.findElements('object', namespace: namespace),
      ...root.findElements('Object', namespace: namespace),
    ];
    for (final object in objectElements) {
      final identifierType = object
          .findElements('objectIdentifier', namespace: namespace)
          .expand((element) => element.findElements('objectIdentifierType',
              namespace: namespace))
          .firstOrNull
          ?.innerText
          .trim();
      final id = object
          .findElements('objectIdentifier', namespace: namespace)
          .expand((element) => element.findElements('objectIdentifierValue',
              namespace: namespace))
          .firstOrNull
          ?.innerText
          .trim();
      final size = int.tryParse(object
                  .findAllElements('size', namespace: namespace)
                  .firstOrNull
                  ?.innerText ??
              '') ??
          -1;
      final digest = object
          .findAllElements('messageDigest', namespace: namespace)
          .firstOrNull
          ?.innerText
          .trim();
      final digestAlgorithm = object
          .findAllElements('messageDigestAlgorithm', namespace: namespace)
          .firstOrNull
          ?.innerText
          .trim();
      final originalName = object
          .findElements('originalName', namespace: namespace)
          .firstOrNull
          ?.innerText
          .trim();
      final mime = object
          .findAllElements('formatName', namespace: namespace)
          .firstOrNull
          ?.innerText
          .trim();
      if (id == null ||
          id.isEmpty ||
          (!legacyNamespace &&
              (identifierType == null || identifierType.isEmpty)) ||
          size < 0 ||
          digest == null ||
          digestAlgorithm != 'SHA-256' ||
          mime == null ||
          (!legacyNamespace &&
              object.getAttribute('type',
                      namespace: 'http://www.w3.org/2001/XMLSchema-instance') !=
                  'premis:file')) {
        errors.add('PREMIS object entry is incomplete or not a file object');
        continue;
      }
      objects.add(StandardArchiveObject(
        id: id,
        unitId: '',
        name: originalName ?? digest,
        mime: mime,
        size: size,
        sha256: digest,
        relativePath: 'data/objects/$digest',
      ));
    }
    final events = <StandardArchiveEvent>[];
    final eventElements = <XmlElement>[
      ...root.findElements('event', namespace: namespace),
      ...root.findElements('Event', namespace: namespace),
    ];
    for (final event in eventElements) {
      final identifierType = event
          .findElements('eventIdentifier', namespace: namespace)
          .expand((element) =>
              element.findElements('eventIdentifierType', namespace: namespace))
          .firstOrNull
          ?.innerText
          .trim();
      final id = event
          .findElements('eventIdentifier', namespace: namespace)
          .expand((element) => element.findElements('eventIdentifierValue',
              namespace: namespace))
          .firstOrNull
          ?.innerText
          .trim();
      final type = event
          .findElements('eventType', namespace: namespace)
          .firstOrNull
          ?.innerText
          .trim();
      final date = DateTime.tryParse(event
              .findElements('eventDateTime', namespace: namespace)
              .firstOrNull
              ?.innerText
              .trim() ??
          '');
      final detail = event
              .findElements('eventDetail', namespace: namespace)
              .firstOrNull
              ?.innerText
              .trim() ??
          (legacyNamespace
              ? event
                  .findAllElements('eventDetail', namespace: namespace)
                  .firstOrNull
                  ?.innerText
                  .trim()
              : null);
      if (id == null ||
          id.isEmpty ||
          (!legacyNamespace &&
              (identifierType == null || identifierType.isEmpty)) ||
          type == null ||
          date == null) {
        errors.add('PREMIS event entry is incomplete');
        continue;
      }
      events.add(StandardArchiveEvent(
        id: id,
        type: type,
        detail: detail ?? '',
        dateTime: date.toUtc(),
      ));
    }
    return (objects: objects, events: events, legacyNamespace: legacyNamespace);
  }

  void _validateLinkage(
    StandardArchiveDocument description,
    List<StandardArchiveObject> objects,
    List<StandardArchiveEvent> events,
    List<String> errors,
  ) {
    final unitIds = description.units.map((unit) => unit.id).toSet();
    final objectIds = objects.map((object) => object.id).toSet();
    for (final object in objects) {
      if (!unitIds.contains(object.unitId)) {
        errors.add('METS object references an unknown archival unit');
      }
      if (!isSha256(object.sha256)) {
        errors.add('PREMIS/METS object hash is invalid');
      }
    }
    if (objectIds.length != objects.length) {
      errors.add('Duplicate object identifiers');
    }
    if (events.map((event) => event.id).toSet().length != events.length) {
      errors.add('Duplicate PREMIS event identifiers');
    }
  }

  String _metsXml(StandardArchiveDocument document) {
    final out = StringBuffer()
      ..writeln('<?xml version="1.0" encoding="UTF-8"?>')
      ..writeln('<mets:mets xmlns:mets="$_metsNamespace" '
          'xmlns:xlink="$_xlinkNamespace" xmlns:a7="$_archive7Namespace" '
          'OBJID="archive7-${document.metadata['packageType'] ?? 'aip'}">')
      ..writeln(
          '<mets:metsHdr><mets:agent ROLE="CREATOR"><mets:name>ARCHIVE 7</mets:name></mets:agent></mets:metsHdr>')
      ..writeln('<mets:fileSec><mets:fileGrp USE="original">');
    for (final object in document.objects) {
      out.writeln(
          '<mets:file ID="${_escape(object.id)}" a7:originalName="${_escape(object.name)}" MIMETYPE="${_escape(object.mime)}" SIZE="${object.size}" CHECKSUM="${object.sha256}" CHECKSUMTYPE="SHA-256">'
          '<mets:FLocat LOCTYPE="OTHER" OTHERLOCTYPE="local" xlink:href="${_escape(_payloadHref(object.relativePath))}"/>'
          '</mets:file>');
    }
    out
      ..writeln('</mets:fileGrp></mets:fileSec>')
      ..writeln('<mets:structMap TYPE="logical">');
    void unit(StandardArchiveUnit item) {
      out.writeln(
          '<mets:div ID="${_escape(item.id)}" TYPE="${_escape(item.level)}" LABEL="${_escape(item.archiveNumber)}">');
      for (final object
          in document.objects.where((object) => object.unitId == item.id)) {
        out.writeln('<mets:fptr FILEID="${_escape(object.id)}"/>');
      }
      for (final child
          in document.units.where((child) => child.parentId == item.id)) {
        unit(child);
      }
      out.writeln('</mets:div>');
    }

    for (final root in document.units.where((unit) => unit.parentId == null)) {
      unit(root);
    }
    out
      ..writeln('</mets:structMap>')
      ..writeln('</mets:mets>');
    return out.toString();
  }

  String _premisXml(StandardArchiveDocument document) {
    final out = StringBuffer()
      ..writeln('<?xml version="1.0" encoding="UTF-8"?>')
      ..writeln('<premis:premis xmlns:premis="$_premisNamespace" '
          'xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" '
          'xsi:schemaLocation="$_premisNamespace premis-v2.0.xsd" version="2.0">');
    for (final object in document.objects) {
      out
        ..writeln('<premis:object xsi:type="premis:file">')
        ..writeln(
            '<premis:objectIdentifier><premis:objectIdentifierType>local</premis:objectIdentifierType><premis:objectIdentifierValue>${_escape(object.id)}</premis:objectIdentifierValue></premis:objectIdentifier>')
        ..writeln('<premis:objectCharacteristics>')
        ..writeln('<premis:compositionLevel>0</premis:compositionLevel>')
        ..writeln(
            '<premis:fixity><premis:messageDigestAlgorithm>SHA-256</premis:messageDigestAlgorithm><premis:messageDigest>${_escape(object.sha256)}</premis:messageDigest></premis:fixity>')
        ..writeln('<premis:size>${object.size}</premis:size>')
        ..writeln(
            '<premis:format><premis:formatDesignation><premis:formatName>${_escape(object.mime)}</premis:formatName></premis:formatDesignation></premis:format>')
        ..writeln('</premis:objectCharacteristics>')
        ..writeln(
            '<premis:originalName>${_escape(object.name)}</premis:originalName>')
        ..writeln('</premis:object>');
    }
    for (final event in document.events) {
      out
        ..writeln('<premis:event>')
        ..writeln(
            '<premis:eventIdentifier><premis:eventIdentifierType>local</premis:eventIdentifierType><premis:eventIdentifierValue>${_escape(event.id)}</premis:eventIdentifierValue></premis:eventIdentifier>')
        ..writeln('<premis:eventType>${_escape(event.type)}</premis:eventType>')
        ..writeln(
            '<premis:eventDateTime>${event.dateTime.toUtc().toIso8601String()}</premis:eventDateTime>')
        ..writeln(
            '<premis:eventDetail>${_escape(event.detail)}</premis:eventDetail>')
        ..writeln('</premis:event>');
    }
    out.writeln('</premis:premis>');
    return out.toString();
  }

  String _payloadHref(String relativePath) =>
      'data/objects/${p.posix.basename(relativePath)}';

  File _sourceFile(
      StandardArchiveDocument document, StandardArchiveObject object) {
    if (document.sourcePath == null || document.sourcePath!.isEmpty) {
      throw const FormatException('Standard package source root is missing');
    }
    return File(_within(document.sourcePath!, object.relativePath));
  }

  StandardArchiveObject _withUnit(
          StandardArchiveObject object, String unitId) =>
      StandardArchiveObject(
        id: object.id,
        unitId: unitId,
        name: object.name,
        mime: object.mime,
        size: object.size,
        sha256: object.sha256,
        relativePath: object.relativePath,
      );

  Future<Directory> _existingDirectory(Directory directory) async {
    final absolute = Directory(p.normalize(directory.absolute.path));
    _rejectSymlinkAncestors(absolute.path);
    if (await FileSystemEntity.type(absolute.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      throw FileSystemException('Directory does not exist', absolute.path);
    }
    return absolute;
  }

  void _rejectSymlinkAncestors(String path) {
    final parts = p.split(path);
    var current = p.rootPrefix(path);
    for (final part in parts.skip(1)) {
      current = p.join(current, part);
      if (FileSystemEntity.typeSync(current, followLinks: false) ==
          FileSystemEntityType.link) {
        throw const FormatException('Symbolic links are not allowed');
      }
    }
  }

  String _safePayload(String value) {
    if (value.isEmpty || value.contains('\\') || p.posix.isAbsolute(value)) {
      throw const FormatException('Invalid BagIt payload path');
    }
    final normalized = p.posix.normalize(value);
    if (!normalized.startsWith('data/') ||
        normalized != value ||
        p.posix
            .split(normalized)
            .any((part) => part.isEmpty || part == '.' || part == '..')) {
      throw const FormatException('Invalid BagIt payload path');
    }
    return normalized;
  }

  String _within(String root, String relative) {
    final target = p.normalize(p.join(root, relative));
    if (!p.isWithin(p.normalize(root), target)) {
      throw const FormatException('Path escapes package root');
    }
    return target;
  }

  String _relative(String root, String path) =>
      p.posix.joinAll(p.split(p.relative(path, from: root)));

  Future<String> _hash(File file) async =>
      (await sha256.bind(file.openRead()).single).toString();

  String _escape(String value) => value
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;')
      .replaceAll("'", '&apos;');
}

bool isSha256(String value) => RegExp(r'^[0-9a-f]{64}$').hasMatch(value);
