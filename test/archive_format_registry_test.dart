import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive7/core/archive/archive_format_registry.dart';
import 'package:archive7/core/archive/archive_models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory root;
  late ArchiveFormatRegistry registry;

  setUp(() {
    root = Directory.systemTemp.createTempSync('a7-format-');
    registry = ArchiveFormatRegistry(
      executableResolver: (_) async => null,
      enableMimeRefinement: false,
    );
  });

  tearDown(() => root.deleteSync(recursive: true));

  test('identifies PDF and encrypted PDF from bounded magic', () async {
    final plain = await _identify(
        registry, root, 'plain.pdf', '%PDF-1.7\n1 0 obj\n'.codeUnits);
    expect(plain.formatId, 'pdf');
    expect(plain.mime, 'application/pdf');
    expect(plain.identifiedBy, 'magic');
    expect(plain.confidence, ArchiveIdentificationConfidence.high);
    expect(plain.encrypted, isFalse);

    final encrypted = await _identify(
      registry,
      root,
      'encrypted.pdf',
      '%PDF-1.7\ntrailer << /Encrypt 9 0 R >>\n'.codeUnits,
    );
    expect(encrypted.encrypted, isTrue);
    expect(encrypted.risk, ArchiveRiskLevel.high);
    expect(encrypted.findings, contains(startsWith('encrypted_pdf:')));

    final active = await _identify(
      registry,
      root,
      'active.pdf',
      '%PDF-1.7\n<< /OpenAction 3 0 R >>\n'.codeUnits,
    );
    expect(active.findings, contains(startsWith('active_content:')));
    expect(active.risk, ArchiveRiskLevel.high);
  });

  test('identifies OOXML Word, Excel, PowerPoint and OFD container subtypes',
      () async {
    final cases = {
      'word/document.xml': 'ooxml-word',
      'xl/workbook.xml': 'ooxml-excel',
      'ppt/presentation.xml': 'ooxml-powerpoint',
      'OFD.xml': 'ofd',
    };
    for (final entry in cases.entries) {
      final result = await _identify(
        registry,
        root,
        '${entry.value}.bin',
        _zip([entry.key]),
      );
      expect(result.formatId, entry.value, reason: entry.key);
      expect(result.container, isTrue);
      expect(result.identifiedBy, 'magic+zip-members');
      expect(result.confidence, ArchiveIdentificationConfidence.high);
      expect(result.findings,
          contains(startsWith('container_contents_not_inspected:')));
    }
  });

  test('labels generic ZIP and bounded OOXML subtype inference honestly',
      () async {
    final generic =
        await _identify(registry, root, 'generic.zip', _zip(['hello.txt']));
    expect(generic.formatId, 'zip');
    expect(generic.identifiedBy, 'magic');

    final inferred = await _identify(
        registry, root, 'inferred.docx', _zip(['word/styles.xml']));
    expect(inferred.formatId, 'ooxml-word');
    expect(inferred.confidence, ArchiveIdentificationConfidence.medium);

    final limitedRegistry = ArchiveFormatRegistry(
      executableResolver: (_) async => null,
      enableMimeRefinement: false,
      maxInspectionBytes: 512,
    );
    final bytes = _zip(
      ['padding.bin', 'more-padding.bin', 'word/document.xml'],
      secondSize: 4096,
    );
    final limited =
        await _identify(limitedRegistry, root, 'limited.docx', bytes);
    expect(limited.formatId, 'zip');
    expect(limited.bytesInspected, 512);
    expect(limited.findings, contains(startsWith('extension_mismatch:')));
    expect(limited.findings, contains(startsWith('zip_member_scan_limited:')));

    final wrongSubtype = await _identify(
      registry,
      root,
      'actually-excel.docx',
      _zip(['xl/workbook.xml']),
    );
    expect(wrongSubtype.formatId, 'ooxml-excel');
    expect(wrongSubtype.findings, contains(startsWith('extension_mismatch:')));
  });

  test('detects encrypted OOXML, VBA macros and OLE encrypted packages',
      () async {
    final encrypted = await _identify(
      registry,
      root,
      'protected.xlsx',
      _zip(['xl/workbook.xml'], encrypted: true),
    );
    expect(encrypted.encrypted, isTrue);
    expect(encrypted.risk, ArchiveRiskLevel.high);

    final macro = await _identify(
      registry,
      root,
      'macro.docm',
      _zip(['word/document.xml', 'word/vbaProject.bin']),
    );
    expect(macro.macros, isTrue);
    expect(macro.risk, ArchiveRiskLevel.high);

    final ole = _ole('EncryptedPackage');
    final encryptedOle = await _identify(registry, root, 'protected.docx', ole);
    expect(encryptedOle.formatId, 'office-encrypted');
    expect(encryptedOle.encrypted, isTrue);
    expect(encryptedOle.findings,
        isNot(contains(startsWith('extension_mismatch:'))));

    final legacy = await _identify(registry, root, 'legacy.doc', _ole('VBA'));
    expect(legacy.formatId, 'ole');
    expect(legacy.macros, isTrue);
  });

  test('detects extension disagreement and executable signatures', () async {
    final disguised = await _identify(
      registry,
      root,
      'not-a-document.txt',
      _pe(),
    );
    expect(disguised.formatId, 'pe');
    expect(disguised.executable, isTrue);
    expect(disguised.risk, ArchiveRiskLevel.high);
    expect(disguised.findings, contains(startsWith('extension_mismatch:')));

    final elf = await _identify(
        registry, root, 'program', [0x7f, 0x45, 0x4c, 0x46, 2, 1]);
    expect(elf.formatId, 'elf');
    final macho =
        await _identify(registry, root, 'program', [0xcf, 0xfa, 0xed, 0xfe]);
    expect(macho.formatId, 'mach-o');
    final script = await _identify(
        registry, root, 'run', '#!/usr/bin/env python3\nprint(1)\n'.codeUnits);
    expect(script.formatId, 'script');
    expect(script.risk, ArchiveRiskLevel.high);
    final extensionScript = await _identify(
      registry,
      root,
      'source.py',
      utf8.encode('print("hello")\n'),
    );
    expect(extensionScript.formatId, 'script');
    expect(extensionScript.identifiedBy, 'extension');
    expect(extensionScript.confidence, ArchiveIdentificationConfidence.low);
  });

  test('identifies common images, text, SQLite and archive signatures',
      () async {
    final cases = <String, (List<int>, String)>{
      'image.png': ([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a], 'png'),
      'photo.jpg': ([0xff, 0xd8, 0xff, 0xe0], 'jpeg'),
      'icon.gif': ([0x47, 0x49, 0x46, 0x38, 0x39, 0x61], 'gif'),
      'drawing.svg': (
        '<svg xmlns="http://www.w3.org/2000/svg"/>'.codeUnits,
        'svg'
      ),
      'database.db': ('SQLite format 3\u0000'.codeUnits, 'sqlite'),
      'archive.7z': ([0x37, 0x7a, 0xbc, 0xaf, 0x27, 0x1c], '7z'),
      'archive.rar': ([0x52, 0x61, 0x72, 0x21, 0x1a, 0x07, 0x00], 'rar'),
      'archive.gz': ([0x1f, 0x8b, 0x08], 'gzip'),
    };
    for (final entry in cases.entries) {
      final result = await _identify(registry, root, entry.key, entry.value.$1);
      expect(result.formatId, entry.value.$2, reason: entry.key);
    }
    final tar = Uint8List(512)..setRange(257, 262, 'ustar'.codeUnits);
    expect(
        (await _identify(registry, root, 'archive.tar', tar)).formatId, 'tar');

    final text = await _identify(
        registry, root, 'notes.txt', utf8.encode('Hello, 世界\n'));
    expect(text.formatId, 'text');
    expect(text.risk, ArchiveRiskLevel.low);
    final unknown =
        await _identify(registry, root, 'unknown.bin', [0, 1, 2, 0xff]);
    expect(unknown.formatId, 'unknown');
    expect(unknown.confidence, ArchiveIdentificationConfidence.none);
    expect(unknown.risk, ArchiveRiskLevel.unknown);
  });

  test('extension-only results are low confidence, not verified', () async {
    final result = await _identify(registry, root, 'fake.pdf', [1, 2, 3, 4]);
    expect(result.formatId, 'pdf');
    expect(result.identifiedBy, 'extension');
    expect(result.confidence, ArchiveIdentificationConfidence.low);
    expect(result.findings, contains(startsWith('extension_only:')));
    expect(result.risk, ArchiveRiskLevel.medium);
  });

  test('optional file MIME refinement is shell-free and bounded by arguments',
      () async {
    final unknown = File('${root.path}/mystery.dat')
      ..writeAsBytesSync([0, 1, 2, 3]);
    final calls = <List<String>>[];
    final refining = ArchiveFormatRegistry(
      executableResolver: (_) async => '/fake/file',
      processRunner: (executable, arguments, {required timeout}) async {
        expect(executable, '/fake/file');
        expect(timeout, const Duration(seconds: 5));
        calls.add(arguments);
        return const ArchiveProcessResult(
            exitCode: 0, stdout: 'application/pdf\n');
      },
    );
    final result = await refining.identify(unknown);
    expect(calls, [
      ['--mime-type', '--', unknown.path]
    ]);
    expect(result.formatId, 'pdf');
    expect(result.identifiedBy, 'file');
    expect(result.confidence, ArchiveIdentificationConfidence.medium);
  });

  test('findings are immutable and read failures remain unknown', () async {
    final file = File('${root.path}/ok.pdf')
      ..writeAsBytesSync('%PDF-1.4\n'.codeUnits);
    final result = await registry.identify(file);
    expect(() => result.findings.add('tamper'), throwsUnsupportedError);
    final missing = await registry.identify(File('${root.path}/missing.pdf'));
    expect(missing.formatId, 'unknown');
    expect(missing.identifiedBy, 'unavailable');
    expect(missing.findings.single, startsWith('identification_read_failed:'));
  });
}

