import 'dart:io';

import 'package:archive7/core/state/app_state.dart';
import 'package:archive7/core/state/preferences_service.dart';
import 'package:archive7/core/theme/app_theme.dart';
import 'package:archive7/core/theme/theme_extension.dart';
import 'package:archive7/core/vault/vault_service.dart';
import 'package:archive7/engine/process_archive_engine.dart';
import 'package:archive7/ui/wizard/wizard_blocks.dart';
import 'package:archive7/ui/wizard/wizard_field.dart';
import 'package:archive7/ui/wizard/wizard_spec.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

void main() {
  final engine = ProcessArchiveEngine();

  Future<void> settle(WidgetTester t, {int seconds = 15}) async {
    final end = DateTime.now().add(Duration(seconds: seconds));
    var i = 0;
    while (DateTime.now().isBefore(end)) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 120)));
      await t.pump(const Duration(milliseconds: 100));
      i++;
      // 无动画时不能首轮就退：真实子进程 I/O 可能还没回来。
      if (!t.binding.hasScheduledFrame && i > 20) break;
    }
  }

  test('isEncrypted：未加密/内容加密/文件名加密三态', () async {
    if (!await engine.isAvailable()) return;
    final tmp = await Directory.systemTemp.createTemp('a7_enc_detect_');
    addTearDown(() {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });
    final src = File('${tmp.path}/p.txt')..writeAsStringSync('x');
    final plain = '${tmp.path}/plain.7z';
    final content = '${tmp.path}/content.7z';
    final names = '${tmp.path}/names.7z';
    for (final (out, pw, he) in [
      (plain, null, false),
      (content, 'pw1', false),
      (names, 'pw1', true),
    ]) {
      final r = await engine.create(
        inputs: [src.path],
        outputPath: out,
        format: '7z',
        level: 1,
        password: pw,
        encryptContent: pw != null,
        encryptNames: he,
      );
      expect(r.success, isTrue, reason: r.message);
    }
    expect(await engine.isEncrypted(plain), isFalse);
    expect(await engine.isEncrypted(content), isTrue);
    expect(await engine.isEncrypted(names), isTrue);
  });

  testWidgets('密码本查找后密码可见地填入输入框', (tester) async {
    VaultService.listOverride = () async => [
          const VaultEntry(target: '/tmp/some.7z', password: 'pw123'),
        ];
    VaultService.lookupOverride = (t) async => t == '/tmp/some.7z' ? 'pw123' : null;
    addTearDown(() {
      VaultService.listOverride = null;
      VaultService.lookupOverride = null;
    });
    final v = WizardValues();
    final st = AppState(prefs: PreferencesService.memory());
    addTearDown(st.dispose);
    await tester.pumpWidget(ChangeNotifierProvider<AppState>.value(
      value: st,
      child: MaterialApp(
        theme: A7ThemeBuilder.build(A7Theme.dark, isDark: true),
        home: Scaffold(
          body: StatefulBuilder(
            builder: (ctx, setState) => Column(
              children: [
                Builder(
                  builder: (c) => A7Field(
                    context: c,
                    values: v,
                    onChanged: () => setState(() {}),
                  ).text('pw', '解压密码', '如已加密请输入密码'),
                ),
                Builder(
                  builder: (c) => A7Field(
                    context: c,
                    values: v,
                    onChanged: () => setState(() {}),
                  ).vaultLookup('pw', '/tmp/some.7z'),
                ),
              ],
            ),
          ),
        ),
      ),
    ));
    await tester.pump();
    expect(find.widgetWithText(TextField, 'pw123'), findsNothing);
    await tester.tap(find.text('查找'));
    await settle(tester);
    expect(v.get('pw'), 'pw123');
    expect(find.widgetWithText(TextField, 'pw123'), findsOneWidget);
    // flush toast 定时器，避免 test 结束时的 pending timer 断言。
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('加密归档 assist 自动探测并从密码本填入', (tester) async {
    final prep = await tester.runAsync<(Directory, String)?>(() async {
      if (!await engine.isAvailable()) return null;
      final tmp = await Directory.systemTemp.createTemp('a7_assist_');
      final src = File('${tmp.path}/s.txt')..writeAsStringSync('secret');
      final archive = '${tmp.path}/a.7z';
      final r = await engine.create(
        inputs: [src.path],
        outputPath: archive,
        format: '7z',
        level: 1,
        password: 'pw123',
        encryptContent: true,
        encryptNames: true,
      );
      if (!r.success) return null;
      return (tmp, archive);
    });
    if (prep == null) return;
    addTearDown(() {
      VaultService.lookupOverride = null;
      if (prep.$1.existsSync()) prep.$1.deleteSync(recursive: true);
    });
    VaultService.lookupOverride =
        (t) async => t == prep.$2 ? 'pw123' : null;
    final v = WizardValues();
    v.setPaths('f', [prep.$2]);
    final st = AppState(prefs: PreferencesService.memory());
    addTearDown(st.dispose);
    await tester.pumpWidget(ChangeNotifierProvider<AppState>.value(
      value: st,
      child: MaterialApp(
        theme: A7ThemeBuilder.build(A7Theme.dark, isDark: true),
        home: Scaffold(
          body: StatefulBuilder(
            builder: (ctx, setState) => Column(
              children: [
                A7WizardBlocks.extractCryptoAssist(
                    ctx, v, () => setState(() {})),
                Builder(
                  builder: (c) => A7Field(
                    context: c,
                    values: v,
                    onChanged: () => setState(() {}),
                  ).text('pw', '解压密码', '如已加密请输入密码'),
                ),
              ],
            ),
          ),
        ),
      ),
    ));
    await settle(tester, seconds: 20);
    expect(find.textContaining('已从密码本自动填入'), findsOneWidget);
    expect(v.get('pw'), 'pw123');
    expect(find.widgetWithText(TextField, 'pw123'), findsOneWidget);
  });

  testWidgets('未加密归档 assist 明示无需密码', (tester) async {
    final prep = await tester.runAsync<(Directory, String)?>(() async {
      if (!await engine.isAvailable()) return null;
      final tmp = await Directory.systemTemp.createTemp('a7_assist_plain_');
      final src = File('${tmp.path}/s.txt')..writeAsStringSync('open');
      final archive = '${tmp.path}/a.7z';
      final r = await engine.create(
        inputs: [src.path],
        outputPath: archive,
        format: '7z',
        level: 1,
      );
      if (!r.success) return null;
      return (tmp, archive);
    });
    if (prep == null) return;
    addTearDown(() {
      if (prep.$1.existsSync()) prep.$1.deleteSync(recursive: true);
    });
    final v = WizardValues();
    v.setPaths('f', [prep.$2]);
    final st = AppState(prefs: PreferencesService.memory());
    addTearDown(st.dispose);
    await tester.pumpWidget(ChangeNotifierProvider<AppState>.value(
      value: st,
      child: MaterialApp(
        theme: A7ThemeBuilder.build(A7Theme.dark, isDark: true),
        home: Scaffold(
          body: StatefulBuilder(
            builder: (ctx, setState) =>
                A7WizardBlocks.extractCryptoAssist(ctx, v, () => setState(() {})),
          ),
        ),
      ),
    ));
    await settle(tester);
    expect(find.text('该归档未加密，无需密码。'), findsOneWidget);
    expect(v.get('pw'), isNull);
  });
}