import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:archive7/core/state/app_state.dart';
import 'package:archive7/core/state/app_paths.dart';
import 'package:archive7/core/state/models.dart';
import 'package:archive7/core/state/preferences_service.dart';
import 'package:archive7/engine/archive_engine.dart';
import 'package:archive7/engine/archive_service.dart';
import 'package:archive7/engine/process_archive_engine.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('任务控制接线', () {
    test('暂停/继续与动态限速会传到真实任务后端', () async {
      final engine = _ControlledFakeEngine();
      final st = AppState(service: ArchiveService(engine: engine));
      st.setCompressionMemoryLimitMb(2048);
      addTearDown(st.dispose);

      final task = st.addTask(
        name: 'controlled.7z',
        sub: '测试',
        color: Colors.blue,
        op: 'compress',
        source: '/tmp/source.txt',
        output: '/tmp/controlled.7z',
        format: '7z',
      );
      final done = Completer<void>();
      st.runTask(task, onDone: (_) => done.complete());
      await engine.started.future.timeout(const Duration(seconds: 2));

      expect(engine.createTaskId, task.id);
      expect(engine.createSpeedLimit, st.speedLimit);
      expect(engine.createMemoryLimitMb, 2048);

      st.setSpeedLimit(35);
      await Future<void>.delayed(Duration.zero);
      expect(engine.speedLimitUpdates.last, 35);

      await st.toggleTask(task.id);
      expect(task.state, TaskState.paused);
      expect(engine.pauseCalls, 1);

      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(done.isCompleted, isFalse, reason: '暂停后任务不应继续完成');

      await st.toggleTask(task.id);
      expect(engine.resumeCalls, 1);

      await done.future.timeout(const Duration(seconds: 2));
      expect(task.state, TaskState.done);
    });

    test('后端不支持进程控制时不伪造暂停成功', () async {
      final engine = _ControlledFakeEngine(controlSupported: false);
      final st = AppState(service: ArchiveService(engine: engine));
      addTearDown(st.dispose);

      final task = st.addTask(
        name: 'unsupported.7z',
        sub: '测试',
        color: Colors.blue,
        op: 'compress',
        source: '/tmp/source.txt',
        output: '/tmp/unsupported.7z',
        format: '7z',
      );
      st.runTask(task);
      await engine.started.future.timeout(const Duration(seconds: 2));

      await st.toggleTask(task.id);
      expect(task.state, TaskState.running);
      expect(engine.pauseCalls, 0);

      engine.finish();
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });

    test('真实执行失败进入 failed 状态而不是伪装成已暂停', () async {
      final engine = _ControlledFakeEngine(createSuccess: false);
      final st = AppState(service: ArchiveService(engine: engine));
      addTearDown(st.dispose);

      final task = st.addTask(
        name: 'failed.7z',
        sub: '测试失败',
        color: Colors.blue,
        op: 'compress',
        source: '/tmp/source.txt',
        output: '/tmp/failed.7z',
        format: '7z',
      );
      final done = Completer<void>();
      st.runTask(task, onDone: (_) => done.complete());
      await engine.started.future.timeout(const Duration(seconds: 2));
      engine.finish();
      await done.future.timeout(const Duration(seconds: 2));

      expect(task.state, TaskState.failed);
      expect(task.stateLabel, '已失败');
      expect(st.taskHistory.single.ok, isFalse);
    });

    test('取消任务会调用后端并进入 cancelled 状态', () async {
      final engine = _ControlledFakeEngine();
      final st = AppState(service: ArchiveService(engine: engine));
      addTearDown(st.dispose);

      final task = st.addTask(
        name: 'cancel.7z',
        sub: '测试取消',
        color: Colors.blue,
        op: 'compress',
        source: '/tmp/source.txt',
        output: '/tmp/cancel.7z',
        format: '7z',
      );
      final done = Completer<void>();
      st.runTask(task, onDone: (_) => done.complete());
      await engine.started.future.timeout(const Duration(seconds: 2));

      expect(await st.cancelTask(task.id), isTrue);
      expect(task.state, TaskState.cancelled);
      expect(engine.cancelCalls, 1);
      engine.finish();
      await done.future.timeout(const Duration(seconds: 2));
      expect(task.state, TaskState.cancelled);
      expect(st.taskHistory.single.ok, isFalse);
    });
  });

  group('任务历史持久化', () {
    test('真实任务结束后写入 JSON，并在重新打开后恢复', () async {
      final tmp = await Directory.systemTemp.createTemp('a7_history_');
      final previousDataDir = AppPaths.overrideDataDir;
      AppPaths.overrideDataDir = tmp.path;
      addTearDown(() {
        AppPaths.overrideDataDir = previousDataDir;
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });

      final prefs = PreferencesService.open();
      final engine = _ControlledFakeEngine();
      final st = AppState(
        service: ArchiveService(engine: engine),
        prefs: prefs,
      );

      final task = st.addTask(
        name: 'history.7z',
        sub: '正在压缩',
        color: Colors.blue,
        op: 'compress',
        source: '/tmp/source.txt',
        output: '/tmp/history.7z',
        format: '7z',
      );
      final done = Completer<void>();
      st.runTask(task, onDone: (_) => done.complete());
      await engine.started.future.timeout(const Duration(seconds: 2));
      engine.finish();
      await done.future.timeout(const Duration(seconds: 2));

      expect(st.taskHistory, hasLength(1));
      expect(st.taskHistory.single.name, 'history.7z');

      await Future<void>.delayed(const Duration(milliseconds: 500));
      final settingsFile = File(AppPaths.settingsFile());
      expect(settingsFile.existsSync(), isTrue);
      final rawSettings = settingsFile.readAsStringSync();
      expect(rawSettings, contains('history.7z'), reason: rawSettings);

      final reopened = PreferencesService.open();
      final persistedHistory =
          reopened.getMapList(PreferencesService.kTaskHistory);
      expect(persistedHistory, hasLength(1), reason: rawSettings);

      final restored = AppState(prefs: reopened);
      addTearDown(restored.dispose);
      restored.restoreFromPrefs();
      expect(restored.taskHistory, hasLength(1));
      expect(restored.taskHistory.single.name, 'history.7z');
      expect(restored.taskHistory.single.ok, isTrue);
      st.dispose();
    });
  });

  group('7-Zip 真实进程控制', () {
    test('暂停会挂起系统进程，继续后任务正常完成', () async {
      final engine = ProcessArchiveEngine();
      if (!await engine.isAvailable() ||
          !engine.supportsTaskControl ||
          Platform.isWindows) {
        return;
      }

      final tmp = await Directory.systemTemp.createTemp('a7_pause_real_');
      addTearDown(() async {
        await engine.resumeTask('pause-real');
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });

      final source = File('${tmp.path}/payload.bin');
      await source.writeAsBytes(_payload(16 * 1024 * 1024), flush: true);

      final future = engine.create(
        inputs: [source.path],
        outputPath: '${tmp.path}/paused.7z',
        format: '7z',
        level: 9,
        taskId: 'pause-real',
        speedLimit: 100,
      );
      final active = await _waitFor(
        () => engine.isTaskActive('pause-real'),
        const Duration(seconds: 5),
      );
      expect(active, isTrue, reason: '未观察到真实 7-Zip 子进程');

      expect(await engine.pauseTask('pause-real'), isTrue);
      expect(engine.isTaskSuspended('pause-real'), isTrue);

      var completed = false;
      unawaited(future.then((_) => completed = true));
      await Future<void>.delayed(const Duration(milliseconds: 600));
      expect(completed, isFalse, reason: '系统进程挂起后任务仍在运行');
      expect(engine.isTaskSuspended('pause-real'), isTrue);

      expect(await engine.resumeTask('pause-real'), isTrue);
      final result = await future.timeout(const Duration(seconds: 30));
      expect(result.success, isTrue, reason: result.message);
      expect(File('${tmp.path}/paused.7z').existsSync(), isTrue);
    });

    test('限速会周期性挂起真实进程', () async {
      final engine = ProcessArchiveEngine();
      if (!await engine.isAvailable() ||
          !engine.supportsTaskControl ||
          Platform.isWindows) {
        return;
      }

      final tmp = await Directory.systemTemp.createTemp('a7_limit_real_');
      addTearDown(() async {
        await engine.resumeTask('limited-real');
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });

      final source = File('${tmp.path}/payload.bin');
      await source.writeAsBytes(_payload(16 * 1024 * 1024), flush: true);
      final sw = Stopwatch()..start();
      final future = engine.create(
        inputs: [source.path],
        outputPath: '${tmp.path}/limited.7z',
        format: '7z',
        level: 9,
        taskId: 'limited-real',
        speedLimit: 100,
      );

      final active = await _waitFor(
        () => engine.isTaskActive('limited-real'),
        const Duration(seconds: 5),
      );
      expect(active, isTrue, reason: '未观察到限速中的真实 7-Zip 子进程');
      expect(
        await engine.setTaskSpeedLimit('limited-real', 20),
        isTrue,
        reason: '运行中任务应能动态更新限速',
      );

      var sawRunning = false;
      var sawSuspended = false;
      while (engine.isTaskActive('limited-real')) {
        if (engine.isTaskSuspended('limited-real')) {
          sawSuspended = true;
        } else {
          sawRunning = true;
        }
        if (sawRunning && sawSuspended) break;
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }

      final result = await future.timeout(const Duration(seconds: 30));
      sw.stop();
      expect(result.success, isTrue, reason: result.message);
      expect(sawSuspended, isTrue, reason: '限速没有挂起真实进程');
      expect(sawRunning, isTrue, reason: '限速没有恢复进程运行窗口');
      expect(
        sw.elapsed,
        greaterThan(const Duration(milliseconds: 150)),
        reason: '20% 限速应产生可观察的初始暂停',
      );
    });

    test('全局限速协调多个任务，不会让每个任务各自使用完整占空比', () async {
      final engine = ProcessArchiveEngine();
      if (!await engine.isAvailable() ||
          !engine.supportsTaskControl ||
          Platform.isWindows) {
        return;
      }
      final tmp = await Directory.systemTemp.createTemp('a7_global_speed_');
      addTearDown(() async {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });
      final a = File('${tmp.path}/a.bin');
      final b = File('${tmp.path}/b.bin');
      await a.writeAsBytes(_payload(12 * 1024 * 1024), flush: true);
      await b.writeAsBytes(_payload(12 * 1024 * 1024), flush: true);

      final fa = engine.create(
        inputs: [a.path],
        outputPath: '${tmp.path}/a.7z',
        format: '7z',
        level: 9,
        taskId: 'global-a',
        speedLimit: 25,
      );
      final fb = engine.create(
        inputs: [b.path],
        outputPath: '${tmp.path}/b.7z',
        format: '7z',
        level: 9,
        taskId: 'global-b',
        speedLimit: 25,
      );
      expect(
        await _waitFor(
          () =>
              engine.isTaskActive('global-a') &&
              engine.isTaskActive('global-b'),
          const Duration(seconds: 5),
        ),
        isTrue,
      );

      var bothRunning = 0;
      for (var i = 0; i < 100; i++) {
        if (!engine.isTaskActive('global-a') ||
            !engine.isTaskActive('global-b')) {
          break;
        }
        if (!engine.isTaskSuspended('global-a') &&
            !engine.isTaskSuspended('global-b')) {
          bothRunning++;
        }
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(
        bothRunning,
        lessThanOrEqualTo(2),
        reason: '全局 25% 限速时两个任务不应同时占用完整工作周期',
      );
      await engine.setTaskSpeedLimit('global-a', 100);
      await engine.setTaskSpeedLimit('global-b', 100);
      final results = await Future.wait([
        fa.timeout(const Duration(seconds: 30)),
        fb.timeout(const Duration(seconds: 30)),
      ]);
      expect(results.every((result) => result.success), isTrue);
    });

    test('取消会终止真实 7-Zip 子进程', () async {
      final engine = ProcessArchiveEngine();
      if (!await engine.isAvailable() || !engine.supportsTaskControl) return;

      final tmp = await Directory.systemTemp.createTemp('a7_cancel_real_');
      addTearDown(() async {
        if (tmp.existsSync()) await tmp.delete(recursive: true);
      });
      final source = File('${tmp.path}/payload.bin');
      final random = Random(19);
      await source.writeAsBytes(
        List<int>.generate(8 * 1024 * 1024, (_) => random.nextInt(256)),
        flush: true,
      );

      final future = engine.create(
        inputs: [source.path],
        outputPath: '${tmp.path}/cancelled.7z',
        format: '7z',
        level: 9,
        taskId: 'cancel-real',
        speedLimit: 100,
      );
      final active = await _waitFor(
        () => engine.isTaskActive('cancel-real'),
        const Duration(seconds: 5),
      );
      expect(active, isTrue);
      expect(await engine.cancelTask('cancel-real'), isTrue);

      final result = await future.timeout(const Duration(seconds: 10));
      expect(result.success, isFalse);
    });
  });
}

