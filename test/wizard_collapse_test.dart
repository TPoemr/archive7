import 'dart:async';
import 'dart:io';

import 'package:archive7/core/state/app_state.dart';
import 'package:archive7/core/state/models.dart';
import 'package:archive7/core/state/preferences_service.dart';
import 'package:archive7/core/theme/app_theme.dart';
import 'package:archive7/core/theme/theme_extension.dart';
import 'package:archive7/engine/archive_engine.dart';
import 'package:archive7/engine/archive_service.dart';
import 'package:archive7/ui/wizard/wizard_host.dart';
import 'package:archive7/ui/wizard/wizard_spec.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

void main() {
  late Directory tmp;
  late File source;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('a7_wizard_collapse_');
    source = File('${tmp.path}/payload.txt')..writeAsStringSync('archive7');
  });

  tearDown(() async {
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  testWidgets('执行中只收起向导浮层，任务仍可暂停并自动展开结果', (tester) async {
    tester.view.physicalSize = const Size(1280, 820);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final engine = _ControlledFakeEngine();
    final state = AppState(
      service: ArchiveService(engine: engine),
      prefs: PreferencesService.memory(),
    );
    addTearDown(state.dispose);
    state.openWizard('新建压缩包', initialPaths: [source.path]);
    var backgroundTapped = false;

    await tester.pumpWidget(
      ChangeNotifierProvider<AppState>.value(
        value: state,
        child: MaterialApp(
          theme: A7ThemeBuilder.build(A7Theme.dark, isDark: true),
          home: Scaffold(
            body: Stack(
              children: [
                Positioned(
                  left: 24,
                  top: 24,
                  child: TextButton(
                    key: const ValueKey('background-action'),
                    onPressed: () => backgroundTapped = true,
                    child: const Text('主界面操作'),
                  ),
                ),
                Positioned.fill(
                  child: A7WizardHost(specBuilder: (_) => _testSpec()),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(find.byKey(const ValueKey('wizard-collapse')), findsNothing);
    await _advanceToProgress(tester, engine, state);

    expect(find.byKey(const ValueKey('wizard-collapse')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('wizard-collapse')));
    await tester.pump();

    expect(find.byKey(const ValueKey('wizard-collapsed')), findsOneWidget);
    expect(find.text('展开向导'), findsNothing);
    expect(find.byKey(const ValueKey('wizard-expand')), findsOneWidget);
    expect(state.tasks.single.state, TaskState.running);
    await tester.tap(find.byKey(const ValueKey('background-action')));
    expect(backgroundTapped, isTrue);

    await tester.tap(find.byKey(const ValueKey('wizard-toggle-task')));
    await tester.pump();
    expect(engine.pauseCalls, 1);
    expect(state.tasks.single.state, TaskState.paused);
    expect(find.text('继续'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('wizard-toggle-task')));
    await tester.pump();
    expect(engine.resumeCalls, 1);
    await _pumpUntil(
      tester,
      () => state.tasks.single.state == TaskState.done,
    );
    await _waitForUi(
      tester,
      () => find.byKey(const ValueKey('wizard-collapsed')).evaluate().isEmpty,
    );

    expect(find.byKey(const ValueKey('wizard-collapsed')), findsNothing);
    expect(find.text('压缩完成'), findsWidgets);
  });

  testWidgets('紧凑任务卡取消会停止真实后端并回到取消结果页', (tester) async {
    tester.view.physicalSize = const Size(1280, 820);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final engine = _ControlledFakeEngine(cancelFinishesProcess: true);
    final state = AppState(
      service: ArchiveService(engine: engine),
      prefs: PreferencesService.memory(),
    );
    addTearDown(state.dispose);
    state.openWizard('新建压缩包', initialPaths: [source.path]);

    await tester.pumpWidget(
      ChangeNotifierProvider<AppState>.value(
        value: state,
        child: MaterialApp(
          theme: A7ThemeBuilder.build(A7Theme.dark, isDark: true),
          home: Scaffold(
            body: Stack(
              children: [
                Positioned.fill(
                  child: A7WizardHost(specBuilder: (_) => _testSpec()),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
    await _advanceToProgress(tester, engine, state);

    await tester.tap(find.byKey(const ValueKey('wizard-collapse')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('wizard-cancel-task')));
    await tester.pump();

    expect(find.text('取消当前任务？'), findsOneWidget);
    await tester.tap(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.widgetWithText(FilledButton, '取消任务'),
      ),
    );
    await tester.pump();
    await _pumpUntil(
      tester,
      () => state.tasks.single.state == TaskState.cancelled,
    );
    await _waitForUi(
      tester,
      () => find.byKey(const ValueKey('wizard-collapsed')).evaluate().isEmpty,
    );

    expect(engine.cancelCalls, 1);
    expect(find.byKey(const ValueKey('wizard-collapsed')), findsNothing);
    expect(find.text('已取消'), findsWidgets);
  });
}

Future<void> _advanceToProgress(
  WidgetTester tester,
  _ControlledFakeEngine engine,
  AppState state,
) async {
  expect(find.text('确认信息'), findsWidgets);
  expect(find.widgetWithText(InkWell, '开始压缩'), findsOneWidget);
  final start = tester.widget<InkWell>(
    find.widgetWithText(InkWell, '开始压缩'),
  );
  expect(start.onTap, isNotNull);
  await tester.runAsync(
    () async {
      start.onTap!();
      for (var i = 0; i < 100 && !engine.started.isCompleted; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    },
  );
  await tester.pump();
  expect(
    state.tasks,
    isNotEmpty,
    reason: '向导未创建任务，当前提示：${state.toastMessage}',
  );
  expect(engine.started.isCompleted, isTrue, reason: '归档后端未被调用');
}

WizardSpec _testSpec() => WizardSpec(
      name: '新建压缩包',
      cplx: 2,
      sub: '测试受控向导',
      steps: [
        WizardStep(
          title: '确认信息',
          sub: '确认后执行',
          next: '开始压缩',
          confirm: true,
          body: (_, __, ___) => const Text('准备开始压缩'),
        ),
        WizardStep(
          title: '正在压缩',
          sub: '后台任务执行中',
          progress: true,
          body: (_, __, ___) => const Text('压缩进度'),
        ),
        WizardStep(
          title: '压缩完成',
          sub: '归档已创建',
          result: true,
          body: (_, __, ___) => const Text('完成结果'),
        ),
      ],
    );

Future<void> _pumpUntil(
  WidgetTester tester,
  bool Function() condition,
) async {
  for (var i = 0; i < 100 && !condition(); i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump(const Duration(milliseconds: 20));
  }
  expect(condition(), isTrue, reason: '等待异步任务状态超时');
}

Future<void> _waitForUi(
  WidgetTester tester,
  bool Function() condition,
) async {
  for (var i = 0; i < 100 && !condition(); i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump(const Duration(milliseconds: 20));
  }
  expect(condition(), isTrue, reason: '等待界面自动展开超时');
}

class _ControlledFakeEngine extends ArchiveEngine {
  _ControlledFakeEngine({this.cancelFinishesProcess = false});

  final bool cancelFinishesProcess;
  final Completer<void> started = Completer<void>();
  final Completer<void> _finished = Completer<void>();

  int pauseCalls = 0;
  int resumeCalls = 0;
  int cancelCalls = 0;

  void finish() {
    if (!_finished.isCompleted) _finished.complete();
  }

  @override
  String get name => '向导收起测试引擎';

  @override
  bool get supportsTaskControl => true;

  @override
  Future<bool> isAvailable() async => true;

  @override
  Future<List<String>> supportedFormats() async => const ['7z', 'zip'];

  @override
  Future<List<ArchiveEntry>> list(
    String dir, {
    ArchiveQueryOptions? options,
  }) async =>
      const [];

  @override
  Future<List<ArchiveEntry>> listInside(String archivePath) async => const [];

  @override
  Future<ArchiveResult> create({
    required List<String> inputs,
    required String outputPath,
    required String format,
    int level = 6,
    bool encryptContent = false,
    bool encryptNames = false,
    String? password,
    int? volumeSize,
    String? taskId,
    int speedLimit = 100,
    int? memoryLimitMb,
    int? threads,
    bool preservePosixMeta = false,
    TarNameConflictPolicy tarNameConflict = TarNameConflictPolicy.reject,
    ArchiveProgress? onProgress,
  }) async {
    if (!started.isCompleted) started.complete();
    await _finished.future;
    return ArchiveResult.ok;
  }

  @override
  Future<ArchiveResult> extract({
    required String archivePath,
    required String outputDir,
    String? password,
    bool keepStructure = true,
    bool createSubFolder = true,
    OverwritePolicy overwrite = OverwritePolicy.ask,
    String? taskId,
    int speedLimit = 100,
    int stripComponents = 0,
    ArchiveProgress? onProgress,
  }) async =>
      ArchiveResult.ok;

  @override
  Future<ArchiveResult> test(
    String archivePath, {
    String? password,
    String? taskId,
    int speedLimit = 100,
  }) async =>
      ArchiveResult.ok;

  @override
  Future<bool> pauseTask(String taskId) async {
    pauseCalls++;
    return true;
  }

  @override
  Future<bool> resumeTask(String taskId) async {
    resumeCalls++;
    finish();
    return true;
  }

  @override
  Future<bool> setTaskSpeedLimit(String taskId, int speedLimit) async => true;

  @override
  Future<bool> cancelTask(String taskId) async {
    cancelCalls++;
    if (cancelFinishesProcess) finish();
    return true;
  }

  @override
  Future<Map<String, String>> hash(
    String path,
    List<String> algorithms,
  ) async =>
      const {};

  @override
  String buildCommand({
    required String operation,
    required String source,
    required String output,
    String format = '7z',
    int level = 5,
    bool recursive = true,
    bool showProgress = false,
    bool overwrite = true,
  }) =>
      '7zz $operation';
}
