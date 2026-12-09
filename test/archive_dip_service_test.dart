import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive7/core/archive/archive_database.dart';
import 'package:archive7/core/archive/archive_dip_service.dart';
import 'package:archive7/core/archive/archive_models.dart';
import 'package:archive7/core/archive/archive_process_runner.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  group('ArchiveDipService access', () {
    late Directory root;
    late ArchiveDatabase database;
    late ArchiveDipService service;
    late String unitId;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('a7-dip-test-');
      database = ArchiveDatabase(root);
      await database.open();
      final organization = database.ensureOrganization('Test archive');
      final repository = database.ensureDefaultRepository();
      database.insertAccession(Accession(
        id: 'accession',
        repositoryId: repository.id,
        title: 'Accession',
        source: 'test',
        status: AccessionStatus.accepted,
        createdAt: DateTime.utc(2026),
        createdBy: 'requester',
      ));
      database.insertUnit(ArchivalUnit(
        id: 'unit',
        repositoryId: repository.id,
        accessionId: 'accession',
        parentId: null,
        level: ArchivalLevel.fonds,
        archiveNumber: 'A1',
        title: 'Unit',
        description: 'Test unit',
        accessLevel: AccessLevel.internal,
        createdAt: DateTime.utc(2026),
      ));
      unitId = database.unitsFor(organization.id).single.id;
      service = ArchiveDipService(database: database, root: root);
    });

    tearDown(() async {
      await database.close();
      await root.delete(recursive: true);
    });

    test('validates request fields and active units', () async {
      await expectLater(service.requestAccess(unitId, 'requester', '   '),
          throwsArgumentError);
      await expectLater(
        service.requestAccess(unitId, 'requester', 'Research',
            expiresAt:
                DateTime.now().toUtc().subtract(const Duration(seconds: 1))),
        throwsArgumentError,
      );
      await expectLater(
          service.requestAccess('missing', 'requester', 'Research'),
          throwsStateError);
      database.markUnitDisposed(unitId, 'disposition', DateTime.now().toUtc());
      await expectLater(service.requestAccess(unitId, 'requester', 'Research'),
          throwsStateError);
      expect(database.dipAccessRequests(), isEmpty);
    });

    test('approves, rejects and revokes with actor audit records', () async {
      final reviewer = database.ensureOperator('Reviewer', ArchiveRole.admin);
      final expiry = DateTime.now().toUtc().add(const Duration(days: 1));
      final approvedRequest = await service.requestAccess(
        unitId,
        'requester',
        'Research use',
        watermark: 'CONFIDENTIAL',
        expiresAt: expiry,
      );
      expect(approvedRequest.status, DipAccessStatus.requested);
      expect(database.dipAccessRequestById(approvedRequest.id)!.watermark,
          'CONFIDENTIAL');
      final approved =
          await service.approveAccess(approvedRequest.id, reviewer.id);
      expect(approved.status, DipAccessStatus.approved);
      expect(approved.approvedBy, reviewer.id);
      final approval = database.auditFor(approvedRequest.id).single;
      expect(approval.action, 'dip.access.approve');
      expect(approval.actor, reviewer.id);
      expect(jsonDecode(approval.payloadJson)['actorName'], 'Reviewer');

      final rejectedRequest =
          await service.requestAccess(unitId, 'requester', 'Other use');
      final rejected = await service.rejectAccess(
          rejectedRequest.id, 'Reviewer', 'Purpose is not permitted');
      expect(rejected.status, DipAccessStatus.rejected);
      expect(rejected.rejectedReason, 'Purpose is not permitted');
      expect(database.auditFor(rejectedRequest.id).single.action,
          'dip.access.reject');

      final revoked =
          await service.revokeAccess(approvedRequest.id, 'Reviewer');
      expect(revoked.status, DipAccessStatus.revoked);
      final audits = database.auditFor(approvedRequest.id);
      expect(audits.map((event) => event.action),
          containsAll(['dip.access.approve', 'dip.access.revoke']));
      await expectLater(service.approveAccess(rejectedRequest.id, 'Reviewer'),
          throwsStateError);
      await expectLater(
          service.rejectAccess(approvedRequest.id, 'Reviewer', 'reason'),
          throwsStateError);
    });

    test('requires an approved, non-revoked, unexpired package request',
        () async {
      Future<ArchivePackage> packageFor(
        DipAccessRequest request, {
        DateTime? revokedAt,
      }) async {
        database.insertPackage(ArchivePackage(
          id: 'package-${request.id}',
          accessionId: 'accession',
          type: ArchivePackageType.dip,
          rootPath: p.join(root.path, 'packages', request.id),
          manifestPath:
              p.join(root.path, 'packages', request.id, 'manifest.json'),
          status: ArchiveJobStatus.completed,
          createdAt: DateTime.now().toUtc(),
          accessRequestId: request.id,
          revokedAt: revokedAt,
        ));
        return database.packageById('package-${request.id}');
      }

      final expiry = DateTime.now().toUtc().add(const Duration(hours: 1));
      final request = await service
          .requestAccess(unitId, 'requester', 'Research', expiresAt: expiry);
      final pending = await packageFor(request);
      expect(service.isPackageAccessible(pending.id), isFalse);
      await service.approveAccess(request.id, 'Reviewer');
      expect(service.isPackageAccessible(pending.id), isTrue);
      expect(service.isPackageAccessible(pending.id, now: expiry), isTrue);
      expect(
          service.isPackageAccessible(pending.id,
              now: expiry.add(const Duration(microseconds: 1))),
          isFalse);
      expect(database.dipAccessRequestById(request.id)!.status,
          DipAccessStatus.expired);
      expect(service.isPackageAccessible('missing'), isFalse);
      database.insertPackage(ArchivePackage(
        id: 'unlinked-package',
        accessionId: 'accession',
        type: ArchivePackageType.dip,
        rootPath: p.join(root.path, 'unlinked'),
        manifestPath: p.join(root.path, 'unlinked', 'manifest.json'),
        status: ArchiveJobStatus.completed,
        createdAt: DateTime.now().toUtc(),
      ));
      expect(service.isPackageAccessible('unlinked-package'), isFalse);

      final packageRequest = await service
          .requestAccess(unitId, 'requester', 'Research', expiresAt: expiry);
      await service.approveAccess(packageRequest.id, 'Reviewer');
      final linked = await packageFor(packageRequest);
      database.insertMetadata(ArchiveMetadata(
        id: 'package-expiry',
        subjectType: 'package',
        subjectId: linked.id,
        schemaVersion: '1',
        key: 'expiresAt',
        value: expiry.toIso8601String(),
      ));
      expect(service.isPackageAccessible(linked.id, now: expiry), isTrue);
      expect(
          service.isPackageAccessible(linked.id,
              now: expiry.add(const Duration(microseconds: 1))),
          isFalse);

      final revokedRequest = await service
          .requestAccess(unitId, 'requester', 'Research', expiresAt: expiry);
      await service.approveAccess(revokedRequest.id, 'Reviewer');
      final revoked =
          await packageFor(revokedRequest, revokedAt: DateTime.now().toUtc());
      expect(service.isPackageAccessible(revoked.id), isFalse);
    });
  });

  group('ArchiveDipService watermarking', () {
    late Directory root;
    late Directory workspace;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('a7-dip-file-test-');
      workspace = await Directory(p.join(root.path, 'workspace')).create();
    });

    tearDown(() async {
      await root.delete(recursive: true);
    });

    test('PDF uses safe Ghostscript argument arrays', () async {
      final source = await _write(root, 'source.pdf', _pdfFixture());
      final runner = _FakeRunner(handle: (request) async {
        final output = request.arguments
            .singleWhere((argument) => argument.startsWith('-sOutputFile='))
            .substring('-sOutputFile='.length);
        await File(output).writeAsBytes([
          ..._pdfFixture(),
          ...utf8.encode('% watermarked copy\n'),
        ]);
        return _success(request);
      });
      final service = ArchiveDipService(
        database: ArchiveDatabase(root),
        root: root,
        runner: runner,
      );
      final result = await service.watermarkFile(
          source, 'CONFIDENTIAL (approved) \\ overlay', workspace);
      final request = runner.requests.single;
      expect(request.executableCandidates.single, 'gs');
      expect(request.arguments, contains('-dSAFER'));
      expect(request.arguments, contains('-dBATCH'));
      expect(request.arguments, contains('-dNOPAUSE'));
      expect(request.arguments, isNot(contains('-dNOSAFER')));
      expect(request.arguments.where((argument) => argument == source.path),
          hasLength(1));
      expect(request.arguments.join(' '), isNot(contains('; touch')));
      expect(request.arguments[request.arguments.indexOf('-c') + 1],
          contains(r'\103\117\116\106'));
      expect(result.sha256, matches(RegExp(r'^[0-9a-f]{64}$')));
      expect(result.sizeBytes, greaterThan(0));
      expect(p.isWithin(workspace.path, result.output.path), isTrue);
      expect(await source.readAsBytes(), _pdfFixture());
    });

    test('text output contains banner bytes and a matching SHA-256', () async {
      final original = utf8.encode('Original archive text\nSecond line\n');
      final source = await _write(root, 'source.txt', original);
      final service = ArchiveDipService(
        database: ArchiveDatabase(root),
        root: root,
        runner: _FakeRunner(),
      );
      final result =
          await service.watermarkFile(source, 'RESEARCH ONLY', workspace);
      final bytes = await result.output.readAsBytes();
      const banner =
          '========================================================================\n'
          'DIP WATERMARK: RESEARCH ONLY\n'
          '========================================================================\n';
      expect(utf8.decode(bytes), '$banner${utf8.decode(original)}');
      expect(result.sha256, sha256.convert(bytes).toString());
      expect(result.sizeBytes, bytes.length);
      expect(await source.readAsBytes(), original);
    });

    test('images use ffmpeg drawtext with a private text file', () async {
      final source = await _write(root, 'source.png', [137, 80, 78, 71, 13]);
      final runner = _FakeRunner(handle: (request) async {
        expect(request.executableCandidates.single, 'ffmpeg');
        expect(request.arguments, contains('-nostdin'));
        final filter = request.arguments[request.arguments.indexOf('-vf') + 1];
        expect(filter, contains('drawtext=textfile='));
        expect(filter, contains('x=(w-text_w)/2'));
        final textPath = filter
            .substring(
                'drawtext=textfile='.length, filter.indexOf(':fontcolor='))
            .replaceAll(r'\:', ':')
            .replaceAll(r'\,', ',')
            .replaceAll(r'\[', '[')
            .replaceAll(r'\]', ']')
            .replaceAll(r"\'", "'")
            .replaceAll(r'\\', r'\');
        expect(await File(textPath).readAsString(), 'CONFIDENTIAL');
        await File(request.arguments.last).writeAsBytes([137, 80, 78, 71, 1]);
        return _success(request);
      });
      final result = await ArchiveDipService(
        database: ArchiveDatabase(root),
        root: root,
        runner: runner,
      ).watermarkFile(source, 'CONFIDENTIAL', workspace);
      expect(p.extension(result.output.path), '.png');
      expect(await source.readAsBytes(), [137, 80, 78, 71, 13]);
    });

    test('Office converts to PDF before applying the Ghostscript overlay',
        () async {
      final source = await _write(root, 'source.docx', [80, 75, 3, 4]);
      final runner = _FakeRunner(handle: (request) async {
        if (request.executableCandidates.single == 'soffice') {
          expect(request.arguments, contains('--convert-to'));
          expect(request.arguments, contains('pdf:writer_pdf_Export'));
          final outdir =
              request.arguments[request.arguments.indexOf('--outdir') + 1];
          await File(p.join(outdir, 'source.pdf')).writeAsBytes(_pdfFixture());
        } else {
          expect(request.executableCandidates.single, 'gs');
          expect(request.arguments, contains('-dSAFER'));
          final output = request.arguments
              .singleWhere((argument) => argument.startsWith('-sOutputFile='))
              .substring('-sOutputFile='.length);
          await File(output).writeAsBytes([
            ..._pdfFixture(),
            ...utf8.encode('% watermarked office copy\n'),
          ]);
        }
        return _success(request);
      });
      final result = await ArchiveDipService(
        database: ArchiveDatabase(root),
        root: root,
        runner: runner,
      ).watermarkFile(source, 'CONFIDENTIAL', workspace);
      expect(runner.requests, hasLength(2));
      expect(p.extension(result.output.path), '.pdf');
      expect(await source.readAsBytes(), [80, 75, 3, 4]);
    });

    test('unsupported binary fails without producing a copy', () async {
      final source = await _write(root, 'source.exe', [0, 1, 2, 3, 255]);
      final runner = _FakeRunner();
      final service = ArchiveDipService(
        database: ArchiveDatabase(root),
        root: root,
        runner: runner,
      );
      await expectLater(
          service.watermarkFile(source, 'CONFIDENTIAL', workspace),
          throwsUnsupportedError);
      expect(runner.requests, isEmpty);
      expect(await workspace.list().toList(), isEmpty);
    });

    test('rejects workspace escape and tool output symlink escape', () async {
      final source = await _write(root, 'source.txt', utf8.encode('text'));
      final service = ArchiveDipService(
        database: ArchiveDatabase(root),
        root: root,
        runner: _FakeRunner(),
      );
      final outside = await Directory.systemTemp.createTemp('a7-dip-outside-');
      addTearDown(() => outside.delete(recursive: true));
      await expectLater(service.watermarkFile(source, 'CONFIDENTIAL', outside),
          throwsA(isA<ArchiveDipException>()));

      final pdf = await _write(root, 'source.pdf', _pdfFixture());
      final escapingRunner = _FakeRunner(handle: (request) async {
        final output = File(request.arguments
            .singleWhere((argument) => argument.startsWith('-sOutputFile='))
            .substring('-sOutputFile='.length));
        await output.parent.delete(recursive: true);
        await Link(output.parent.path).create(outside.path);
        await output.writeAsBytes(_pdfFixture());
        return _success(request);
      });
      final escapingService = ArchiveDipService(
        database: ArchiveDatabase(root),
        root: root,
        runner: escapingRunner,
      );
      await expectLater(
          escapingService.watermarkFile(pdf, 'CONFIDENTIAL', workspace),
          throwsA(isA<ArchiveDipException>()));
      expect(await workspace.list().toList(), isEmpty);
    });

    test('real Ghostscript smoke renders a visible watermark when available',
        () async {
      final runner = BundledArchiveProcessRunner();
      if (await runner.resolveExecutable(
              const ['gs', 'gswin64c.exe', 'gswin32c.exe']) ==
          null) {
        markTestSkipped('Ghostscript is unavailable');
        return;
      }
      final source = await _write(root, 'source.pdf', _pdfFixture());
      final service = ArchiveDipService(
        database: ArchiveDatabase(root),
        root: root,
        runner: runner,
      );
      final result =
          await service.watermarkFile(source, 'CONFIDENTIAL', workspace);
      final handle = await result.output.open();
      try {
        expect(String.fromCharCodes(await handle.read(5)), '%PDF-');
      } finally {
        await handle.close();
      }
      expect(result.sha256,
          isNot(sha256.convert(await source.readAsBytes()).toString()));
      final extracted = await runner.run(ArchiveProcessRequest(
        executableCandidates: const ['gs', 'gswin64c.exe', 'gswin32c.exe'],
        arguments: [
          '-q',
          '-dSAFER',
          '-dBATCH',
          '-dNOPAUSE',
          '-sDEVICE=txtwrite',
          '-sOutputFile=-',
          result.output.path,
        ],
      ));
      expect(extracted.succeeded, isTrue, reason: extracted.stderr);
      expect(extracted.stdout, contains('CONFIDENTIAL'));
    });
  });
}

