import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive7/core/archive/archive_models.dart';
import 'package:archive7/core/archive/archive_process_runner.dart';
import 'package:archive7/core/archive/archive_transform_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  group('ArchiveTransformService', () {
    late Directory root;
    late Directory workspace;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('a7-transform-test-');
      workspace = await Directory(p.join(root.path, 'workspace')).create();
    });

    tearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });

    test('PDF generates and validates a PDF/A-2b preservation candidate',
        () async {
      final source = await _writeSource(root, 'sample.pdf', _validPdf());
      final runner = _FakeRunner(
        resolveTool: (candidates) => candidates.first,
        handle: (request) async {
          if (request.executableCandidates.single == 'veraPDF') {
            return _ok(request);
          }
          await File(_outputArgument(request)).writeAsString(_pdfFixture());
          return _ok(request);
        },
      );
      final service = ArchiveTransformService(
        runner: runner,
        ghostscript: 'gs',
        veraPdf: 'veraPDF',
      );

      final outcome = await service.transform(source, workspace);
      expect(outcome.derivatives, hasLength(1));
      final result = outcome.derivatives.single;
      expect(result.role, RepresentationRole.preservation);
      expect(result.format, 'PDF/A-2b');
      expect(result.tool, 'Ghostscript');
      expect(result.validationState, 'validated');
      expect(result.warnings, isEmpty);
      expect(result.details['hashStable'], isTrue);
      expect(result.details['sha256'], matches(RegExp(r'^[0-9a-f]{64}$')));
      expect(result.details['sizeBytes'], greaterThan(0));
      expect(await result.output.exists(), isTrue);
      expect(
          p.isWithin(workspace.resolveSymbolicLinksSync(),
              result.output.resolveSymbolicLinksSync()),
          isTrue);

      final ghostscript = runner.requests.first;
      expect(ghostscript.arguments, contains('-dSAFER'));
      expect(ghostscript.arguments, contains('-dPDFA=2'));
      expect(ghostscript.arguments, contains('-sDEVICE=pdfwrite'));
      expect(ghostscript.arguments, isNot(contains('-dNOSAFER')));
      expect(runner.requests.last.arguments,
          ['--format', 'pdfa-2b', result.output.path]);
      expect(await source.readAsBytes(), _validPdf());

      expect(() => outcome.derivatives.add(result), throwsUnsupportedError);
      expect(() => outcome.warnings.add('x'), throwsUnsupportedError);
      expect(() => result.details['x'] = 1, throwsUnsupportedError);
      expect(() => result.warnings.add('x'), throwsUnsupportedError);
    });

    test('missing veraPDF is reported honestly as not certified', () async {
      final source = await _writeSource(root, 'sample.pdf', _validPdf());
      final runner = _FakeRunner(
        resolveTool: (candidates) =>
            candidates.first == 'verapdf' ? null : candidates.first,
        handle: (request) async {
          await File(_outputArgument(request)).writeAsString(_pdfFixture());
          return _ok(request);
        },
      );
      final outcome = await ArchiveTransformService(
        runner: runner,
        ghostscript: 'gs',
        veraPdf: 'verapdf',
      ).transform(source, workspace);

      final result = outcome.derivatives.single;
      expect(result.validationState, 'generated_unvalidated');
      expect(result.warnings.join('\n'), contains('veraPDF is unavailable'));
      expect(result.warnings.join('\n'), contains('not certified'));
      expect(runner.requests, hasLength(1));
    });

    for (final extension in ['docx', 'xlsx', 'pptx']) {
      test('$extension generates a LibreOffice PDF access copy', () async {
        final source = await _writeSource(
            root, 'sample.$extension', _officePackage(extension));
        final runner = _FakeRunner(
          resolveTool: (candidates) => candidates.first,
          handle: (request) async {
            await File(p.join(_outDir(request), 'sample.pdf'))
                .writeAsString(_pdfFixture());
            return _ok(request);
          },
        );
        final outcome = await ArchiveTransformService(
          runner: runner,
          libreOffice: 'soffice',
        ).transform(source, workspace);

        final result = outcome.derivatives.single;
        expect(result.role, RepresentationRole.access);
        expect(result.format, 'PDF');
        expect(result.tool, 'LibreOffice');
        expect(result.validationState, 'generated_unvalidated');
        expect(
            result.details['sourceSha256'], matches(RegExp(r'^[0-9a-f]{64}$')));
        final arguments = runner.requests.single.arguments;
        expect(arguments, contains('--headless'));
        expect(arguments, contains('--norestore'));
        expect(
            arguments
                .any((arg) => arg.startsWith('-env:UserInstallation=file:')),
            isTrue);
        expect(arguments, contains(_pdfAccessFilter(extension)));
        expect(await source.readAsBytes(), _officePackage(extension));
      });
    }

    test('modern OOXML render failure returns a warning and leaves no job',
        () async {
      final source =
          await _writeSource(root, 'sample.docx', _officePackage('docx'));
      final runner = _FakeRunner(
        resolveTool: (candidates) => candidates.first,
        handle: (request) async {
          await File(p.join(_outDir(request), 'sample.pdf'))
              .writeAsString('partial');
          return const ArchiveProcessResult(
            executable: 'soffice',
            exitCode: 7,
            stderr: 'render failed',
          );
        },
      );
      final outcome = await ArchiveTransformService(
        runner: runner,
        libreOffice: 'soffice',
      ).transform(source, workspace);
      expect(outcome.derivatives, isEmpty);
      expect(outcome.warnings.join('\n'), contains('PDF access copy'));
      _expectNoJobs(workspace);
    });

    test('macro-containing and macro-enabled OOXML conversion is refused',
        () async {
      final runner = _FakeRunner(
        resolveTool: (candidates) => candidates.first,
        handle: (_) async => throw StateError('converter must not run'),
      );
      final service = ArchiveTransformService(
        runner: runner,
        libreOffice: 'soffice',
      );
      for (final extension in ['docm', 'docx']) {
        final source = await _writeSource(
          root,
          'macro.$extension',
          _storedZip({
            '[Content_Types].xml': utf8.encode(
                'application/vnd.ms-word.document.macroEnabled.main+xml'),
            'word/vbaProject.bin': [1, 2, 3],
          }),
        );
        final outcome = await service.transform(source, workspace);
        expect(outcome.derivatives, isEmpty);
        expect(outcome.warnings.join('\n'), contains('Macro-containing'));
        expect(outcome.warnings.join('\n'), contains('refused'));
      }
      expect(runner.requests, isEmpty);
    });

    test('legacy Office creates OOXML preservation and PDF access copies',
        () async {
      final source = await _writeSource(root, 'sample.doc', [1, 2, 3, 4]);
      final runner = _FakeRunner(
        resolveTool: (candidates) => candidates.first,
        handle: (request) async {
          final filter =
              request.arguments[request.arguments.indexOf('--convert-to') + 1];
          if (filter.startsWith('docx:')) {
            await File(p.join(_outDir(request), 'sample.docx'))
                .writeAsBytes(_officePackage('docx'));
          } else {
            await File(p.join(_outDir(request), 'sample.pdf'))
                .writeAsString(_pdfFixture());
          }
          return _ok(request);
        },
      );
      final outcome = await ArchiveTransformService(
        runner: runner,
        libreOffice: 'soffice',
      ).transform(source, workspace);

      expect(outcome.derivatives, hasLength(2));
      final preservation = outcome.derivatives[0];
      final access = outcome.derivatives[1];
      expect(preservation.role, RepresentationRole.preservation);
      expect(preservation.format, 'OOXML');
      expect(access.role, RepresentationRole.access);
      expect(access.format, 'PDF');
      expect(runner.requests, hasLength(2));
      expect(runner.requests.last.arguments.last, preservation.output.path);
      expect(runner.requests.last.arguments, contains('pdf:writer_pdf_Export'));
      expect(await preservation.output.exists(), isTrue);
      expect(await access.output.exists(), isTrue);
    });

    test('legacy preservation survives optional PDF failure without partials',
        () async {
      final source = await _writeSource(root, 'sample.xls', [1, 2, 3, 4]);
      final runner = _FakeRunner(
        resolveTool: (candidates) => candidates.first,
        handle: (request) async {
          final filter =
              request.arguments[request.arguments.indexOf('--convert-to') + 1];
          if (filter.startsWith('xlsx:')) {
            await File(p.join(_outDir(request), 'sample.xlsx'))
                .writeAsBytes(_officePackage('xlsx'));
            return _ok(request);
          }
          await File(p.join(_outDir(request), 'sample.pdf'))
              .writeAsString('partial');
          return const ArchiveProcessResult(
            executable: 'soffice',
            exitCode: 7,
            stderr: 'render failed',
          );
        },
      );
      final outcome = await ArchiveTransformService(
        runner: runner,
        libreOffice: 'soffice',
      ).transform(source, workspace);

      expect(outcome.derivatives, hasLength(1));
      expect(outcome.derivatives.single.format, 'OOXML');
      expect(outcome.warnings.join('\n'), contains('PDF access copy'));
      expect(
          File(p.join(
                  outcome.derivatives.single.output.parent.path, 'sample.pdf'))
              .existsSync(),
          isFalse);
    });

    test('failed process output is deleted', () async {
      final source = await _writeSource(root, 'sample.pdf', _validPdf());
      final runner = _FakeRunner(
        resolveTool: (candidates) => candidates.first,
        handle: (request) async {
          await File(_outputArgument(request)).writeAsString('partial');
          return const ArchiveProcessResult(
            executable: 'gs',
            exitCode: 9,
            stderr: 'bad PDF',
          );
        },
      );
      await expectLater(
        ArchiveTransformService(runner: runner, ghostscript: 'gs')
            .transform(source, workspace),
        throwsA(isA<ArchiveToolExecutionException>()),
      );
      _expectNoJobs(workspace);
    });

    test('empty successful output fails size validation and is deleted',
        () async {
      final source = await _writeSource(root, 'sample.pdf', _validPdf());
      final runner = _FakeRunner(
        resolveTool: (candidates) => candidates.first,
        handle: (request) async {
          await File(_outputArgument(request)).writeAsBytes(const []);
          return _ok(request);
        },
      );
      await expectLater(
        ArchiveTransformService(runner: runner, ghostscript: 'gs')
            .transform(source, workspace),
        throwsA(isA<ArchiveOutputValidationException>()),
      );
      _expectNoJobs(workspace);
    });

    test('validator mutation fails hash stability and removes the derivative',
        () async {
      final source = await _writeSource(root, 'sample.pdf', _validPdf());
      final runner = _FakeRunner(
        resolveTool: (candidates) => candidates.first,
        handle: (request) async {
          if (request.executableCandidates.single == 'veraPDF') {
            await File(request.arguments.last).writeAsString('tampered');
            return _ok(request);
          }
          await File(_outputArgument(request)).writeAsString(_pdfFixture());
          return _ok(request);
        },
      );
      await expectLater(
        ArchiveTransformService(
          runner: runner,
          ghostscript: 'gs',
          veraPdf: 'veraPDF',
        ).transform(source, workspace),
        throwsA(isA<ArchiveOutputValidationException>()),
      );
      _expectNoJobs(workspace);
    });

    test('timeout and pre-cancellation remove temporary outputs', () async {
      final source = await _writeSource(root, 'sample.pdf', _validPdf());
      final timeoutRunner = _FakeRunner(
        resolveTool: (candidates) => candidates.first,
        handle: (request) async {
          await File(_outputArgument(request)).writeAsString('partial');
          return const ArchiveProcessResult(
            executable: 'gs',
            exitCode: -1,
            timedOut: true,
          );
        },
      );
      await expectLater(
        ArchiveTransformService(runner: timeoutRunner, ghostscript: 'gs')
            .transform(source, workspace),
        throwsA(isA<ArchiveTransformTimeoutException>()),
      );
      _expectNoJobs(workspace);

      final cancelRunner = _FakeRunner(
        resolveTool: (candidates) => candidates.first,
        handle: (_) async => throw StateError('cancelled job must not run'),
      );
      await expectLater(
        ArchiveTransformService(runner: cancelRunner, ghostscript: 'gs')
            .transform(source, workspace, isCancelled: () => true),
        throwsA(isA<ArchiveTransformCancelledException>()),
      );
      expect(cancelRunner.requests, isEmpty);
      _expectNoJobs(workspace);
    });

    test('output directory path escape cannot delete an outside file',
        () async {
      final source = await _writeSource(root, 'sample.pdf', _validPdf());
      final outside = await Directory(p.join(root.path, 'outside')).create();
      File? escaped;
      final runner = _FakeRunner(
        resolveTool: (candidates) => candidates.first,
        handle: (request) async {
          final expected = _outputArgument(request);
          final outputDirectory = Directory(p.dirname(expected));
          await outputDirectory.delete(recursive: true);
          await Link(outputDirectory.path).create(outside.path);
          final output = File(expected);
          escaped = File(p.join(outside.path, p.basename(expected)));
          await output.writeAsString(_pdfFixture());
          return _ok(request);
        },
      );
      await expectLater(
        ArchiveTransformService(runner: runner, ghostscript: 'gs')
            .transform(source, workspace),
        throwsA(isA<ArchiveOutputValidationException>()),
      );
      expect(escaped, isNotNull);
      expect(await escaped!.exists(), isTrue);
      expect(await escaped!.readAsString(), _pdfFixture());
      _expectNoJobs(workspace);
    });

    test('OFD and unknown formats produce warnings without fabricated files',
        () async {
      final runner = _FakeRunner(
        resolveTool: (candidates) => candidates.first,
        handle: (_) async => throw StateError('unsupported input must not run'),
      );
      final service = ArchiveTransformService(runner: runner);
      for (final name in ['sample.ofd', 'sample.unknown']) {
        final source = await _writeSource(root, name, [1, 2, 3]);
        final outcome = await service.transform(source, workspace);
        expect(outcome.derivatives, isEmpty);
        expect(outcome.warnings.join('\n'), contains('no derivative'));
        expect(outcome.warnings.join('\n'), contains('alias the original'));
      }
      expect(runner.requests, isEmpty);
      _expectNoJobs(workspace);
    });

    test('real Ghostscript smoke test with a dependency-free valid PDF',
        () async {
      final runner = BundledArchiveProcessRunner();
      final ghostscript = await runner.resolveExecutable(['gs']);
      if (ghostscript == null) {
        markTestSkipped('Ghostscript is not installed');
        return;
      }
      final source = await _writeSource(root, 'smoke.pdf', _validPdf());
      final outcome = await ArchiveTransformService(
        runner: runner,
        ghostscript: ghostscript,
        veraPdf: '',
        commandTimeout: const Duration(seconds: 30),
      ).transform(source, workspace);
      final result = outcome.derivatives.single;
      expect(result.validationState, 'generated_unvalidated');
      expect(result.warnings.join('\n'), contains('not certified'));
      expect(await result.output.length(), greaterThan(100));
      final header = await result.output.openRead().first;
      expect(
          utf8.decode(header.take(5).toList(), allowMalformed: true), '%PDF-');
    });
  });

  group('BundledArchiveProcessRunner', () {
    late Directory root;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('a7-runner-test-');
    });

    tearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });

    test('resolves a regular executable and passes arguments without a shell',
        () async {
      final script = await _script(root, 'fake-tool', r'''
#!/bin/sh
printf '%s\n' "$@" > "$1"
''');
      final marker = File(p.join(root.path, 'args.txt'));
      final injected = File(p.join(root.path, 'injected'));
      final runner = BundledArchiveProcessRunner();
      expect(await runner.resolveExecutable([script.path]),
          script.resolveSymbolicLinksSync());
      final result = await runner.run(ArchiveProcessRequest(
        executableCandidates: [script.path],
        arguments: [marker.path, 'alpha; touch ${injected.path}', 'two words'],
      ));
      expect(result.succeeded, isTrue);
      expect(await marker.readAsLines(),
          [marker.path, 'alpha; touch ${injected.path}', 'two words']);
      expect(await injected.exists(), isFalse);
    });

    test('rejects links and directories and falls back to a safe candidate',
        () async {
      final script = await _script(root, 'fake-tool', '#!/bin/sh\nexit 0\n');
      final link = Link(p.join(root.path, 'linked-tool'));
      await link.create(script.path);
      final directory =
          await Directory(p.join(root.path, 'not-a-tool')).create();
      final runner = BundledArchiveProcessRunner();
      expect(await runner.resolveExecutable([link.path]), isNull);
      expect(await runner.resolveExecutable([directory.path]), isNull);
      expect(await runner.resolveExecutable([link.path, script.path]),
          script.resolveSymbolicLinksSync());
      await expectLater(
        runner.run(ArchiveProcessRequest(
            executableCandidates: [link.path], arguments: const [])),
        throwsA(isA<ArchiveProcessException>()),
      );
    });

    test('uses bundled environment overrides and a private cleaned workdir',
        () async {
      final script = await _script(root, 'fake-tool', r'''
#!/bin/sh
pwd > "$1"
printf '%s' "$A7_BUNDLED" > "$2"
printf '%s' "$A7_OVERRIDE" > "$3"
stat -c %a . > "$4"
''');
      final parent = await Directory(p.join(root.path, 'work-parent')).create();
      final cwd = File(p.join(root.path, 'cwd.txt'));
      final bundled = File(p.join(root.path, 'bundled.txt'));
      final override = File(p.join(root.path, 'override.txt'));
      final mode = File(p.join(root.path, 'mode.txt'));
      final result = await BundledArchiveProcessRunner(
        environmentProvider: () => {'A7_BUNDLED': 'yes', 'A7_OVERRIDE': 'no'},
      ).run(ArchiveProcessRequest(
        executableCandidates: [script.path],
        arguments: [cwd.path, bundled.path, override.path, mode.path],
        workingDirectoryParent: parent,
        environment: {'A7_OVERRIDE': 'yes'},
      ));
      expect(result.succeeded, isTrue);
      expect(await bundled.readAsString(), 'yes');
      expect(await override.readAsString(), 'yes');
      expect((await mode.readAsString()).trim(), '700');
      expect(await cwd.readAsString(), isNot(parent.path));
      expect(await parent.list().toList(), isEmpty);
    });

    test('times out, kills the process, and cleans its private workdir',
        () async {
      final script =
          await _script(root, 'hang', '#!/bin/sh\nwhile :; do :; done\n');
      final parent = await Directory(p.join(root.path, 'work-parent')).create();
      final result = await BundledArchiveProcessRunner(
        terminationGrace: const Duration(milliseconds: 50),
      ).run(ArchiveProcessRequest(
        executableCandidates: [script.path],
        arguments: const [],
        workingDirectoryParent: parent,
        timeout: const Duration(milliseconds: 100),
      ));
      expect(result.timedOut, isTrue);
      expect(result.succeeded, isFalse);
      expect(await parent.list().toList(), isEmpty);
    });

    test('active cancellation stops the process and cleans up', () async {
      final marker = File(p.join(root.path, 'started'));
      final script = await _script(root, 'hang', r'''
#!/bin/sh
printf started > "$1"
while :; do :; done
''');
      final parent = await Directory(p.join(root.path, 'work-parent')).create();
      var cancelled = false;
      final future = BundledArchiveProcessRunner(
        terminationGrace: const Duration(milliseconds: 50),
      ).run(ArchiveProcessRequest(
        executableCandidates: [script.path],
        arguments: [marker.path],
        workingDirectoryParent: parent,
        isCancelled: () => cancelled,
      ));
      await _waitForFile(marker);
      cancelled = true;
      final result = await future.timeout(const Duration(seconds: 3));
      expect(result.cancelled, isTrue);
      expect(result.succeeded, isFalse);
      expect(await parent.list().toList(), isEmpty);
    });

    test('bounds both stdout and stderr while draining and stopping the tool',
        () async {
      final script = await _script(root, 'noisy', r'''
#!/bin/sh
i=0
while [ "$i" -lt 2000 ]; do
  printf '0123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789\n'
  printf 'abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyz\n' >&2
  i=$((i + 1))
done
''');
      final parent = await Directory(p.join(root.path, 'work-parent')).create();
      final result = await BundledArchiveProcessRunner(
        terminationGrace: const Duration(milliseconds: 50),
      ).run(ArchiveProcessRequest(
        executableCandidates: [script.path],
        arguments: const [],
        workingDirectoryParent: parent,
        maxOutputBytes: 128,
        timeout: const Duration(seconds: 5),
      ));
      expect(result.outputTruncated, isTrue);
      expect(result.stdout.length, lessThanOrEqualTo(128));
      expect(result.stderr.length, lessThanOrEqualTo(128));
      expect(result.succeeded, isFalse);
      expect(await parent.list().toList(), isEmpty);
    });
  }, skip: Platform.isWindows ? 'POSIX fake executables' : false);
}

