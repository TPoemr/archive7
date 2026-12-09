import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive7/core/files/file_thumbnail_service.dart';
import 'package:archive7/core/state/models.dart';
import 'package:archive7/core/theme/app_theme.dart';
import 'package:archive7/core/theme/theme_extension.dart';
import 'package:archive7/ui/widgets/file_thumbnail.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('切换文件时不会显示上一文件的预览', (tester) async {
    final root = Directory.systemTemp.createTempSync('a7-thumb-widget-');
    addTearDown(() => root.deleteSync(recursive: true));
    final png = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=');
    final first = File('${root.path}/first.png')..writeAsBytesSync(png);
    final second = File('${root.path}/second.png')..writeAsBytesSync(png);
    final pending = Completer<String?>();
    final service = _ThumbnailService(first.path, pending.future);

    await tester.pumpWidget(_wrap(service, _file(first.path, 'first')));
    await tester.pump();
    expect(find.byType(Image), findsOneWidget);
    expect(_imagePath(tester), first.path);

    await tester.pumpWidget(_wrap(service, _file(second.path, 'second')));
    await tester.pump();
    expect(find.byType(Image), findsNothing);

    pending.complete(second.path);
    await tester.pumpAndSettle();
    expect(find.byType(Image), findsOneWidget);
    expect(_imagePath(tester), second.path);
  });
}

String _imagePath(WidgetTester tester) {
  final provider = tester.widget<Image>(find.byType(Image)).image;
  if (provider is FileImage) return provider.file.path;
  return ((provider as ResizeImage).imageProvider as FileImage).file.path;
}

Widget _wrap(FileThumbnailService service, ArchiveFile file) => MaterialApp(
      theme: A7ThemeBuilder.build(A7Theme.dark, isDark: true),
      home: Scaffold(
        body: SizedBox(
          width: 200,
          height: 200,
          child: A7FileThumbnail(file: file, service: service),
        ),
      ),
    );

ArchiveFile _file(String path, String name) => ArchiveFile(
      name: name,
      ext: 'png',
      size: '1 B',
      packed: '—',
      ratio: 0,
      type: '图片',
      date: '',
      crc: '',
      kind: 'image',
      path: '.',
      color: const Color(0xFF5B6CFF),
      fullPath: path,
    );

class _ThumbnailService extends FileThumbnailService {
  _ThumbnailService(this.first, this.second);

  final String first;
  final Future<String?> second;

  @override
  Future<String?> resolve(ArchiveFile file) async =>
      file.name == 'first' ? first : second;
}
