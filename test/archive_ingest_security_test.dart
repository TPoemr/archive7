import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive7/core/archive/archive_format_registry.dart';
import 'package:archive7/core/archive/archive_ingest_security.dart';
import 'package:archive7/core/archive/archive_models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory root;

  setUp(() {
    root = Directory.systemTemp.createTempSync('a7-ingest-security-');
  });

  tearDown(() => root.deleteSync(recursive: true));

  test('missing ClamAV is explicitly not scanned and never clean or safe',
      () async {
    final file = File('${root.path}/note.txt')..writeAsStringSync('hello');
    final scanner = ArchiveIngestScanner(
      formatRegistry: _registry(),
      executableResolver: (_) async => null,
    );
    final result = await scanner.scanFiles([file]);

    expect(result.avAvailable, isFalse);
    expect(result.avScanned, isFalse);
    expect(result.blocked, isFalse);
    expect(result.infected, isFalse);
    expect(result.warnings.single, contains('ClamAV not scanned'));
    final assessment = result.files.single;
    expect(assessment.securityState, ArchiveSecurityState.notScanned);
    expect(assessment.avScanned, isFalse);
    expect(assessment.findings, contains(startsWith('av_not_scanned:')));
    expect(assessment.requiresReview, isTrue);
  });

  test('real batch arguments parse FOUND and infected files block', () async {
    final clean = File('${root.path}/clean.txt')..writeAsStringSync('clean');
    final infected = File('${root.path}/infected.txt')
      ..writeAsStringSync('payload');
    final calls = <List<String>>[];
    final scanner = ArchiveIngestScanner(
      formatRegistry: _registry(),
      executableResolver: (_) async => '/fake/clamscan',
      processRunner: (executable, arguments, {required timeout}) async {
        expect(executable, '/fake/clamscan');
        expect(timeout, const Duration(seconds: 30));
        calls.add(arguments);
        return ArchiveProcessResult(
          exitCode: 1,
          stdout: '${infected.absolute.path}: Eicar-Test-Signature FOUND\n',
        );
      },
    );
    final result = await scanner.scanFiles([clean, infected]);

    expect(calls, hasLength(1));
    expect(calls.single.take(2), ['--no-summary', '--infected']);
    expect(calls.single.skip(2), [clean.absolute.path, infected.absolute.path]);
    expect(result.avAvailable, isTrue);
    expect(result.avScanned, isTrue);
    expect(result.infected, isTrue);
    expect(result.blocked, isTrue);
    expect(result.files.first.securityState, ArchiveSecurityState.clean);
    expect(result.files.first.avScanned, isTrue);
    expect(result.files.last.securityState, ArchiveSecurityState.infected);
    expect(result.files.last.infected, isTrue);
    expect(result.files.last.blocked, isTrue);
    expect(result.files.last.threatNames, ['Eicar-Test-Signature']);
  });

  test('ClamAV exit zero with no FOUND is scanned but not a safety guarantee',
      () async {
    final file = File('${root.path}/clean.pdf')
      ..writeAsBytesSync([0x25, 0x50, 0x44, 0x46]);
    final scanner = ArchiveIngestScanner(
      formatRegistry: _registry(),
      executableResolver: (_) async => '/fake/clamscan',
      processRunner: (_, __, {required timeout}) async =>
          const ArchiveProcessResult(exitCode: 0),
    );
    final result = await scanner.scanFiles([file]);
    expect(result.avScanned, isTrue);
    expect(result.files.single.securityState, ArchiveSecurityState.clean);
    expect(result.files.single.infected, isFalse);
    expect(result.warnings, isEmpty);
  });

  test('timeout marks AV not scanned and fails closed', () async {
    final file = File('${root.path}/payload.bin')..writeAsBytesSync([1, 2, 3]);
    final scanner = ArchiveIngestScanner(
      formatRegistry: _registry(),
      executableResolver: (_) async => '/fake/clamscan',
      processRunner: (_, __, {required timeout}) async {
        throw TimeoutException('fake timeout');
      },
    );
    final result = await scanner.scanFiles([file]);

    expect(result.avAvailable, isTrue);
    expect(result.avScanned, isFalse);
    expect(result.files.single.avScanned, isFalse);
    expect(result.files.single.securityState, ArchiveSecurityState.failed);
    expect(result.warnings.single, contains('not scanned'));
    expect(
        result.files.single.findings, contains(startsWith('av_not_scanned:')));
  });

  test('nonzero process failure and malformed infection output are not clean',
      () async {
    final file = File('${root.path}/sample.txt')..writeAsStringSync('sample');
    final failing = ArchiveIngestScanner(
      formatRegistry: _registry(),
      executableResolver: (_) async => '/fake/clamscan',
      processRunner: (_, __, {required timeout}) async =>
          const ArchiveProcessResult(
        exitCode: 2,
        stderr: 'database unavailable',
      ),
    );
    final failed = await failing.scanFiles([file]);
    expect(failed.avScanned, isFalse);
    expect(failed.files.single.securityState, ArchiveSecurityState.failed);
    expect(failed.warnings.single, contains('database unavailable'));

    final malformed = ArchiveIngestScanner(
      formatRegistry: _registry(),
      executableResolver: (_) async => '/fake/clamscan',
      processRunner: (_, __, {required timeout}) async =>
          const ArchiveProcessResult(exitCode: 1),
    );
    final unparsed = await malformed.scanFiles([file]);
    expect(unparsed.avScanned, isFalse);
    expect(unparsed.files.single.securityState, ArchiveSecurityState.failed);
    expect(unparsed.files.single.blocked, isTrue);
    expect(unparsed.blocked, isTrue);
    expect(unparsed.infected, isFalse);
    expect(unparsed.warnings.single, contains('blocking the affected batch'));

    final unmapped = ArchiveIngestScanner(
      formatRegistry: _registry(),
      executableResolver: (_) async => '/fake/clamscan',
      processRunner: (_, __, {required timeout}) async =>
          const ArchiveProcessResult(
        exitCode: 1,
        stdout: '/some/other/path: Eicar-Test-Signature FOUND\n',
      ),
    );
    final unknownPath = await unmapped.scanFiles([file]);
    expect(unknownPath.avScanned, isFalse);
    expect(unknownPath.blocked, isTrue);
    expect(unknownPath.files.single.blocked, isTrue);
    expect(unknownPath.warnings.single, contains('could not be mapped'));
  });

  test('batches remain per-file and partial failures never mark all scanned',
      () async {
    final files = List.generate(
      3,
      (index) => File('${root.path}/$index.txt')..writeAsStringSync('$index'),
    );
    final scanner = ArchiveIngestScanner(
      formatRegistry: _registry(),
      executableResolver: (_) async => '/fake/clamscan',
      maxBatchFiles: 2,
      processRunner: (_, arguments, {required timeout}) async {
        if (arguments.contains(files.last.absolute.path)) {
          throw const ArchiveProcessException('fake crash');
        }
        return const ArchiveProcessResult(exitCode: 0);
      },
    );
    final result = await scanner.scanFiles(files);
    expect(result.avScanned, isFalse);
    expect(result.files.take(2).every((file) => file.avScanned), isTrue);
    expect(result.files.last.avScanned, isFalse);
    expect(result.files.last.securityState, ArchiveSecurityState.failed);
  });

  test('internal executable findings are retained without archive extraction',
      () async {
    final bytes = Uint8List(256)
      ..[0] = 0x4d
      ..[1] = 0x5a;
    ByteData.sublistView(bytes).setUint32(0x3c, 0x80, Endian.little);
    bytes.setRange(0x80, 0x84, [0x50, 0x45, 0, 0]);
    final executable = File('${root.path}/program.exe')
      ..writeAsBytesSync(bytes);
    final scanner = ArchiveIngestScanner(
      formatRegistry: _registry(),
      executableResolver: (_) async => null,
    );
    final result = await scanner.scanFiles([executable]);
    expect(result.files.single.identification.formatId, 'pe');
    expect(result.files.single.identification.executable, isTrue);
    expect(result.files.single.risk, ArchiveRiskLevel.high);
    expect(result.files.single.findings,
        contains(startsWith('executable_signature:')));
    expect(
        result.files.single.findings, isNot(contains(contains('extracted'))));
  });

  test('aggregate collections are immutable and empty input needs no AV',
      () async {
    final scanner = ArchiveIngestScanner(
      formatRegistry: _registry(),
      executableResolver: (_) async => throw StateError('must not resolve'),
    );
    final result = await scanner.scanFiles([]);
    expect(result.files, isEmpty);
    expect(result.avAvailable, isFalse);
    expect(result.avScanned, isFalse);
    expect(() => result.files.length = 1, throwsUnsupportedError);
    expect(() => result.warnings.add('tamper'), throwsUnsupportedError);
  });
}

ArchiveFormatRegistry _registry() => ArchiveFormatRegistry(
      executableResolver: (_) async => null,
      enableMimeRefinement: false,
    );