class _FakeRunner implements ArchiveProcessRunner {
  _FakeRunner({required this.resolveTool, required this.handle});

  final String? Function(List<String>) resolveTool;
  final Future<ArchiveProcessResult> Function(ArchiveProcessRequest) handle;
  final List<ArchiveProcessRequest> requests = [];

  @override
  Future<String?> resolveExecutable(List<String> candidates) async =>
      resolveTool(candidates);

  @override
  Future<ArchiveProcessResult> run(ArchiveProcessRequest request) async {
    requests.add(request);
    return handle(request);
  }
}

ArchiveProcessResult _ok(ArchiveProcessRequest request) => ArchiveProcessResult(
      executable: request.executableCandidates.first,
      exitCode: 0,
    );

String _outputArgument(ArchiveProcessRequest request) => request.arguments
    .firstWhere((argument) => argument.startsWith('-sOutputFile='))
    .substring('-sOutputFile='.length);

String _outDir(ArchiveProcessRequest request) =>
    request.arguments[request.arguments.indexOf('--outdir') + 1];

String _pdfAccessFilter(String extension) => switch (extension) {
      'doc' || 'docx' => 'pdf:writer_pdf_Export',
      'xls' || 'xlsx' => 'pdf:calc_pdf_Export',
      'ppt' || 'pptx' => 'pdf:impress_pdf_Export',
      _ => throw ArgumentError(extension),
    };

