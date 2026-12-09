import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive7/core/router.dart';
import 'package:archive7/core/state/app_state.dart';
import 'package:archive7/core/state/models.dart';
import 'package:archive7/core/state/preferences_service.dart';
import 'package:archive7/core/theme/app_theme.dart';
import 'package:archive7/core/theme/theme_extension.dart';
import 'package:archive7/engine/archive_engine.dart';
import 'package:archive7/engine/archive_service.dart';
import 'package:archive7/engine/process_archive_engine.dart';
import 'package:archive7/ui/shell/app_shell.dart';
import 'package:archive7/ui/widgets/archive_entry_preview_dialog.dart';
import 'package:archive7/ui/widgets/inspector.dart';
import 'package:archive7/ui/widgets/lightbox.dart';
import 'package:archive7/ui/widgets/media_player_view.dart';
import 'package:archive7/ui/widgets/pdf_quick_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:provider/provider.dart';

const _minPdf = '%PDF-1.4\n'
    '1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n'
    '2 0 obj\n<< /Type /Pages /Kids [3 0 R] /Count 1 >>\nendobj\n'
    '3 0 obj\n<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 200] '
    '/Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>\nendobj\n'
    '4 0 obj\n<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>\nendobj\n'
    '5 0 obj\n<< /Length 45 >>\nstream\n'
    'BT /F1 24 Tf 20 100 Td (A7 PDF PREVIEW) Tj ET\nendstream\nendobj\n'
    'xref\n0 6\n0000000000 65535 f \n'
    '0000000009 00000 n \n0000000058 00000 n \n0000000115 00000 n \n'
    '0000000241 00000 n \n0000000311 00000 n \n'
    'trailer\n<< /Size 6 /Root 1 0 R >>\nstartxref\n406\n%%EOF';

const _png1x1 =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==';

ArchiveFile _file(String fullPath, {String kind = 'file'}) {
  final name = fullPath.split('/').last;
  final dot = name.lastIndexOf('.');
  final ext = dot > 0 ? name.substring(dot + 1) : '';
  return ArchiveFile(
    name: dot > 0 ? name.substring(0, dot) : name,
    ext: ext,
    size: '1 KB',
    packed: '1 KB',
    ratio: 0,
    type: ext.toUpperCase(),
    date: '',
    crc: '—',
    kind: kind,
    path: fullPath.contains('/')
        ? fullPath.substring(0, fullPath.lastIndexOf('/'))
        : '.',
    color: Colors.indigo,
    fullPath: fullPath,
  );
}

class _UnusedArchiveEngine implements ArchiveEngine {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _ControlledArchiveService extends ArchiveService {
  _ControlledArchiveService() : super(engine: _UnusedArchiveEngine());

  final insideRequests =
      <String, Completer<ArchiveQuery<List<ArchiveEntry>>>>{};
  final hashRequests = <String, Completer<ArchiveQuery<Map<String, String>>>>{};

  @override
  Future<ArchiveQuery<List<ArchiveEntry>>> listInsideChecked(
    String archivePath, {
    String? password,
  }) =>
      insideRequests
          .putIfAbsent(
            archivePath,
            () => Completer<ArchiveQuery<List<ArchiveEntry>>>(),
          )
          .future;

  @override
  Future<ArchiveQuery<Map<String, String>>> hashChecked(
    String path,
    List<String> algorithms,
  ) =>
      hashRequests
          .putIfAbsent(
            path,
            () => Completer<ArchiveQuery<Map<String, String>>>(),
          )
          .future;
}

class _FakePlatformPlayer extends PlatformPlayer {
  _FakePlatformPlayer({required super.configuration});

  final opened = <String>[];
  final firstOpen = Completer<void>();
  int openCount = 0;
  bool disposed = false;

  @override
  Future<void> open(
    Playable playable, {
    bool play = true,
  }) async {
    opened.add((playable as Media).uri);
    openCount++;
    if (openCount == 1) await firstOpen.future;
  }

