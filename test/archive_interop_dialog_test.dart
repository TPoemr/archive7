import 'dart:io';

import 'package:archive7/core/archive/archive_models.dart';
import 'package:archive7/core/archive/archive_platform.dart';
import 'package:archive7/core/state/app_state.dart';
import 'package:archive7/core/state/preferences_service.dart';
import 'package:archive7/core/theme/app_theme.dart';
import 'package:archive7/core/theme/theme_extension.dart';
import 'package:archive7/ui/views/archive_interop_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

void main() {
  testWidgets('互操作面板提供标准包、全文 OCR 与 DIP 利用入口', (tester) async {
    final fixture = await _open(tester);
    await tester.pumpWidget(_wrap(fixture));
    await tester.pumpAndSettle();
    expect(find.text('EAD / METS / PREMIS'), findsOneWidget);
    expect(find.text('XSD/PREMIS 形式化校验'), findsOneWidget);
    expect(
        find.byKey(const ValueKey('validate-standard-formal')), findsOneWidget);
    expect(find.text('全文 / OCR'), findsOneWidget);
    expect(find.text('DIP 利用'), findsOneWidget);

    await _tab(tester, 1);
    expect(find.text('建立／更新全文与 OCR 索引'), findsOneWidget);
    await _tab(tester, 2);
    expect(find.text('提交利用申请'), findsOneWidget);
  });

  testWidgets('读者可申请利用但不能索引或导入导出', (tester) async {
    final fixture = await _open(tester, reader: true);
    await tester.pumpWidget(_wrap(fixture));
    await tester.pumpAndSettle();
    final exportButton = _buttonWithText(tester, '导出标准包');
    expect(exportButton.onPressed, isNull);

    await _tab(tester, 1);
    final indexButton = _buttonWithText(tester, '建立／更新全文与 OCR 索引');
    expect(indexButton.onPressed, isNull);

    await _tab(tester, 2);
    final requestButton = _buttonWithText(tester, '提交利用申请');
    expect(requestButton.onPressed, isNotNull);
  });
}

Future<_Fixture> _open(WidgetTester tester, {bool reader = false}) async {
  tester.view.physicalSize = const Size(1400, 1000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final root = Directory.systemTemp.createTempSync('a7-interop-ui-');
  addTearDown(() => root.deleteSync(recursive: true));
  final source = Directory('${root.path}/source')..createSync();
  File('${source.path}/a.txt').writeAsStringSync('interop ui');
  late ArchivePlatform platform;
  late ArchiveIngestResult result;
  await tester.runAsync(() async {
    platform = await ArchivePlatform.open(
        dataDirectory: Directory('${root.path}/data'));
    result = await platform.ingest(ArchiveIngestRequest(
      repositoryId: 'repository-local',
      accessionTitle: '互操作 UI',
      source: source.path,
      category: '测试',
      fondsCode: 'F0001',
      seriesCode: 'S001',
      title: '互操作 UI',
      description: '',
      creator: '测试',
      date: '2026',
      keywords: '',
      accessLevel: AccessLevel.internal,
      actor: 'admin',
      acknowledgeDegraded: true,
    ));
    if (reader) await platform.setRole(ArchiveRole.reader);
  });
  addTearDown(platform.close);
  final state = _State(platform);
  addTearDown(state.dispose);
  return _Fixture(state, result.units.first.id);
}

ButtonStyleButton _buttonWithText(WidgetTester tester, String text) =>
    tester.widget<ButtonStyleButton>(find.ancestor(
      of: find.text(text),
      matching: find.byWidgetPredicate((widget) => widget is ButtonStyleButton),
    ));

Future<void> _tab(WidgetTester tester, int index) async {
  await tester.tap(find.byType(Tab).at(index));
  await tester.pumpAndSettle();
}

Widget _wrap(_Fixture fixture) => ChangeNotifierProvider<AppState>.value(
      value: fixture.state,
      child: MaterialApp(
        theme: A7ThemeBuilder.build(A7Theme.dark, isDark: true),
        home: Scaffold(body: ArchiveInteropDialog(unitId: fixture.unitId)),
      ),
    );

class _Fixture {
  const _Fixture(this.state, this.unitId);

  final AppState state;
  final String unitId;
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