void _expectNoJobs(Directory workspace) {
  expect(
    workspace.listSync(followLinks: false).where(
        (entity) => p.basename(entity.path).startsWith('.archive7-transform-')),
    isEmpty,
  );
}

Future<File> _writeSource(Directory root, String name, List<int> bytes) async =>
    File(p.join(root.path, name))..writeAsBytesSync(bytes);

Future<File> _script(Directory root, String name, String source) async {
  final file = File(p.join(root.path, name));
  await file.writeAsString(source);
  final chmod =
      await Process.run('chmod', ['700', file.path], runInShell: false);
  if (chmod.exitCode != 0) throw StateError('chmod failed: ${chmod.stderr}');
  return file;
}

Future<void> _waitForFile(File file) async {
  for (var attempt = 0; attempt < 300; attempt++) {
    if (await file.exists()) return;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  throw StateError('fake process did not start');
}

String _pdfFixture() => '%PDF-1.7\n1 0 obj\n<<>>\nendobj\n%%EOF\n';

List<int> _officePackage(String extension) {
  final contentType = switch (extension) {
    'docx' =>
      'application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml',
    'xlsx' =>
      'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml',
    'pptx' =>
      'application/vnd.openxmlformats-officedocument.presentationml.presentation.main+xml',
    _ => throw ArgumentError(extension),
  };
  return _storedZip({
    '[Content_Types].xml': utf8.encode(
        '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
        '<Override PartName="/main.xml" ContentType="$contentType"/>'
        '</Types>'),
    'main.xml': utf8.encode('<root>fixture</root>'),
  });
}

/// Builds a small, valid PDF with a catalog, page, font, content stream and
/// correct xref offsets. No PDF package or external fixture is required.
List<int> _validPdf() {
  const content = 'BT /F1 12 Tf 10 36 Td (Archive 7) Tj ET\n';
  final objects = [
    '<< /Type /Catalog /Pages 2 0 R >>',
    '<< /Type /Pages /Kids [3 0 R] /Count 1 >>',
    '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 72 72] '
        '/Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>',
    '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>',
    '<< /Length ${content.length} >>\nstream\n$content\nendstream',
  ];
  final bytes = BytesBuilder();
  bytes.add(latin1.encode('%PDF-1.4\n%âãÏÓ\n'));
  final offsets = <int>[];
  for (var index = 0; index < objects.length; index++) {
    offsets.add(bytes.length);
    bytes.add(utf8.encode('${index + 1} 0 obj\n${objects[index]}\nendobj\n'));
  }
  final xref = bytes.length;
  bytes.add(utf8.encode('xref\n0 ${objects.length + 1}\n'));
  bytes.add(utf8.encode('0000000000 65535 f \n'));
  for (final offset in offsets) {
    bytes.add(utf8.encode('${offset.toString().padLeft(10, '0')} 00000 n \n'));
  }
  bytes.add(
      utf8.encode('trailer\n<< /Size ${objects.length + 1} /Root 1 0 R >>\n'
          'startxref\n$xref\n%%EOF\n'));
  return bytes.takeBytes();
}

/// Minimal stored-entry ZIP writer used only for OOXML test fixtures.
List<int> _storedZip(Map<String, List<int>> entries) {
  final local = BytesBuilder();
  final central = BytesBuilder();
  for (final entry in entries.entries) {
    final name = utf8.encode(entry.key);
    final data = entry.value;
    final crc = _crc32(data);
    final offset = local.length;
    final header = ByteData(30)
      ..setUint32(0, 0x04034b50, Endian.little)
      ..setUint16(4, 20, Endian.little)
      ..setUint16(6, 0x0800, Endian.little)
      ..setUint16(8, 0, Endian.little)
      ..setUint32(14, crc, Endian.little)
      ..setUint32(18, data.length, Endian.little)
      ..setUint32(22, data.length, Endian.little)
      ..setUint16(26, name.length, Endian.little);
    local
      ..add(header.buffer.asUint8List())
      ..add(name)
      ..add(data);
    final directory = ByteData(46)
      ..setUint32(0, 0x02014b50, Endian.little)
      ..setUint16(4, 20, Endian.little)
      ..setUint16(6, 20, Endian.little)
      ..setUint16(8, 0x0800, Endian.little)
      ..setUint16(10, 0, Endian.little)
      ..setUint32(16, crc, Endian.little)
      ..setUint32(20, data.length, Endian.little)
      ..setUint32(24, data.length, Endian.little)
      ..setUint16(28, name.length, Endian.little)
      ..setUint32(42, offset, Endian.little);
    central
      ..add(directory.buffer.asUint8List())
      ..add(name);
  }
  final end = ByteData(22)
    ..setUint32(0, 0x06054b50, Endian.little)
    ..setUint16(8, entries.length, Endian.little)
    ..setUint16(10, entries.length, Endian.little)
    ..setUint32(12, central.length, Endian.little)
    ..setUint32(16, local.length, Endian.little);
  return (BytesBuilder()
        ..add(local.takeBytes())
        ..add(central.takeBytes())
        ..add(end.buffer.asUint8List()))
      .takeBytes();
}

int _crc32(List<int> bytes) {
  var crc = 0xffffffff;
  for (final byte in bytes) {
    crc ^= byte;
    for (var bit = 0; bit < 8; bit++) {
      crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xedb88320 : crc >> 1;
    }
  }
  return crc ^ 0xffffffff;
}
