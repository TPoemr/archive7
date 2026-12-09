import 'dart:io';

import 'package:archive7/core/archive/archive_models.dart';
import 'package:archive7/core/archive/archive_platform.dart';
import 'package:archive7/core/state/app_state.dart';
import 'package:archive7/core/state/preferences_service.dart';
import 'package:archive7/core/theme/app_theme.dart';
import 'package:archive7/core/theme/theme_extension.dart';
import 'package:archive7/ui/views/archive_content_intake_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

void main() {
  testWidgets('内容接入面板提供邮箱、OA、扫描仪与分类审核入口', (tester) async {
    final fixture = await _open(tester);
    await tester.pumpWidget(_wrap(fixture));
    await tester.pumpAndSettle();
    expect(find.text('内容接入与分类审核'), findsOneWidget);
    expect(find.text('邮箱接入'), findsOneWidget);
    expect(find.text('OA 接入'), findsOneWidget);
    expect(find.text('扫描仪接入'), findsOneWidget);
    expect(_button(tester, 'import-email').onPressed, isNotNull);
    expect(_button(tester, 'import-oa').onPressed, isNotNull);
    expect(_button(tester, 'discover-scanners').onPressed, isNotNull);

    await tester.tap(find.byType(Tab).at(1));
    await tester.pumpAndSettle();
    expect(find.text('分类建议与人工纠偏'), findsOneWidget);
    expect(find.text('待人工审核（${fixture.pending}）'), findsOneWidget);
    expect(find.byKey(ValueKey('suggestion-accept-${fixture.suggestionId}')),
        findsOneWidget);
  });

  testWidgets('读者可查看来源记录但不能接入或审核分类', (tester) async {
    final fixture = await _open(tester, reader: true);
    await tester.pumpWidget(_wrap(fixture));
    await tester.pumpAndSettle();
    expect(find.textContaining('只读：可查看来源记录'), findsOneWidget);
    expect(_button(tester, 'import-email').onPressed, isNull);
    expect(_button(tester, 'import-oa').onPressed, isNull);
    expect(_button(tester, 'capture-scan').onPressed, isNull);
    await tester.tap(find.byType(Tab).at(1));
    await tester.pumpAndSettle();
    expect(_button(tester, 'generate-suggestions').onPressed, isNull);
    expect(
        _button(tester, 'suggestion-accept-${fixture.suggestionId}').onPressed,
        isNull);
    expect(
        _button(tester, 'suggestion-correct-${fixture.suggestionId}').onPressed,
        isNull);
  });
}

Future<_Fixture> _open(WidgetTester tester, {bool reader = false}) async {
  tester.view.physicalSize = const Size(1500, 1100);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final root = Directory.systemTemp.createTempSync('a7-content-ui-');
  addTearDown(() => root.deleteSync(recursive: true));
  final email = File('${root.path}/contract.eml')
    ..writeAsStringSync('''From: finance@example.test
To: archive@example.test
Subject: 采购合同
MIME-Version: 1.0
Content-Type: text/plain; charset=utf-8

采购合同审签，请财务复核。
''');
  late ArchivePlatform platform;
  late int pending;
  late String suggestionId;
  await tester.runAsync(() async {
    platform = await ArchivePlatform.open(
        dataDirectory: Directory('${root.path}/data'));
    await platform.importEmailContent(
      email,
      ArchiveContentIntakeOptions(
        repositoryId: platform.repositories.first.id,
        actor: '',
        acknowledgeDegraded: true,
      ),
    );
    final suggestions = platform.classificationSuggestions(
      status: ClassificationSuggestionStatus.pending,
    );
    pending = suggestions.length;
    suggestionId = suggestions.first.id;
    if (reader) await platform.setRole(ArchiveRole.reader);
  });
  addTearDown(platform.close);
  final state = _State(platform);
  addTearDown(state.dispose);
  return _Fixture(state, recordUnitId(platform), pending, suggestionId);
}

String recordUnitId(ArchivePlatform platform) =>
    platform.contentIntakes().first.unitIds.first;

ButtonStyleButton _button(WidgetTester tester, String key) =>
    tester.widget<ButtonStyleButton>(
        find.byKey(ValueKey(key), skipOffstage: false));

Widget _wrap(_Fixture fixture) => ChangeNotifierProvider<AppState>.value(
      value: fixture.state,
      child: MaterialApp(
        theme: A7ThemeBuilder.build(A7Theme.dark, isDark: true),
        home:
            Scaffold(body: ArchiveContentIntakeDialog(unitId: fixture.unitId)),
      ),
    );

class _Fixture {
  const _Fixture(this.state, this.unitId, this.pending, this.suggestionId);

  final AppState state;
  final String unitId;
  final int pending;
  final String suggestionId;
}

class _State extends AppState {
  _State(this.platform)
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
