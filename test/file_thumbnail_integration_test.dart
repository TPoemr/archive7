@Tags(['environment'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:archive7/core/files/file_thumbnail_service.dart';
import 'package:archive7/core/search/bundled_tool_resolver.dart';
import 'package:archive7/core/state/models.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('real pdftoppm renders a cached first-page thumbnail', () async {
    final executable = BundledToolResolver.execute(
      Platform.isWindows ? 'pdftoppm.exe' : 'pdftoppm',
    );
    if (executable == null) {
      markTestSkipped('pdftoppm is unavailable');
      return;
    }
    final root = await Directory.systemTemp.createTemp('a7-thumb-real-pdf-');
    addTearDown(() => root.delete(recursive: true));
    final pdf = File('${root.path}/sample.pdf')
      ..writeAsBytesSync(_minimalPdf());
    final service = FileThumbnailService(cacheDirectory: root);

    final thumbnail = await service.resolve(_file(pdf.path, 'pdf'));

    expect(thumbnail, isNotNull);
    expect(thumbnail, endsWith('.png'));
    expect(await File(thumbnail!).length(), greaterThan(100));
  });

  test('real ffmpeg extracts a cached video frame', () async {
    final executable = BundledToolResolver.execute(
      Platform.isWindows ? 'ffmpeg.exe' : 'ffmpeg',
    );
    if (executable == null) {
      markTestSkipped('ffmpeg is unavailable');
      return;
    }
    final root = await Directory.systemTemp.createTemp('a7-thumb-real-video-');
    addTearDown(() => root.delete(recursive: true));
    final video = File('${root.path}/sample.mp4');
    final created = await Process.run(executable, [
      '-v',
      'error',
      '-f',
      'lavfi',
      '-i',
      'color=c=blue:s=128x128:d=1',
      '-c:v',
      'libx264',
      '-pix_fmt',
      'yuv420p',
      '-y',
      video.path,
    ]);
    if (created.exitCode != 0) {
      markTestSkipped('ffmpeg H.264 encoder is unavailable');
      return;
    }
    final service = FileThumbnailService(cacheDirectory: root);

    final thumbnail = await service.resolve(_file(video.path, 'video'));

    expect(thumbnail, isNotNull);
    expect(thumbnail, endsWith('.jpg'));
    expect(await File(thumbnail!).length(), greaterThan(100));
  });
}

ArchiveFile _file(String path, String kind) => ArchiveFile(
      name: path.split(Platform.pathSeparator).last,
      ext: '',
      size: '1 B',
      packed: '—',
      ratio: 0,
      type: kind,
      date: '',
      crc: '',
      kind: kind,
      path: '.',
      color: const Color(0xFF5B6CFF),
      fullPath: path,
    );

List<int> _minimalPdf() {
  const stream = 'BT /F1 18 Tf 30 100 Td (Archive 7) Tj ET';
  final objects = [
    '<< /Type /Catalog /Pages 2 0 R >>',
    '<< /Type /Pages /Kids [3 0 R] /Count 1 >>',
    '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 200] '
        '/Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>',
    '<< /Length ${utf8.encode(stream).length} >>\nstream\n$stream\nendstream',
    '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>',
  ];
  final bytes = <int>[...utf8.encode('%PDF-1.4\n')];
  final offsets = <int>[];
  for (var i = 0; i < objects.length; i++) {
    offsets.add(bytes.length);
    bytes.addAll(utf8.encode('${i + 1} 0 obj\n${objects[i]}\nendobj\n'));
  }
  final xref = bytes.length;
  bytes.addAll(utf8.encode('xref\n0 ${objects.length + 1}\n'));
  bytes.addAll(utf8.encode('0000000000 65535 f \n'));
  for (final offset in offsets) {
    bytes.addAll(
        utf8.encode('${offset.toString().padLeft(10, '0')} 00000 n \n'));
  }
  bytes.addAll(utf8.encode(
      'trailer\n<< /Size ${objects.length + 1} /Root 1 0 R >>\nstartxref\n$xref\n%%EOF\n'));
  return bytes;
}