  @override
  Future<void> dispose() async {
    disposed = true;
    await super.dispose();
  }
}

void main() {
  final engine = ProcessArchiveEngine();

  Widget wrap(AppState st, Widget child) =>
      ChangeNotifierProvider<AppState>.value(
        value: st,
        child: MaterialApp(
          theme: A7ThemeBuilder.build(A7Theme.dark, isDark: true),
          home: Scaffold(body: child),
        ),
      );

  void tapTab(WidgetTester tester, String label) {
    final tab = find
        .ancestor(of: find.text(label), matching: find.byType(GestureDetector))
        .first;
    tester.widget<GestureDetector>(tab).onTap!();
  }

  /// 有界 settle：runAsync 窗口推进真实子进程 I/O，无限动画不会挂死。
  Future<void> settle(WidgetTester t, {int seconds = 15}) async {
    final end = DateTime.now().add(Duration(seconds: seconds));
    while (DateTime.now().isBefore(end)) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 120)));
      await t.pump(const Duration(milliseconds: 100));
      if (!t.binding.hasScheduledFrame) break;
    }
  }

  /// 假时钟 zone 内所有真实异步 I/O 必须发生在 runAsync 里。
  Future<(Directory, String)?> makeArchive(
    WidgetTester tester,
    String prefix,
    String name,
    List<int> bytes,
  ) =>
      tester.runAsync<(Directory, String)?>(() async {
        if (!await engine.isAvailable()) return null;
        final tmp = await Directory.systemTemp.createTemp(prefix);
        final src = File('${tmp.path}/$name')..writeAsBytesSync(bytes);
        final archive = '${tmp.path}/p.7z';
        final created = await engine.create(
          inputs: [src.path],
          outputPath: archive,
          format: '7z',
          level: 1,
        );
        if (!created.success) return null;
        return (tmp, archive);
      });

  testWidgets('归档条目预览：文本免解压直读', (tester) async {
    final prep = await makeArchive(tester, 'a7_prev_txt_', 'note.txt',
        utf8.encode('A7-PREVIEW-SECRET-42'));
    if (prep == null) return;
    addTearDown(() {
      if (prep.$1.existsSync()) prep.$1.deleteSync(recursive: true);
    });

    final st = AppState(prefs: PreferencesService.memory());
    addTearDown(st.dispose);
    await tester.pumpWidget(wrap(
      st,
      ArchiveEntryPreviewDialog(
        archivePath: prep.$2,
        entryPath: 'note.txt',
        entryName: 'note.txt',
      ),
    ));
    await settle(tester);
    expect(find.textContaining('A7-PREVIEW-SECRET-42'), findsOneWidget);
  });

  testWidgets('归档条目预览：图片内嵌显示', (tester) async {
    final prep = await makeArchive(
        tester, 'a7_prev_img_', 'dot.png', base64Decode(_png1x1));
    if (prep == null) return;
    addTearDown(() {
      if (prep.$1.existsSync()) prep.$1.deleteSync(recursive: true);
    });

    final st = AppState(prefs: PreferencesService.memory());
    addTearDown(st.dispose);
    await tester.pumpWidget(wrap(
      st,
      ArchiveEntryPreviewDialog(
        archivePath: prep.$2,
        entryPath: 'dot.png',
        entryName: 'dot.png',
      ),
    ));
    await settle(tester);
    expect(find.byType(Image), findsWidgets);
  });

  testWidgets('PdfQuickView 渲染真实 PDF 页面', (tester) async {
    final tmp = await tester
        .runAsync(() => Directory.systemTemp.createTemp('a7_prev_pdf_'));
    if (tmp == null) return;
    addTearDown(() {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });
    final pdf = File('${tmp.path}/min.pdf')..writeAsStringSync(_minPdf);
    final st = AppState(prefs: PreferencesService.memory());
    addTearDown(st.dispose);
    await tester.pumpWidget(wrap(st, PdfQuickView(path: pdf.path)));
    await settle(tester, seconds: 20);
    expect(find.byType(PageView), findsOneWidget);
    expect(find.byType(Image), findsOneWidget);
  });

  testWidgets('lightbox 对 PDF 走内嵌预览而非仅系统打开', (tester) async {
    final tmp = await tester
        .runAsync(() => Directory.systemTemp.createTemp('a7_prev_lb_'));
    if (tmp == null) return;
    addTearDown(() {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });
    final pdf = File('${tmp.path}/min.pdf')..writeAsStringSync(_minPdf);
    final st = AppState(prefs: PreferencesService.memory());
    addTearDown(st.dispose);
    st.openLightbox('min.pdf', path: pdf.path);
    await tester.pumpWidget(wrap(
      st,
      const Stack(fit: StackFit.expand, children: [A7Lightbox()]),
    ));
    await settle(tester, seconds: 20);
    expect(find.byType(PdfQuickView), findsOneWidget);
  });

  testWidgets('检查器丢弃旧归档条目异步结果', (tester) async {
    final service = _ControlledArchiveService();
    final st = AppState(
      service: service,
      prefs: PreferencesService.memory(),
    );
    addTearDown(st.dispose);
    final first = _file('/tmp/first.7z', kind: 'archive');
    final second = _file('/tmp/second.7z', kind: 'archive');

    Widget host(ArchiveFile file) => wrap(
          st,
          SizedBox(width: 420, height: 800, child: A7Inspector(file: file)),
        );

    await tester.pumpWidget(host(first));
    tapTab(tester, '预览');
    await tester.pump();
    expect(service.insideRequests, contains(first.fullPath));

    await tester.pumpWidget(host(second));
    await tester.pump();
    tapTab(tester, '预览');
    await tester.pump();
    expect(service.insideRequests, contains(second.fullPath));

    service.insideRequests[second.fullPath]!.complete(
      const ArchiveQuery.ok([
        ArchiveEntry(path: 'new-entry.txt', name: 'new-entry.txt'),
      ]),
    );
    await tester.pump();
    expect(find.text('new-entry.txt'), findsOneWidget);

    service.insideRequests[first.fullPath]!.complete(
      const ArchiveQuery.ok([
        ArchiveEntry(path: 'old-entry.txt', name: 'old-entry.txt'),
      ]),
    );
    await tester.pump();
    expect(find.text('new-entry.txt'), findsOneWidget);
    expect(find.text('old-entry.txt'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('检查器丢弃旧文件哈希异步结果', (tester) async {
    final service = _ControlledArchiveService();
    final st = AppState(
      service: service,
      prefs: PreferencesService.memory(),
    );
    addTearDown(st.dispose);
    final first = _file('/tmp/first.bin');
    final second = _file('/tmp/second.bin');

    Widget host(ArchiveFile file) => wrap(
          st,
          SizedBox(width: 420, height: 800, child: A7Inspector(file: file)),
        );

    await tester.pumpWidget(host(first));
    tapTab(tester, '哈希');
    await tester.pump();
    expect(service.hashRequests, contains(first.fullPath));

    await tester.pumpWidget(host(second));
    await tester.pump();
    tapTab(tester, '哈希');
    await tester.pump();
    expect(service.hashRequests, contains(second.fullPath));

    service.hashRequests[second.fullPath]!.complete(
      const ArchiveQuery.ok({'CRC32': 'NEW-HASH'}),
    );
    await tester.pump();
    expect(find.text('NEW-HASH'), findsOneWidget);

    service.hashRequests[first.fullPath]!.complete(
      const ArchiveQuery.ok({'CRC32': 'OLD-HASH'}),
    );
    await tester.pump();
    expect(find.text('NEW-HASH'), findsOneWidget);
    expect(find.text('OLD-HASH'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('PdfQuickView 路径变化后只展示新 PDF', (tester) async {
    final tmp = await tester
        .runAsync(() => Directory.systemTemp.createTemp('a7_pdf_switch_'));
    if (tmp == null) return;
    addTearDown(() {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });
    final invalid = File('${tmp.path}/invalid.pdf')
      ..writeAsStringSync('not a pdf');
    final valid = File('${tmp.path}/valid.pdf')..writeAsStringSync(_minPdf);
    final st = AppState(prefs: PreferencesService.memory());
    addTearDown(st.dispose);

    await tester.pumpWidget(wrap(st, PdfQuickView(path: invalid.path)));
    final state = tester.state(find.byType(PdfQuickView));
    await tester.pumpWidget(wrap(st, PdfQuickView(path: valid.path)));
    expect(tester.state(find.byType(PdfQuickView)), same(state));

    await settle(tester, seconds: 20);
    expect(find.byType(PageView), findsOneWidget);
    expect(find.byType(Image), findsOneWidget);
    expect(find.textContaining('PDF 内嵌预览不可用'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('A7MediaPlayer 路径变化释放旧播放器并忽略旧打开结果', (tester) async {
    final st = AppState(prefs: PreferencesService.memory());
    addTearDown(st.dispose);
    final platforms = <_FakePlatformPlayer>[];
    final errors = <String>[];

    Widget host(String path) => wrap(
          st,
          SizedBox(
            height: 420,
            child: A7MediaPlayer(
              path: path,
              title: path,
              audioOnly: true,
              onError: errors.add,
              playerFactory: (configuration) {
                final platform =
                    _FakePlatformPlayer(configuration: configuration);
                platforms.add(platform);
                return Player(
                  configuration: configuration,
                  platformPlayer: platform,
                );
              },
            ),
          ),
        );

    await tester.pumpWidget(host('/tmp/first.mp3'));
    await tester.pump();
    final state = tester.state(find.byType(A7MediaPlayer));
    await tester.pumpWidget(host('/tmp/second.mp3'));
    await tester.pump();

    expect(tester.state(find.byType(A7MediaPlayer)), same(state));
    expect(platforms, hasLength(2));
    expect(platforms.first.disposed, isTrue);
    expect(platforms.last.opened.single, '/tmp/second.mp3');

    platforms.first.firstOpen.completeError(StateError('old media failure'));
    await tester.pump();
    expect(errors, isEmpty);
    expect(find.textContaining('old media failure'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('应用外壳按文件路径重建检查器和灯箱', (tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final tmp = Directory.systemTemp.createTempSync('a7_preview_keys_');
    addTearDown(() {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });
    final firstPath = '${tmp.path}/first.bin';
    final secondPath = '${tmp.path}/second.bin';
    File(firstPath).writeAsStringSync('first');
    File(secondPath).writeAsStringSync('second');
    final first = _file(firstPath, kind: 'code');
    final second = _file(secondPath, kind: 'code');
    final st = AppState(prefs: PreferencesService.memory());
    addTearDown(st.dispose);
    st.navigate(ViewKey.home);
    st.setFiles([first, second]);
    st.focusFile(0);

    await tester.pumpWidget(
      ChangeNotifierProvider<AppState>.value(
        value: st,
        child: MaterialApp(
          theme: A7ThemeBuilder.build(A7Theme.dark, isDark: true),
          home: const A7AppShell(),
        ),
      ),
    );

    final inspector = find.byType(A7Inspector);
    expect(tester.widget<A7Inspector>(inspector).key, ValueKey(firstPath));
    final inspectorState = tester.state(inspector);
    st.focusFile(1);
    await tester.pump();
    expect(tester.widget<A7Inspector>(inspector).key, ValueKey(secondPath));
    expect(tester.state(inspector), isNot(same(inspectorState)));

    st.openLightbox('first.bin', path: firstPath);
    await tester.pump();
    final lightbox = find.byType(A7Lightbox);
    expect(
      tester.widget<A7Lightbox>(lightbox).key,
      ValueKey<String?>(firstPath),
    );
    final lightboxState = tester.state(lightbox);
    st.openLightbox('second.bin', path: secondPath);
    await tester.pump();
    expect(
      tester.widget<A7Lightbox>(lightbox).key,
      ValueKey<String?>(secondPath),
    );
    expect(tester.state(lightbox), isNot(same(lightboxState)));

    st.closeLightbox();
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('灯箱打开时检查器不挂载视频播放器', (tester) async {
    final st = AppState(prefs: PreferencesService.memory());
    addTearDown(st.dispose);
    st.openLightbox('overlay.bin', path: '/tmp/overlay.bin');
    final video = _file('/tmp/video.mp4', kind: 'video');

    await tester.pumpWidget(
      wrap(
        st,
        SizedBox(width: 420, height: 800, child: A7Inspector(file: video)),
      ),
    );

    expect(find.byType(A7MediaPlayer), findsNothing);
    expect(find.text('灯箱预览已打开，检查器视频已停止。'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });
}
