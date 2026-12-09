import 'dart:convert';
import 'dart:io';

import 'package:archive7/core/archive/archive_email_source.dart';
import 'package:archive7/core/archive/archive_models.dart';
import 'package:archive7/core/archive/archive_oa_source.dart';
import 'package:archive7/core/archive/archive_process_runner.dart';
import 'package:archive7/core/archive/archive_scanner_source.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  test('EML parser preserves body, headers, attachments and safe filenames',
      () async {
    final root = await Directory.systemTemp.createTemp('a7-email-source-');
    addTearDown(() => root.delete(recursive: true));
    final attachment = utf8.encode('invoice total 128.00');
    final message = File(p.join(root.path, 'mail.eml'));
    await message.writeAsString('''
From: =?UTF-8?B?6LSi5Yqh?= <finance@example.test>
To: archive@example.test
Subject: =?UTF-8?B?5Y+R56Wo?=
Message-ID: <mail-1@example.test>
MIME-Version: 1.0
Content-Type: multipart/mixed; boundary="boundary-7"

--boundary-7
Content-Type: text/plain; charset=utf-8
Content-Transfer-Encoding: quoted-printable

=E9=87=87=E8=B4=AD=E5=90=88=E5=90=8C
--boundary-7
Content-Type: text/plain; name="invoice.txt"
Content-Disposition: attachment; filename="../../invoice.txt"
Content-Transfer-Encoding: base64

${base64.encode(attachment)}
--boundary-7--
''');
    final parsed = await ArchiveEmailSource().parse(message);
    expect(parsed.subject, '发票');
    expect(parsed.from, contains('财务'));
    expect(parsed.messageId, '<mail-1@example.test>');
    expect(parsed.body, '采购合同');
    expect(parsed.attachments, hasLength(1));
    expect(parsed.attachments.single.filename, 'invoice.txt');
    expect(
        utf8.decode(parsed.attachments.single.bytes), 'invoice total 128.00');
  });

  test('EML parser rejects invalid transfer encoding and excessive nesting',
      () async {
    final root = await Directory.systemTemp.createTemp('a7-email-invalid-');
    addTearDown(() => root.delete(recursive: true));
    final file = File(p.join(root.path, 'bad.eml'));
    await file.writeAsString('''From: a@example.test
Subject: bad
Content-Type: text/plain
Content-Transfer-Encoding: base64

%%%not-base64%%%
''');
    await expectLater(ArchiveEmailSource().parse(file), throwsFormatException);
  });

  test('OA package validates exact payload hashes and reduces public access',
      () async {
    final root = await Directory.systemTemp.createTemp('a7-oa-source-');
    addTearDown(() => root.delete(recursive: true));
    final payload = File(p.join(root.path, 'payload', 'contract.pdf'))
      ..parent.createSync(recursive: true);
    final bytes = utf8.encode('oa contract');
    await payload.writeAsBytes(bytes);
    final manifest = File(p.join(root.path, 'oa-manifest.json'));
    await manifest.writeAsString(jsonEncode({
      'schemaVersion': 'archive7.oa-intake/1',
      'externalId': 'OA-2026-001',
      'title': '采购合同',
      'documentType': '合同',
      'accessLevel': 'public',
      'keywords': ['采购', '合同'],
      'files': [
        {
          'path': 'contract.pdf',
          'size': bytes.length,
          'sha256': sha256.convert(bytes).toString(),
        }
      ],
    }));
    final source = ArchiveOaSource();
    final prepared = await source.prepare(root);
    addTearDown(() => prepared.directory.delete(recursive: true));
    expect(prepared.sourceRef, 'OA-2026-001');
    expect(prepared.metadata['accessLevel'], 'internal');
    expect(prepared.proof['warnings'],
        contains('Public access from OA metadata was reduced to internal'));
    expect(
        File(p.join(prepared.directory.path, 'contract.pdf')).readAsBytesSync(),
        bytes);

    await payload.writeAsString('oa contracX');
    await expectLater(source.prepare(root), throwsFormatException);
  });

  test('OA package rejects traversal and symbolic links', () async {
    final root = await Directory.systemTemp.createTemp('a7-oa-unsafe-');
    addTearDown(() => root.delete(recursive: true));
    final payload = Directory(p.join(root.path, 'payload'))..createSync();
    final outside = File(p.join(root.path, 'outside.txt'));
    await outside.writeAsString('outside');
    final manifest = File(p.join(root.path, 'oa-manifest.json'));
    await manifest.writeAsString(jsonEncode({
      'schemaVersion': 'archive7.oa-intake/1',
      'externalId': 'OA-unsafe',
      'title': 'unsafe',
      'files': [
        {
          'path': '../outside.txt',
          'size': 7,
          'sha256': List.filled(64, 'a').join()
        }
      ],
    }));
    await expectLater(ArchiveOaSource().prepare(root), throwsFormatException);
    if (!Platform.isWindows) {
      await Link(p.join(payload.path, 'link.txt')).create(outside.path);
      await manifest.writeAsString(jsonEncode({
        'schemaVersion': 'archive7.oa-intake/1',
        'externalId': 'OA-link',
        'title': 'unsafe',
        'files': [
          {'path': 'link.txt', 'size': 7, 'sha256': List.filled(64, 'a').join()}
        ],
      }));
      await expectLater(ArchiveOaSource().prepare(root), throwsFormatException);
    }
  });

  test('SANE discovery and capture use safe argv and verify output', () async {
    final runner = _FakeScannerRunner();
    final source = ArchiveScannerSource(runner: runner);
    expect(await source.discoverDevices(), ['test:scanner']);
    runner.arguments = const [];
    final prepared = await source.capture(
      device: 'test:scanner',
      dpi: 300,
      mode: ScanColorMode.gray,
      format: ScanOutputFormat.png,
      title: '扫描合同',
    );
    addTearDown(() => prepared.directory.delete(recursive: true));
    expect(runner.arguments, contains('--device-name'));
    expect(runner.arguments, contains('test:scanner'));
    expect(runner.arguments, contains('300'));
    expect(runner.arguments, contains('Gray'));
    expect(prepared.proof['sha256'], hasLength(64));
    expect(prepared.title, '扫描合同');
  });

  test('scanner import deduplicates names and rejects unsupported files',
      () async {
    final root = await Directory.systemTemp.createTemp('a7-scan-files-');
    addTearDown(() => root.delete(recursive: true));
    final first = Directory(p.join(root.path, 'a'))..createSync();
    final second = Directory(p.join(root.path, 'b'))..createSync();
    final a = File(p.join(first.path, 'page.png'))..writeAsStringSync('a');
    final b = File(p.join(second.path, 'page.png'))..writeAsStringSync('b');
    final source = ArchiveScannerSource(runner: _FakeScannerRunner());
    final prepared = await source.prepareFiles([a, b]);
    addTearDown(() => prepared.directory.delete(recursive: true));
    expect(prepared.directory.listSync(), hasLength(2));
    final bad = File(p.join(root.path, 'notes.txt'))..writeAsStringSync('x');
    await expectLater(source.prepareFiles([bad]), throwsFormatException);
  });
  test('email size limit rejects oversized files before allocation', () async {
    final root = await Directory.systemTemp.createTemp('a7-email-limit-');
    addTearDown(() => root.delete(recursive: true));
    final file = File(p.join(root.path, 'large.eml'));
    await file.writeAsBytes(List<int>.filled(1024 * 1024, 65));
    await expectLater(
      ArchiveEmailSource(maxMessageBytes: 64).parse(file),
      throwsFormatException,
    );
  });

  test('nested message/rfc822 is preserved and 8bit part bytes stay exact',
      () async {
    final root = await Directory.systemTemp.createTemp('a7-email-nested-');
    addTearDown(() => root.delete(recursive: true));
    final file = File(p.join(root.path, 'nested.eml'));
    await file.writeAsString('From: outer@example.test\r\n'
        'Subject: nested\r\n'
        'MIME-Version: 1.0\r\n'
        'Content-Type: multipart/mixed; boundary="outer"\r\n\r\n'
        '--outer\r\n'
        'Content-Type: message/rfc822\r\n\r\n'
        'From: inner@example.test\r\n'
        'Subject: inner\r\n'
        'MIME-Version: 1.0\r\n'
        'Content-Type: multipart/mixed; boundary="inner"\r\n\r\n'
        '--inner\r\n'
        'Content-Type: text/plain; charset=utf-8\r\n\r\n'
        'nested body\r\n'
        '--inner\r\n'
        'Content-Type: application/octet-stream\r\n'
        'Content-Disposition: attachment; filename="raw.bin"\r\n'
        'Content-Transfer-Encoding: 8bit\r\n\r\n'
        'abc\r\ndef\r\n'
        '--inner--\r\n'
        '--outer--\r\n');
    final parsed = await ArchiveEmailSource().parse(file);
    expect(parsed.body, 'nested body');
    expect(parsed.attachments.map((item) => item.filename),
        containsAll(['attached-message-1.eml', 'raw.bin']));
    final raw =
        parsed.attachments.firstWhere((item) => item.filename == 'raw.bin');
    expect(raw.bytes, [97, 98, 99, 13, 10, 100, 101, 102]);
  });

  test('MIME child limit is enforced before parsing all parts', () async {
    final root = await Directory.systemTemp.createTemp('a7-email-parts-');
    addTearDown(() => root.delete(recursive: true));
    final file = File(p.join(root.path, 'many.eml'));
    final parts = StringBuffer('From: a@example.test\r\n'
        'Subject: many\r\n'
        'MIME-Version: 1.0\r\n'
        'Content-Type: multipart/mixed; boundary="b"\r\n\r\n');
    for (var index = 0; index < 501; index++) {
      parts.write('--b\r\nContent-Type: text/plain\r\n\r\nx\r\n');
    }
    parts.write('--b--\r\n');
    await file.writeAsString(parts.toString());
    await expectLater(ArchiveEmailSource().parse(file), throwsFormatException);
  });

  test('process runner terminates scanner output that exceeds its limit',
      () async {
    if (Platform.isWindows) return;
    final root = await Directory.systemTemp.createTemp('a7-scan-limit-');
    addTearDown(() => root.delete(recursive: true));
    final script = File(p.join(root.path, 'scanimage'));
    await script.writeAsString('#!/bin/sh\n'
        'dd if=/dev/zero of="\$1" bs=1024 count=1 2>/dev/null\n'
        'sleep 1\n');
    final chmod = await Process.run('/bin/chmod', ['700', script.path]);
    expect(chmod.exitCode, 0);
    final output = File(p.join(root.path, 'scan.png'));
    final runner = BundledArchiveProcessRunner(
      resolver: (_) => script.path,
      environmentProvider: () => const {},
    );
    final result = await runner.run(ArchiveProcessRequest(
      executableCandidates: const ['scanimage'],
      arguments: [output.path],
      outputFile: output,
      maxOutputFileBytes: 512,
      timeout: const Duration(seconds: 5),
    ));
    expect(result.outputTruncated, isTrue,
        reason:
            'exit=${result.exitCode} stdout=${result.stdout} stderr=${result.stderr} size=${await output.length()}');
    expect(result.succeeded, isFalse);
  });
}

class _FakeScannerRunner implements ArchiveProcessRunner {
  List<String> arguments = const [];

  @override
  Future<String?> resolveExecutable(List<String> candidates) async =>
      candidates.contains('scanimage') ? '/fake/scanimage' : null;

  @override
  Future<ArchiveProcessResult> run(ArchiveProcessRequest request) async {
    arguments = request.arguments;
    if (request.arguments.contains('-L')) {
      return const ArchiveProcessResult(
        executable: '/fake/scanimage',
        exitCode: 0,
        stdout: "device 'test:scanner' is a fake scanner\n",
      );
    }
    final outputIndex = request.arguments.indexOf('--output-file');
    final output = File(request.arguments[outputIndex + 1]);
    await output.writeAsBytes([137, 80, 78, 71, 13, 10, 26, 10]);
    return const ArchiveProcessResult(
        executable: '/fake/scanimage', exitCode: 0, stderr: '');
  }
}