Future<ArchiveFormatIdentification> _identify(
  ArchiveFormatRegistry registry,
  Directory root,
  String name,
  List<int> bytes,
) async {
  final file = File('${root.path}/$name')..writeAsBytesSync(bytes);
  return registry.identify(file);
}

List<int> _zip(List<String> names,
    {bool encrypted = false, int secondSize = 0}) {
  final bytes = BytesBuilder(copy: false);
  for (var index = 0; index < names.length; index++) {
    final name = utf8.encode(names[index]);
    final size = index == 1 ? secondSize : 0;
    final header = ByteData(30);
    header.setUint32(0, 0x04034b50, Endian.little);
    header.setUint16(4, 20, Endian.little);
    header.setUint16(6, encrypted ? 1 : 0, Endian.little);
    header.setUint32(18, size, Endian.little);
    header.setUint16(26, name.length, Endian.little);
    bytes.add(header.buffer.asUint8List());
    bytes.add(name);
    if (size > 0) bytes.add(Uint8List(size));
  }
  return bytes.takeBytes();
}

List<int> _ole(String marker) {
  final bytes = Uint8List(512);
  bytes.setRange(0, 8, [0xd0, 0xcf, 0x11, 0xe0, 0xa1, 0xb1, 0x1a, 0xe1]);
  final encoded = marker.codeUnits;
  for (var index = 0; index < encoded.length; index++) {
    bytes[128 + index * 2] = encoded[index] & 0xff;
    bytes[129 + index * 2] = encoded[index] >> 8;
  }
  return bytes;
}

List<int> _pe() {
  final bytes = Uint8List(256);
  bytes[0] = 0x4d;
  bytes[1] = 0x5a;
  ByteData.sublistView(bytes).setUint32(0x3c, 0x80, Endian.little);
  bytes.setRange(0x80, 0x84, [0x50, 0x45, 0, 0]);
  return bytes;
}
