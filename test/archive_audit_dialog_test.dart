import 'dart:io';

import 'package:archive7/core/archive/archive_models.dart';
import 'package:archive7/core/archive/archive_platform.dart';
import 'package:archive7/core/state/app_state.dart';
import 'package:archive7/core/state/preferences_service.dart';
import 'package:archive7/core/theme/app_theme.dart';
import 'package:archive7/core/theme/theme_extension.dart';
import 'package:archive7/ui/views/archive_audit_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

void main() {
  testWidgets('三个审计页签、预览概览与真实隔离平台状态可用', (tester) async {
    final fixture = await _openFixture(tester);
    late Map<String, Object?> chain;
    await tester.runAsync(() async {
      chain = fixture.platform.auditChainSummary();
    });
    await _mount(tester, fixture);

    expect(find.text('审计链与签名'), findsOneWidget);
    expect(find.text('外部锚点'), findsOneWidget);
    expect(find.text('合规与保留证明'), findsOneWidget);
    expect(find.text('审计链完整'), findsOneWidget);
    expect(
      tester.widget<Text>(find.byKey(const ValueKey('audit-chain-head'))).data,
      chain['head'],
    );
    expect(
      tester
          .widget<Text>(find.byKey(const ValueKey('audit-chain-length')))
          .data,
      '${chain['length']}',
    );
    expect(
      tester.widget<Text>(find.byKey(const ValueKey('audit-key-id'))).data,
      '不可用',
    );
    expect(
      tester
          .widget<Text>(find.byKey(const ValueKey('audit-key-fingerprint')))
          .data,
      '不可用',
    );
    expect(find.text('导出签名审计包'), findsOneWidget);
    expect(find.text('验证所选审计包'), findsOneWidget);
    expect(
        find.byKey(const ValueKey('audit-trusted-public-key')), findsOneWidget);
    expect(find.textContaining('不能证明签发身份'), findsOneWidget);

    await _openTab(tester, 1);
    expect(find.text('创建外部锚点'), findsOneWidget);
    expect(find.byKey(const ValueKey('anchor-url')), findsOneWidget);
    expect(find.byKey(const ValueKey('anchor-token')), findsOneWidget);
    expect(find.byKey(const ValueKey('anchor-file')), findsOneWidget);
    expect(find.byKey(const ValueKey('anchor-https')), findsOneWidget);

    await _openTab(tester, 2);
    expect(find.text('合规预览'), findsOneWidget);
    expect(find.text('保留证明'), findsOneWidget);
    expect(find.text('治理'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.text('DIP 与互操作'),
      240,
      scrollable: find.byType(Scrollable).last,
    );
    await tester.pumpAndSettle();
    expect(find.text('保全与修复'), findsOneWidget);
    expect(find.text('DIP 与互操作'), findsOneWidget);
    expect(find.byKey(const ValueKey('generate-compliance-report')),
        findsOneWidget);
    expect(
        find.byKey(const ValueKey('verify-compliance-report')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('读者禁用导出、锚点和报告生成，但验证保持可用', (tester) async {
    final fixture = await _openFixture(tester, reader: true);
    await _mount(tester, fixture);

    expect(_button(tester, 'export-audit-package').onPressed, isNull);
    expect(_button(tester, 'verify-audit-package').onPressed, isNotNull);
    expect(find.textContaining('只读：可验证，不可签名或生成'), findsOneWidget);

    await _openTab(tester, 1);
    expect(_button(tester, 'anchor-file').onPressed, isNull);
    expect(_button(tester, 'anchor-https').onPressed, isNull);
    expect(
      tester
          .widget<TextField>(find.byKey(const ValueKey('anchor-url')))
          .enabled,
      isFalse,
    );
    expect(
      tester
          .widget<TextField>(find.byKey(const ValueKey('anchor-token')))
          .enabled,
      isFalse,
    );

    await _openTab(tester, 2);
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('generate-compliance-report')),
      300,
      scrollable: find.byType(Scrollable).last,
    );
    await tester.pumpAndSettle();
    expect(_button(tester, 'generate-compliance-report').onPressed, isNull);
    expect(_button(tester, 'verify-compliance-report').onPressed, isNotNull);
    expect(tester.takeException(), isNull);
  });
}

Future<_Fixture> _openFixture(WidgetTester tester,
    {bool reader = false}) async {
  tester.view.physicalSize = const Size(1400, 1000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final root = Directory.systemTemp.createTempSync('a7-audit-ui-');
  addTearDown(() => root.deleteSync(recursive: true));
  late ArchivePlatform platform;
  await tester.runAsync(() async {
    platform = await ArchivePlatform.open(
      dataDirectory: Directory('${root.path}/data'),
    );
    if (reader) await platform.setRole(ArchiveRole.reader);
  });
  addTearDown(platform.close);
  final state = _PlatformAppState(platform);
  addTearDown(state.dispose);
  return _Fixture(platform, state);
}

Future<void> _mount(WidgetTester tester, _Fixture fixture) async {
  await tester.pumpWidget(_wrap(fixture));
  for (var attempt = 0;
      attempt < 50 &&
          find.byKey(const ValueKey('audit-chain-head')).evaluate().isEmpty;
      attempt++) {
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await tester.pump(const Duration(milliseconds: 10));
  }
  await tester.pumpAndSettle();
}

ButtonStyleButton _button(WidgetTester tester, String key) =>
    tester.widget<ButtonStyleButton>(find.byKey(ValueKey(key)));

Future<void> _openTab(WidgetTester tester, int index) async {
  await tester.tap(find.byType(Tab).at(index));
  await tester.pumpAndSettle();
}

Widget _wrap(_Fixture fixture) => ChangeNotifierProvider<AppState>.value(
      value: fixture.state,
      child: MaterialApp(
        theme: A7ThemeBuilder.build(A7Theme.dark, isDark: true),
        home:
            const Scaffold(body: ArchiveAuditDialog(unitId: 'audit-unit-test')),
      ),
    );

class _Fixture {
  const _Fixture(this.platform, this.state);

  final ArchivePlatform platform;
  final AppState state;
}

class _PlatformAppState extends AppState {
  _PlatformAppState(this.platform)
      : super(
          prefs: PreferencesService.memory(),
          volumeLoader: () async => const [],
          archiveMountLoader: () => const [],
        );

  final ArchivePlatform platform;

  @override
  ArchivePlatform get archivePlatform => platform;

  @override
  bool get archiveReady => platform.ready;

  @override
  String? get archiveRootPath => platform.root.path;
}
