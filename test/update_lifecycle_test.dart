import 'dart:io';

import 'package:archive7/core/update/update_installer.dart';
import 'package:archive7/core/update/update_lifecycle.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeInstaller extends UpdateInstaller {
  _FakeInstaller() : super(installRoot: '/tmp/a7-fake');

  String? rolledBack;
  String? scheduledMarker;
  String rollbackBackupPath = '/tmp/a7-rollback-failed';

  @override
  Future<UpdateInstallResult> rollback(String backupPath) async {
    rolledBack = backupPath;
    return UpdateInstallResult(
      ok: true,
      message: '已回滚',
      backupPath: rollbackBackupPath,
      completionMarker: scheduledMarker ?? '',
      needsRestart: true,
    );
  }
}

void main() {
  test('基准包版本匹配检查与保存', () async {
    final tmp = await Directory.systemTemp.createTemp('a7_lifecycle_');
    final lifecycle = UpdateLifecycle(dir: '${tmp.path}/update');
    try {
      final source = File('${tmp.path}/package.tar.gz')
        ..writeAsBytesSync(List<int>.filled(2048, 7));
      await lifecycle.saveBase(source, '7.7.7+27');
      expect(await lifecycle.hasUsableBase('7.7.7+27'), isTrue);
      expect(await lifecycle.hasUsableBase('7.7.8+28'), isFalse);
    } finally {
      await tmp.delete(recursive: true);
    }
  });

  test('健康标记使用完成标记派生路径且不会提前清除 pending', () async {
    final tmp = await Directory.systemTemp.createTemp('a7_lifecycle_healthy_');
    final lifecycle = UpdateLifecycle(dir: '${tmp.path}/update');
    final marker = File('${tmp.path}/backup.complete');
    final healthy = File(UpdateLifecycle.healthMarkerPath(marker.path));
    try {
      expect(healthy.path, '${marker.path}.healthy');
      await lifecycle.markPending(
        backupPath: '${tmp.path}/backup',
        version: '8.0.0',
        completionMarker: marker.path,
      );
      await marker.writeAsString('ok');

      await lifecycle.markStartupHealthy();
      expect(healthy.readAsStringSync(), 'ok');
      expect(lifecycle.hasPending, isTrue, reason: 'Dart 启动后仍应保留 30 秒无崩溃观察期');

      await lifecycle.confirmHealthy();
      expect(healthy.existsSync(), isTrue);
      expect(lifecycle.hasPending, isFalse);
    } finally {
      await tmp.delete(recursive: true);
    }
  });

  test('重复 pending 会清除旧健康标记，健康写入失败则保留 pending', () async {
    final tmp = await Directory.systemTemp.createTemp('a7_lifecycle_stale_');
    final lifecycle = UpdateLifecycle(dir: '${tmp.path}/update');
    final marker = File('${tmp.path}/backup.complete');
    final healthy = File(UpdateLifecycle.healthMarkerPath(marker.path));
    try {
      await lifecycle.markPending(
        backupPath: '${tmp.path}/backup',
        version: '8.0.0',
        completionMarker: marker.path,
      );
      await healthy.writeAsString('stale');
      await lifecycle.markPending(
        backupPath: '${tmp.path}/backup',
        version: '8.0.1',
        completionMarker: marker.path,
      );
      expect(healthy.existsSync(), isFalse);

      final blockedParent = File('${tmp.path}/not-a-directory')
        ..writeAsStringSync('blocked');
      await lifecycle.markPending(
        backupPath: '${tmp.path}/backup',
        version: '8.0.2',
        completionMarker: '${blockedParent.path}/backup.complete',
      );
      await expectLater(
        lifecycle.confirmHealthy(),
        throwsA(isA<FileSystemException>()),
      );
      expect(lifecycle.hasPending, isTrue, reason: '监护未收到健康信号时必须保留回滚所需状态');
    } finally {
      await tmp.delete(recursive: true);
    }
  });

  test('Windows 助手未完成或失败时不会提前确认更新健康', () async {
    final tmp = await Directory.systemTemp.createTemp('a7_lifecycle_marker_');
    final installer = _FakeInstaller();
    final lifecycle = UpdateLifecycle(
      dir: '${tmp.path}/update',
      installer: installer,
    );
    final marker = File('${tmp.path}/backup.complete');
    try {
      await lifecycle.markPending(
        backupPath: '${tmp.path}/backup',
        version: '8.0.0',
        completionMarker: marker.path,
      );
      expect(await lifecycle.isSwapComplete(), isFalse);
      expect(await lifecycle.handleStartup(crashTime: null), isNull);
      expect(installer.rolledBack, isNull);

      await marker.writeAsString('failed');
      final failed = await lifecycle.handleStartup(crashTime: null);
      expect(failed?.ok, isFalse);
      expect(lifecycle.hasPending, isFalse);
      expect(installer.rolledBack, isNull);

      await lifecycle.markPending(
        backupPath: '${tmp.path}/backup',
        version: '8.0.0',
        completionMarker: marker.path,
      );
      await marker.writeAsString('ok');
      expect(await lifecycle.isSwapComplete(), isTrue);
      expect(await lifecycle.handleStartup(crashTime: null), isNull);
      expect(
        await lifecycle.handleStartup(
          crashTime:
              DateTime.now().toUtc().subtract(const Duration(minutes: 1)),
        ),
        isNull,
      );
      expect(installer.rolledBack, isNull);
      expect(lifecycle.hasPending, isTrue);
    } finally {
      await tmp.delete(recursive: true);
    }
  });

  test('Windows 自动回滚等待助手完成并保留原恢复路径', () async {
    final tmp = await Directory.systemTemp.createTemp('a7_lifecycle_rollback_');
    final marker = File('${tmp.path}/rollback.complete');
    final installer = _FakeInstaller()..scheduledMarker = marker.path;
    final lifecycle = UpdateLifecycle(
      dir: '${tmp.path}/update',
      installer: installer,
    );
    try {
      await lifecycle.markPending(
        backupPath: '${tmp.path}/previous-version',
        version: '8.0.0',
      );
      final scheduled = await lifecycle.handleStartup(
        crashTime: DateTime.now().toUtc().add(const Duration(seconds: 1)),
      );
      expect(scheduled?.ok, isTrue);
      expect(scheduled?.completionMarker, marker.path);
      expect(lifecycle.hasPending, isTrue);
      expect(await lifecycle.isSwapComplete(), isFalse);
      final pending = await lifecycle.readPending();
      expect(pending?['backupPath'], installer.rollbackBackupPath);
      expect(pending?['previousBackupPath'], '${tmp.path}/previous-version');

      await marker.writeAsString('failed');
      final failed = await lifecycle.handleStartup(crashTime: null);
      expect(failed?.ok, isFalse);
      expect(failed?.backupPath, '${tmp.path}/previous-version');
      expect(lifecycle.hasPending, isFalse);
    } finally {
      await tmp.delete(recursive: true);
    }
  });

  test('崩溃后自动回滚并清除待确认标记', () async {
    final tmp = await Directory.systemTemp.createTemp('a7_lifecycle_');
    final installer = _FakeInstaller();
    final lifecycle = UpdateLifecycle(
      dir: '${tmp.path}/update',
      installer: installer,
    );
    try {
      await lifecycle.markPending(
        backupPath: '/tmp/a7-backup',
        version: '8.0.0',
      );
      expect(lifecycle.hasPending, isTrue);

      final normal = await lifecycle.handleStartup(crashTime: null);
      expect(normal, isNull);
      expect(lifecycle.hasPending, isTrue, reason: '正常启动应保留待确认标记');

      // 崩溃发生在安装之前 → 不回滚（普通 UI 错误不应撤销更新）。
      final beforeInstall = await lifecycle.handleStartup(
        crashTime: DateTime.now().toUtc().subtract(const Duration(minutes: 5)),
      );
      expect(beforeInstall, isNull);
      expect(lifecycle.hasPending, isTrue);

      // 崩溃发生在安装之后 → 回滚。
      final crashed = await lifecycle.handleStartup(
        crashTime: DateTime.now().toUtc().add(const Duration(seconds: 1)),
      );
      expect(crashed, isNotNull);
      expect(crashed!.ok, isTrue);
      expect(installer.rolledBack, '/tmp/a7-backup');
      expect(lifecycle.hasPending, isFalse);
    } finally {
      await tmp.delete(recursive: true);
    }
  });
}
