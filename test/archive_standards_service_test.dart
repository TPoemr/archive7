import 'dart:convert';
import 'dart:io';

import 'package:archive7/core/archive/archive_ead_codec.dart';
import 'package:archive7/core/archive/archive_formal_schema_validator.dart';
import 'package:archive7/core/archive/archive_process_runner.dart';
import 'package:archive7/core/archive/archive_models.dart';
import 'package:archive7/core/archive/archive_standards_models.dart';
import 'package:archive7/core/archive/archive_standards_package_service.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

bool _xmllintAvailable() {
  try {
    return Process.runSync('xmllint', ['--version']).exitCode == 0;
  } on ProcessException {
    return false;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('EAD2002 preserves hierarchy, identifiers and metadata', () {
    final document = StandardArchiveDocument(units: [
      StandardArchiveUnit(
        id: 'fonds',
        parentId: null,
        archiveNumber: 'F0001',
        title: '全宗',
        description: '范围说明',
        level: 'fonds',
        accessLevel: 'internal',
        createdAt: DateTime.utc(2026, 1, 2),
        metadata: const {'category': '合同'},
      ),
      StandardArchiveUnit(
        id: 'item',
        parentId: 'fonds',
        archiveNumber: 'F0001/S001/000001',
        title: '合同',
        description: '件说明',
        level: 'item',
        accessLevel: 'restricted',
        createdAt: DateTime.utc(2026, 2, 3),
      ),
    ]);
    final restored = parseEad(exportEad(document));
    expect(restored.units, hasLength(2));
    expect(restored.units.first.id, 'fonds');
    expect(restored.units.last.parentId, 'fonds');
    expect(restored.units.last.archiveNumber, 'F0001/S001/000001');
    expect(restored.units.first.metadata['category'], '合同');
    expect(restored.units.last.accessLevel, 'restricted');
  });

  test('BagIt METS PREMIS package round-trips object hashes and hierarchy',
      () async {
    final fixture = await _fixture();
    final service = ArchiveStandardsPackageService();
    final result = await service.writeStandardPackage(
        fixture.document, fixture.parent, StandardPackageType.aip);
    expect(result.valid, isTrue);
    final restored = await service.readStandardPackage(
        resultDirectory(fixture.parent), StandardPackageType.aip);
    expect(restored.units.map((unit) => unit.id), ['fonds', 'item']);
    expect(restored.objects.single.sha256, fixture.hash);
    expect(restored.objects.single.name, 'a.txt');
    expect(restored.objects.single.unitId, 'item');
    expect(restored.events.single.type, 'ingestion');
  });

  test('tampered payload and extra files invalidate the package', () async {
    final fixture = await _fixture();
    final service = ArchiveStandardsPackageService();
    await service.writeStandardPackage(
        fixture.document, fixture.parent, StandardPackageType.sip);
    final bundle = resultDirectory(fixture.parent);
    final object = File(p.join(bundle.path, 'data', 'objects', fixture.hash));
    object.writeAsStringSync('tampered');
    expect(
        (await service.validateStandardPackage(bundle, StandardPackageType.sip))
            .valid,
        isFalse);
    object.writeAsStringSync('payload');
    File(p.join(bundle.path, 'data', 'extra.txt')).writeAsStringSync('extra');
    final extra =
        await service.validateStandardPackage(bundle, StandardPackageType.sip);
    expect(extra.valid, isFalse);
    expect(extra.errors.join('\n'), contains('Unexpected payload'));
  });

  test('PREMIS object digest must match METS even when BagIt manifest is valid',
      () async {
    final fixture = await _fixture();
    final service = ArchiveStandardsPackageService();
    await service.writeStandardPackage(
        fixture.document, fixture.parent, StandardPackageType.aip);
    final bundle = resultDirectory(fixture.parent);
    final premis = File(p.join(bundle.path, 'data', 'metadata', 'premis.xml'));
    premis.writeAsStringSync(premis
        .readAsStringSync()
        .replaceFirst(fixture.hash, List.filled(64, '0').join()));
    final manifest = File(p.join(bundle.path, 'manifest-sha256.txt'));
    final lines = manifest.readAsLinesSync();
    for (var i = 0; i < lines.length; i++) {
      if (lines[i].endsWith('data/metadata/premis.xml')) {
        lines[i] =
            '${sha256.convert(premis.readAsBytesSync())}  data/metadata/premis.xml';
      }
    }
    manifest.writeAsStringSync('${lines.join('\n')}\n');
    final result =
        await service.validateStandardPackage(bundle, StandardPackageType.aip);
    expect(result.valid, isFalse);
    expect(result.errors.join('\n'),
        contains('PREMIS object does not match METS'));
  });

  test('unsafe manifest paths and malformed EAD are rejected', () async {
    final fixture = await _fixture();
    final service = ArchiveStandardsPackageService();
    await service.writeStandardPackage(
        fixture.document, fixture.parent, StandardPackageType.aip);
    final bundle = resultDirectory(fixture.parent);
    final manifest = File(p.join(bundle.path, 'manifest-sha256.txt'));
    manifest.writeAsStringSync(manifest
        .readAsStringSync()
        .replaceFirst('data/objects/${fixture.hash}', '../escape'));
    expect(
        (await service.validateStandardPackage(bundle, StandardPackageType.aip))
            .valid,
        isFalse);
    expect(() => parseEad('<ead xmlns="wrong"><archdesc/></ead>'),
        throwsFormatException);
  });
  test('XSD invalid EAD is rejected even when structural parsing succeeds',
      () async {
    final fixture = await _fixture();
    final service = ArchiveStandardsPackageService();
    await service.writeStandardPackage(
        fixture.document, fixture.parent, StandardPackageType.aip);
    final bundle = resultDirectory(fixture.parent);
    final ead = File(p.join(bundle.path, 'data', 'metadata', 'ead.xml'));
    ead.writeAsStringSync(ead
        .readAsStringSync()
        .replaceFirst(RegExp(r'<filedesc>.*?</filedesc>', dotAll: true), ''));
    final manifest = File(p.join(bundle.path, 'manifest-sha256.txt'));
    final lines = manifest.readAsLinesSync();
    for (var index = 0; index < lines.length; index++) {
      if (lines[index].endsWith('data/metadata/ead.xml')) {
        lines[index] =
            '${sha256.convert(ead.readAsBytesSync())}  data/metadata/ead.xml';
      }
    }
    manifest.writeAsStringSync('${lines.join('\n')}\n');
    var payloadBytes = 0;
    var payloadCount = 0;
    await for (final entity in Directory(p.join(bundle.path, 'data'))
        .list(recursive: true, followLinks: false)) {
      if (entity is File) {
        payloadBytes += await entity.length();
        payloadCount++;
      }
    }
    final oxum = '$payloadBytes.$payloadCount';
    final infoFile = File(p.join(bundle.path, 'bag-info.json'));
    final info =
        jsonDecode(infoFile.readAsStringSync()) as Map<String, dynamic>;
    info['payloadOxum'] = oxum;
    infoFile.writeAsStringSync(jsonEncode(info));
    File(p.join(bundle.path, 'bag-info.txt'))
        .writeAsStringSync('Payload-Oxum: $oxum\nPackage-Type: aip\n');
    final result =
        await service.validateStandardPackage(bundle, StandardPackageType.aip);
    expect(result.valid, isFalse,
        reason: 'errors=${result.errors} schema=${result.schemaErrors} '
            'warnings=${result.schemaWarnings} ead=${ead.readAsStringSync()}');
    expect(result.schemaValidated, isTrue,
        reason: 'errors=${result.errors} warnings=${result.schemaWarnings}');
    expect(result.formalValid, isFalse);
    expect(
        result.schemaErrors.join('\n'), contains('EAD XSD validation failed'));
  }, skip: !_xmllintAvailable());

  test('legacy PREMIS namespace remains structurally readable but uncertified',
      () async {
    final fixture = await _fixture();
    final service = ArchiveStandardsPackageService();
    await service.writeStandardPackage(
        fixture.document, fixture.parent, StandardPackageType.aip);
    final bundle = resultDirectory(fixture.parent);
    final premis = File(p.join(bundle.path, 'data', 'metadata', 'premis.xml'));
    premis.writeAsStringSync(premis
        .readAsStringSync()
        .replaceAll(
            'info:lc/xmlns/premis-v2', 'http://www.loc.gov/standards/premis/v2')
        .replaceAll(' version="2.0"', '')
        .replaceAll(' xsi:type="premis:file"', ''));
    final manifest = File(p.join(bundle.path, 'manifest-sha256.txt'));
    final lines = manifest.readAsLinesSync();
    for (var index = 0; index < lines.length; index++) {
      if (lines[index].endsWith('data/metadata/premis.xml')) {
        lines[index] =
            '${sha256.convert(premis.readAsBytesSync())}  data/metadata/premis.xml';
      }
    }
    manifest.writeAsStringSync('${lines.join('\n')}\n');
    await _refreshPayloadOxum(bundle);
    final result =
        await service.validateStandardPackage(bundle, StandardPackageType.aip);
    expect(result.valid, isTrue);
    expect(result.schemaValidated, isFalse);
    expect(result.formalValid, isFalse);
    expect(
        result.schemaWarnings.join('\n'), contains('Legacy PREMIS namespace'));
  });

  test('missing xmllint is reported as unvalidated rather than certified',
      () async {
    final fixture = await _fixture();
    final service = ArchiveStandardsPackageService(
      formalValidator:
          ArchiveFormalSchemaValidator(runner: _MissingToolRunner()),
    );
    final result = await service.writeStandardPackage(
        fixture.document, fixture.parent, StandardPackageType.aip);
    expect(result.valid, isTrue);
    expect(result.schemaValidated, isFalse);
    expect(result.formalValid, isFalse);
    expect(
        result.schemaWarnings.join('\n'), contains('xmllint is unavailable'));
  });
}

class _MissingToolRunner implements ArchiveProcessRunner {
  @override
  Future<String?> resolveExecutable(List<String> candidates) async => null;

  @override
  Future<ArchiveProcessResult> run(ArchiveProcessRequest request) async =>
      throw StateError('not implemented');
}

Future<void> _refreshPayloadOxum(Directory bundle) async {
  var payloadBytes = 0;
  var payloadCount = 0;
  await for (final entity in Directory(p.join(bundle.path, 'data'))
      .list(recursive: true, followLinks: false)) {
    if (entity is File) {
      payloadBytes += await entity.length();
      payloadCount++;
    }
  }
  final oxum = '$payloadBytes.$payloadCount';
  final infoFile = File(p.join(bundle.path, 'bag-info.json'));
  final info = jsonDecode(infoFile.readAsStringSync()) as Map<String, dynamic>;
  info['payloadOxum'] = oxum;
  infoFile.writeAsStringSync(jsonEncode(info));
  File(p.join(bundle.path, 'bag-info.txt'))
      .writeAsStringSync('Payload-Oxum: $oxum\nPackage-Type: aip\n');
}

Future<_Fixture> _fixture() async {
  final temp = await Directory.systemTemp.createTemp('a7-standards-');
  addTearDown(() => temp.delete(recursive: true));
  const contents = 'archival payload';
  final hash = sha256.convert(utf8.encode(contents)).toString();
  final source = File(p.join(temp.path, 'source', 'objects', hash))
    ..parent.createSync(recursive: true)
    ..writeAsStringSync(contents);
  final parent = Directory(p.join(temp.path, 'packages'))..createSync();
  final document = StandardArchiveDocument(
    sourcePath: p.dirname(p.dirname(source.path)),
    units: [
      StandardArchiveUnit(
        id: 'fonds',
        parentId: null,
        archiveNumber: 'F0001',
        title: '全宗',
        description: '',
        level: 'fonds',
        accessLevel: 'internal',
        createdAt: DateTime.utc(2026),
      ),
      StandardArchiveUnit(
        id: 'item',
        parentId: 'fonds',
        archiveNumber: 'F0001/000001',
        title: '件',
        description: '',
        level: 'item',
        accessLevel: 'internal',
        createdAt: DateTime.utc(2026),
      ),
    ],
    objects: [
      StandardArchiveObject(
        id: 'content-1',
        unitId: 'item',
        name: 'a.txt',
        mime: 'text/plain',
        size: utf8.encode(contents).length,
        sha256: hash,
        relativePath: 'objects/$hash',
      ),
    ],
    events: [
      StandardArchiveEvent(
        id: 'event-1',
        type: 'ingestion',
        detail: 'test',
        dateTime: DateTime.utc(2026),
      ),
    ],
  );
  return _Fixture(temp, parent, document, hash);
}

Directory resultDirectory(Directory parent) =>
    Directory(parent.listSync().single.path);

class _Fixture {
  const _Fixture(this.temp, this.parent, this.document, this.hash);

  final Directory temp;
  final Directory parent;
  final StandardArchiveDocument document;
  final String hash;
}