Future<File> _write(Directory directory, String name, List<int> bytes) async {
  final file = File(p.join(directory.path, name));
  await file.writeAsBytes(bytes, flush: true);
  return file;
}

List<int> _pdfFixture() {
  final objects = <String>[
    '<< /Type /Catalog /Pages 2 0 R >>',
    '<< /Type /Pages /Kids [3 0 R] /Count 1 >>',
    '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] '
        '/Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>',
    '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>',
  ];
  const stream = 'BT /F1 12 Tf 72 720 Td (Archive content) Tj ET\n';
  objects.add(
      '<< /Length ${utf8.encode(stream).length} >>\nstream\n$stream\nendstream');
  final bytes = BytesBuilder(copy: false);
  bytes.add(utf8.encode('%PDF-1.4\n%\xe2\xe3\xcf\xd3\n'));
  final offsets = <int>[0];
  for (var index = 0; index < objects.length; index++) {
    offsets.add(bytes.length);
    bytes.add(utf8.encode('${index + 1} 0 obj\n${objects[index]}\nendobj\n'));
  }
  final xref = bytes.length;
  bytes.add(utf8.encode('xref\n0 ${objects.length + 1}\n'));
  bytes.add(utf8.encode('0000000000 65535 f \n'));
  for (final offset in offsets.skip(1)) {
    bytes.add(utf8.encode('${offset.toString().padLeft(10, '0')} 00000 n \n'));
  }
  bytes.add(utf8.encode(
      'trailer\n<< /Size ${objects.length + 1} /Root 1 0 R >>\nstartxref\n$xref\n%%EOF\n'));
  return bytes.takeBytes();
}

class _FakeRunner implements ArchiveProcessRunner {
  _FakeRunner({
    Future<ArchiveProcessResult> Function(ArchiveProcessRequest)? handle,
  }) : _handle = handle;

  final Future<ArchiveProcessResult> Function(ArchiveProcessRequest)? _handle;
  final requests = <ArchiveProcessRequest>[];

  @override
  Future<String?> resolveExecutable(List<String> candidates) async =>
      candidates.firstOrNull;

  @override
  Future<ArchiveProcessResult> run(ArchiveProcessRequest request) async {
    requests.add(request);
    if (_handle != null) return _handle(request);
    return _success(request);
  }
}

ArchiveProcessResult _success(ArchiveProcessRequest request) =>
    ArchiveProcessResult(
      executable: request.executableCandidates.first,
      exitCode: 0,
    );
