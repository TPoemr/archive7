import 'dart:io';

import 'package:archive7/core/search/bundled_tool_resolver.dart';
import 'package:archive7/core/state/app_state.dart';
import 'package:archive7/core/state/models.dart';
import 'package:archive7/core/state/preferences_service.dart';
import 'package:archive7/core/theme/app_theme.dart';
import 'package:archive7/core/theme/theme_extension.dart';
import 'package:archive7/core/vault/vault_service.dart';
import 'package:archive7/engine/process_archive_engine.dart';
import 'package:archive7/ui/widgets/archive_content_view.dart';
import 'package:archive7/ui/widgets/archive_entry_preview_dialog.dart';
import 'package:archive7/ui/widgets/lightbox.dart';
import 'package:archive7/ui/widgets/task_file_preview_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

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

  Future<void> settle(WidgetTester t, {int seconds = 15}) async {
    final end = DateTime.now().add(Duration(seconds: seconds));
    while (DateTime.now().isBefore(end)) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 120)));
      await t.pump(const Duration(milliseconds: 100));
      if (!t.binding.hasScheduledFrame) break;
    }
  }

  testWidgets('任务预览：普通文件显示信息与正文', (tester) async {
    final tmp = await tester
        .runAsync(() => Directory.systemTemp.createTemp('a7_task_prev_txt_'));
    if (tmp == null) return;
    addTearDown(() {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });
    final f = File('${tmp.path}/report.md')
      ..writeAsStringSync('# TASK-PREVIEW-BODY\nline two');
    final st = AppState(prefs: PreferencesService.memory());
    addTearDown(st.dispose);
    await tester.pumpWidget(wrap(
      st,
      TaskFilePreviewDialog(path: f.path, label: '任务产物'),
    ));
    await settle(tester);
    expect(find.text('任务产物'), findsOneWidget);
    expect(find.text('report.md'), findsOneWidget);
    expect(find.textContaining('TASK-PREVIEW-BODY'), findsOneWidget);
    expect(find.text('大小'), findsOneWidget);
  });

  testWidgets('任务预览：归档显示统计与条目，条目可再预览', (tester) async {
    final prep = await tester.runAsync(() async {
      if (!await engine.isAvailable()) return null;
      final tmp = await Directory.systemTemp.createTemp('a7_task_prev_arc_');
      final src = File('${tmp.path}/inner.txt')
        ..writeAsStringSync('ENTRY-CONTENT-77');
      final archive = '${tmp.path}/t.7z';
      final created = await engine.create(
        inputs: [src.path],
        outputPath: archive,
        format: '7z',
        level: 1,
      );
      if (!created.success) return null;
      return (tmp, archive);
    });
    if (prep == null) return;
    addTearDown(() {
      if (prep.$1.existsSync()) prep.$1.deleteSync(recursive: true);
    });
    final st = AppState(prefs: PreferencesService.memory());
    addTearDown(st.dispose);
    await tester.pumpWidget(wrap(
      st,
      TaskFilePreviewDialog(path: prep.$2, label: '任务产物'),
    ));
    await settle(tester);
    expect(find.textContaining('条目 1'), findsOneWidget);
    expect(find.textContaining('inner.txt'), findsWidgets);

    // 点条目预览按钮 → 二级对话框显示条目正文。
    await tester.tap(find.byTooltip('预览该条目'));
    await settle(tester);
    expect(find.textContaining('ENTRY-CONTENT-77'), findsOneWidget);
  });

  Future<(Directory, String)?> encryptedArchive(WidgetTester tester) =>
      tester.runAsync<(Directory, String)?>(() async {
        if (!await engine.isAvailable()) return null;
        final tmp = await Directory.systemTemp.createTemp('a7_task_prev_enc_');
        final src = File('${tmp.path}/secret.txt')
          ..writeAsStringSync('VAULT-MATCHED-CONTENT-99');
        final archive = '${tmp.path}/e.7z';
        final created = await engine.create(
          inputs: [src.path],
          outputPath: archive,
          format: '7z',
          level: 1,
          password: 'pw123',
          encryptContent: true,
          encryptNames: true,
        );
        if (!created.success) return null;
        return (tmp, archive);
      });

  testWidgets('任务预览：加密归档经密码本自动匹配免输密码', (tester) async {
    final prep = await encryptedArchive(tester);
    if (prep == null) return;
    addTearDown(() {
      VaultService.lookupOverride = null;
      if (prep.$1.existsSync()) prep.$1.deleteSync(recursive: true);
    });
    // 测试缝替代真实密钥环，不读写用户钥匙串。
    VaultService.lookupOverride =
        (target) async => target == prep.$2 ? 'pw123' : null;

    final st = AppState(prefs: PreferencesService.memory());
    addTearDown(st.dispose);
    await tester.pumpWidget(wrap(
      st,
      TaskFilePreviewDialog(path: prep.$2, label: '任务产物'),
    ));
    await settle(tester);
    expect(find.textContaining('密码本自动匹配'), findsOneWidget);
    expect(find.textContaining('条目 1'), findsOneWidget);
    expect(find.textContaining('secret.txt'), findsWidgets);

    await tester.tap(find.byTooltip('预览该条目'));
    await settle(tester);
    expect(find.textContaining('VAULT-MATCHED-CONTENT-99'), findsOneWidget);
  });

  testWidgets('任务预览：密码本无匹配时诚实报告读取失败', (tester) async {
    final prep = await encryptedArchive(tester);
    if (prep == null) return;
    addTearDown(() {
      VaultService.lookupOverride = null;
      if (prep.$1.existsSync()) prep.$1.deleteSync(recursive: true);
    });
    VaultService.lookupOverride = (target) async => null;

    final st = AppState(prefs: PreferencesService.memory());
    addTearDown(st.dispose);
    await tester.pumpWidget(wrap(
      st,
      TaskFilePreviewDialog(path: prep.$2, label: '任务产物'),
    ));
    await settle(tester);
    // 9a89e1f 起无密码提示统一由共享 ArchiveContentView 输出，
    // 文案为「密码：未提供（…）」，不再单独写「未匹配」。
    expect(find.textContaining('密码：未提供'), findsOneWidget);
    expect(find.textContaining('读取归档失败'), findsOneWidget);
  });

  testWidgets('lightbox 双击归档直接展示内容与条目预览', (tester) async {
    final prep = await tester.runAsync<(Directory, String)?>(() async {
      if (!await engine.isAvailable()) return null;
      final tmp = await Directory.systemTemp.createTemp('a7_lb_arc_');
      final src = File('${tmp.path}/lb.txt')
        ..writeAsStringSync('LIGHTBOX-ARCHIVE-BODY-55');
      final archive = '${tmp.path}/lb.7z';
      final created = await engine.create(
        inputs: [src.path],
        outputPath: archive,
        format: '7z',
        level: 1,
      );
      if (!created.success) return null;
      return (tmp, archive);
    });
    if (prep == null) return;
    addTearDown(() {
      if (prep.$1.existsSync()) prep.$1.deleteSync(recursive: true);
    });
    final st = AppState(prefs: PreferencesService.memory());
    addTearDown(st.dispose);
    st.openLightbox('lb.7z', path: prep.$2);
    await tester.pumpWidget(wrap(
      st,
      const Stack(fit: StackFit.expand, children: [A7Lightbox()]),
    ));
    await settle(tester);
    expect(find.textContaining('条目 1'), findsOneWidget);
    expect(find.textContaining('lb.txt'), findsWidgets);
    await tester.tap(find.byTooltip('预览该条目'));
    await settle(tester);
    expect(find.textContaining('LIGHTBOX-ARCHIVE-BODY-55'), findsOneWidget);
  });

  /// 轮询等待文本出现：内容视图加载链路是「密码本查找 → 列条目」，
  /// 中间无帧调度，settle 会在查找窗口提前返回，必须轮询到真正渲染。
  Future<void> waitUntilText(WidgetTester t, String needle,
      {int seconds = 15}) async {
    final end = DateTime.now().add(Duration(seconds: seconds));
    while (DateTime.now().isBefore(end)) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 120)));
      await t.pump(const Duration(milliseconds: 100));
      if (find.textContaining(needle).evaluate().isNotEmpty) return;
    }
    fail('等待超时：未出现 "$needle"');
  }

  testWidgets('lightbox 在多个归档间导航时条目清单必须跟随切换', (tester) async {
    // 回归：ArchiveContentView 只在 initState 读条目，lightbox 切换归档
    // 时 State 被复用，导致上一个归档的清单残留在下一个归档上。
    final prep = await tester.runAsync<(Directory, String, String)?>(() async {
      if (!await engine.isAvailable()) return null;
      final tmp = await Directory.systemTemp.createTemp('a7_lb_nav_');
      Future<String> make(String name, String body) async {
        final src = File('${tmp.path}/$name.txt')..writeAsStringSync(body);
        final archive = '${tmp.path}/$name.7z';
        final created = await engine.create(
          inputs: [src.path],
          outputPath: archive,
          format: '7z',
          level: 1,
        );
        if (!created.success) return '';
        return archive;
      }

      final a1 = await make('nav_one', 'NAV-ONE-BODY');
      final a2 = await make('nav_two', 'NAV-TWO-BODY');
      if (a1.isEmpty || a2.isEmpty) return null;
      return (tmp, a1, a2);
    });
    if (prep == null) return;
    addTearDown(() {
      if (prep.$1.existsSync()) prep.$1.deleteSync(recursive: true);
    });
    ArchiveFile item(String fullPath) => ArchiveFile(
          name: fullPath.split('/').last.split('.').first,
          ext: '7z',
          size: '1 KB',
          packed: '1 KB',
          ratio: 0,
          type: '7Z',
          date: '2026-11-23',
          crc: '',
          kind: 'archive',
          path: fullPath.split('/').first,
          color: Colors.indigo,
          fullPath: fullPath,
        );
    final st = AppState(prefs: PreferencesService.memory());
    addTearDown(st.dispose);
    st.openLightbox(
      'nav_one.7z',
      path: prep.$2,
      candidates: [item(prep.$2), item(prep.$3)],
    );
    await tester.pumpWidget(wrap(
      st,
      const Stack(fit: StackFit.expand, children: [A7Lightbox()]),
    ));
    await settle(tester);
    expect(find.textContaining('nav_one.txt'), findsWidgets);

    st.navigateLightbox(1);
    await waitUntilText(tester, 'nav_two.txt');
    expect(find.textContaining('nav_one.txt'), findsNothing);

    st.navigateLightbox(-1);
    await waitUntilText(tester, 'nav_one.txt');
    expect(find.textContaining('nav_two.txt'), findsNothing);
  });

  testWidgets('大于 2MB 的图片条目全量提取预览,不被截断', (tester) async {
    final prep = await tester.runAsync<(Directory, String)?>(() async {
      if (!await engine.isAvailable()) return null;
      final tmp = await Directory.systemTemp.createTemp('a7_big_img_');
      final img = '${tmp.path}/big.png';
      final ffmpeg = BundledToolResolver.execute('ffmpeg');
      if (ffmpeg == null) {
        markTestSkipped('ffmpeg is unavailable');
        return null;
      }
      late final ProcessResult ff;
      try {
        ff = await Process.run(ffmpeg, [
          '-y',
          '-f',
          'lavfi',
          '-i',
          'nullsrc=s=2048x2048,noise=alls=100:allf=t',
          '-frames:v',
          '1',
          img,
        ]);
      } on ProcessException {
        markTestSkipped('ffmpeg is unavailable');
        return null;
      }
      if (ff.exitCode != 0) return null;
      if (File(img).lengthSync() <= 2 * 1024 * 1024) return null;
      final archive = '${tmp.path}/big.7z';
      final created = await engine.create(
        inputs: [img],
        outputPath: archive,
        format: '7z',
        level: 1,
      );
      if (!created.success) return null;
      return (tmp, archive);
    });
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
        entryPath: 'big.png',
        entryName: 'big.png',
      ),
    ));
    await settle(tester, seconds: 25);
    expect(find.textContaining('图片解码失败'), findsNothing);
    expect(find.byType(Image), findsOneWidget);
  });

  testWidgets('归档内容视图双击条目即预览', (tester) async {
    final prep = await tester.runAsync<(Directory, String)?>(() async {
      if (!await engine.isAvailable()) return null;
      final tmp = await Directory.systemTemp.createTemp('a7_dbl_entry_');
      final src = File('${tmp.path}/dbl.txt')
        ..writeAsStringSync('DOUBLE-CLICK-ENTRY-BODY-31');
      final archive = '${tmp.path}/d.7z';
      final created = await engine.create(
        inputs: [src.path],
        outputPath: archive,
        format: '7z',
        level: 1,
      );
      if (!created.success) return null;
      return (tmp, archive);
    });
    if (prep == null) return;
    addTearDown(() {
      if (prep.$1.existsSync()) prep.$1.deleteSync(recursive: true);
    });
    final st = AppState(prefs: PreferencesService.memory());
    addTearDown(st.dispose);
    await tester.pumpWidget(wrap(
      st,
      SizedBox(height: 420, child: ArchiveContentView(path: prep.$2)),
    ));
    await settle(tester);
    final row = find.text('dbl.txt');
    expect(row, findsOneWidget);
    await tester.tap(row);
    await tester.pump(const Duration(milliseconds: 60));
    await tester.tap(row);
    await settle(tester);
    expect(find.textContaining('DOUBLE-CLICK-ENTRY-BODY-31'), findsOneWidget);
  });
}
