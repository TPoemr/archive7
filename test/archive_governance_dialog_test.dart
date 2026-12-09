import 'dart:io';

import 'package:archive7/core/archive/archive_models.dart';
import 'package:archive7/core/archive/archive_platform.dart';
import 'package:archive7/core/state/app_state.dart';
import 'package:archive7/core/state/preferences_service.dart';
import 'package:archive7/core/theme/app_theme.dart';
import 'package:archive7/core/theme/theme_extension.dart';
import 'package:archive7/ui/views/archive_governance_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

void main() {
  testWidgets('五个治理页签、本地归属声明和报告概览可用', (tester) async {
    final fixture = await _openFixture(tester, '治理页签');
    await tester.pumpWidget(_wrap(fixture));
    await tester.pumpAndSettle();

    expect(find.text('期限策略'), findsWidgets);
    expect(find.text('Legal Hold'), findsOneWidget);
    expect(find.text('处置审批'), findsOneWidget);
    expect(find.text('物理处置'), findsOneWidget);
    expect(find.text('治理报告'), findsOneWidget);
    expect(find.textContaining('不等同于登录身份或统一身份平台'), findsOneWidget);
    expect(find.text('尚未分配'), findsOneWidget);

    await _openTab(tester, 3);
    expect(find.text('物理处置'), findsWidgets);
    expect(find.byKey(const ValueKey('request-physical')), findsOneWidget);

    await _openTab(tester, 4);
    expect(find.text('治理概览'), findsOneWidget);
    expect(find.text('审计链完整'), findsOneWidget);
    expect(find.byKey(const ValueKey('export-report')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('读者只读：治理写入控件全部禁用', (tester) async {
    final fixture =
        await _openFixture(tester, '读者治理', reader: true, expired: true);
    await tester.pumpWidget(_wrap(fixture));
    await tester.pumpAndSettle();

    final selector = tester.widget<DropdownButton<String>>(
        find.byKey(const ValueKey('operator-selector')));
    expect(selector.onChanged, isNull);
    expect(
        tester
            .widget<ButtonStyleButton>(
                find.byKey(const ValueKey('add-operator')))
            .onPressed,
        isNull);
    expect(
        tester
            .widget<ButtonStyleButton>(
                find.byKey(const ValueKey('assign-policy')))
            .onPressed,
        isNull);

    await _openTab(tester, 1);
    expect(
        tester
            .widget<TextField>(find.byKey(const ValueKey('hold-reason')))
            .enabled,
        isFalse);
    expect(
        tester
            .widget<ButtonStyleButton>(
                find.byKey(const ValueKey('create-hold')))
            .onPressed,
        isNull);

    await _openTab(tester, 2);
    expect(
        tester
            .widget<ButtonStyleButton>(
                find.byKey(const ValueKey('request-disposition')))
            .onPressed,
        isNull);

    await _openTab(tester, 3);
    expect(
        tester
            .widget<ButtonStyleButton>(
                find.byKey(const ValueKey('request-physical')))
            .onPressed,
        isNull);

    await _openTab(tester, 4);
    expect(
        tester
            .widget<ButtonStyleButton>(
                find.byKey(const ValueKey('export-report')))
            .onPressed,
        isNotNull);
  });
}

Future<_Fixture> _openFixture(
  tester,
  String title, {
  bool reader = false,
  bool expired = false,
}) async {
  tester.view.physicalSize = const Size(1400, 1000);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  final root = Directory.systemTemp.createTempSync('a7-governance-ui-');
  addTearDown(() => root.deleteSync(recursive: true));
  final source = Directory('${root.path}/source')..createSync();
  File('${source.path}/evidence.txt').writeAsStringSync('governance evidence');
  late ArchivePlatform platform;
  late ArchiveIngestResult ingested;
  await tester.runAsync(() async {
    platform = await ArchivePlatform.open(
        dataDirectory: Directory('${root.path}/data'));
    ingested = await platform.ingest(ArchiveIngestRequest(
      repositoryId: 'repository-local',
      accessionTitle: title,
      source: source.path,
      category: '治理 UI',
      fondsCode: 'F0001',
      seriesCode: 'S001',
      title: title,
      description: '',
      creator: '测试',
      date: '2020',
      keywords: '',
      accessLevel: AccessLevel.internal,
      actor: 'admin',
      acknowledgeDegraded: true,
    ));
    if (expired) {
      final policy = await platform.createRetentionPolicy(
        code: 'EXPIRED',
        name: '已到期策略',
        trigger: RetentionTrigger.creation,
        years: 1,
        permanent: false,
      );
      await platform.assignRetentionPolicy(ingested.units.first.id, policy.id,
          triggerDate: DateTime.utc(2020));
    }
    if (reader) await platform.setRole(ArchiveRole.reader);
  });
  addTearDown(platform.close);
  final state = _PlatformAppState(platform);
  addTearDown(state.dispose);
  return _Fixture(platform, state, root, ingested.units.first.id);
}

Future<void> _openTab(tester, int index) async {
  await tester.tap(find.byType(Tab).at(index));
  await tester.pumpAndSettle();
}

Widget _wrap(_Fixture fixture) => ChangeNotifierProvider<AppState>.value(
      value: fixture.state,
      child: MaterialApp(
        theme: A7ThemeBuilder.build(A7Theme.dark, isDark: true),
        home: Scaffold(body: ArchiveGovernanceDialog(unitId: fixture.unitId)),
      ),
    );

class _Fixture {
  const _Fixture(this.platform, this.state, this.root, this.unitId);

  final ArchivePlatform platform;
  final AppState state;
  final Directory root;
  final String unitId;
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