Future<bool> _waitFor(
  bool Function() condition,
  Duration timeout,
) async {
  final sw = Stopwatch()..start();
  while (sw.elapsed < timeout) {
    if (condition()) return true;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  return condition();
}

List<int> _payload(int size) {
  var seed = 0x51a7c0de;
  return List<int>.generate(size, (_) {
    seed = (seed * 1103515245 + 12345) & 0x7fffffff;
    return seed & 0xff;
  });
}

class _ControlledFakeEngine extends ArchiveEngine {
  _ControlledFakeEngine({
    this.controlSupported = true,
    this.createSuccess = true,
  });

  final bool controlSupported;
  final bool createSuccess;
  final Completer<void> started = Completer<void>();
  final Completer<void> _finished = Completer<void>();
  final List<int> speedLimitUpdates = <int>[];

  String? createTaskId;
  int? createSpeedLimit;
  int? createMemoryLimitMb;
  int pauseCalls = 0;
  int resumeCalls = 0;
  int cancelCalls = 0;

  void finish() {
    if (!_finished.isCompleted) _finished.complete();
  }

  @override
  String get name => '测试归档引擎';

  @override
  bool get supportsTaskControl => controlSupported;

  @override
  Future<bool> isAvailable() async => true;

  @override
  Future<List<String>> supportedFormats() async => const ['7z'];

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
    createTaskId = taskId;
    createSpeedLimit = speedLimit;
    createMemoryLimitMb = memoryLimitMb;
    if (!started.isCompleted) started.complete();
    await _finished.future;
    return createSuccess
        ? ArchiveResult.ok
        : const ArchiveResult(success: false, message: '模拟后端失败');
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
    if (!controlSupported) return false;
    pauseCalls++;
    return true;
  }

  @override
  Future<bool> resumeTask(String taskId) async {
    if (!controlSupported) return false;
    resumeCalls++;
    finish();
    return true;
  }

  @override
  Future<bool> setTaskSpeedLimit(String taskId, int speedLimit) async {
    speedLimitUpdates.add(speedLimit);
    return true;
  }

  @override
  Future<bool> cancelTask(String taskId) async {
    cancelCalls++;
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
