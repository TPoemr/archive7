import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'update_installer.dart';

/// 更新生命周期的持久化状态：基准包、待确认安装、启动自检与自动回滚。
class UpdateLifecycle {
  UpdateLifecycle({required this.dir, UpdateInstaller? installer})
      : _installer = installer;

  final String dir;
  final UpdateInstaller? _installer;
  UpdateInstaller get _install => _installer ?? const UpdateInstaller();

  File get baseFile => File(p.join(dir, 'base.tar.gz'));
  File get baseVersionFile => File(p.join(dir, 'base-version.txt'));
  File get pendingFile => File(p.join(dir, 'pending.json'));

  bool get hasPending => pendingFile.existsSync();

  Future<void> _ensureDir() async {
    final d = Directory(dir);
    if (!await d.exists()) await d.create(recursive: true);
  }

  /// 保存本次已验证的完整包，供下一次增量更新使用。
  Future<void> saveBase(File verifiedPackage, String version) async {
    await _ensureDir();
    final copyTarget = File('${baseFile.path}.new');
    await verifiedPackage.copy(copyTarget.path);
    if (Platform.isWindows) {
      await copyTarget.copy(baseFile.path);
      await copyTarget.delete();
    } else {
      await copyTarget.rename(baseFile.path);
    }
    await baseVersionFile.writeAsString(version);
  }

  /// 基准包是否匹配清单声明的 fromVersion。
  Future<bool> hasUsableBase(String fromVersion) async {
    if (!await baseFile.exists() || !await baseVersionFile.exists()) {
      return false;
    }
    final version = (await baseVersionFile.readAsString()).trim();
    return version.isNotEmpty && version == fromVersion.trim();
  }

  /// 外部 Windows 启动监护脚本等待的启动健康标记。
  static String healthMarkerPath(String completionMarker) =>
      '$completionMarker.healthy';

  Future<void> markPending({
    required String backupPath,
    required String version,
    String completionMarker = '',
    String previousBackupPath = '',
  }) async {
    await _ensureDir();
    if (completionMarker.isNotEmpty) {
      // 同一个完成标记不能被上一次启动的健康结果污染。
      try {
        final healthy = File(healthMarkerPath(completionMarker));
        if (healthy.existsSync()) await healthy.delete();
      } on FileSystemException {
        // 标记由更新助手在退出后创建；删除失败不应阻止记录待确认状态。
      }
    }
    await pendingFile.writeAsString(
      jsonEncode({
        'backupPath': backupPath,
        'version': version,
        'completionMarker': completionMarker,
        'previousBackupPath': previousBackupPath,
        'startedAt': DateTime.now().toUtc().toIso8601String(),
      }),
    );
  }

  Future<Map<String, Object?>?> readPending() async {
    if (!pendingFile.existsSync()) return null;
    try {
      final decoded = jsonDecode(await pendingFile.readAsString());
      if (decoded is Map<String, Object?>) return decoded;
    } catch (_) {}
    return null;
  }

  Future<void> clearPending() async {
    try {
      if (pendingFile.existsSync()) await pendingFile.delete();
    } catch (_) {}
  }

  Future<String> _completionStatus(Map<String, Object?> pending) async {
    final marker = pending['completionMarker']?.toString() ?? '';
    if (marker.isEmpty) return 'ok';
    try {
      return (await File(marker).readAsString()).trim();
    } on FileSystemException {
      return 'pending';
    }
  }

  Future<DateTime?> _installedAt(Map<String, Object?> pending) async {
    final marker = pending['completionMarker']?.toString() ?? '';
    if (marker.isNotEmpty) {
      try {
        return (await File(marker).lastModified()).toUtc();
      } on FileSystemException {
        return null;
      }
    }
    final startedRaw = pending['startedAt']?.toString() ?? '';
    return DateTime.tryParse(startedRaw)?.toUtc();
  }

  /// Windows 退出后替换是否已经由助手确认完成。
  Future<bool> isSwapComplete() async {
    final pending = await readPending();
    return pending == null || await _completionStatus(pending) == 'ok';
  }

  /// 启动时处理安装后的健康状态。
  ///
  /// - 有 pending 且崩溃发生在安装之后：自动回滚到备份版本；
  /// - 有 pending 但崩溃发生在安装之前（或只是普通 UI 错误）：不回滚；
  /// - 有 pending 且未崩溃：保留标记，由调用方启动"首帧 + 30 秒"自检计时器；
  /// - 无 pending：不做任何事。
  Future<UpdateInstallResult?> handleStartup({DateTime? crashTime}) async {
    final pending = await readPending();
    if (pending == null) return null;
    final completion = await _completionStatus(pending);
    if (completion == 'failed') {
      await clearPending();
      return UpdateInstallResult(
        ok: false,
        message: '上次安装或回滚替换失败，当前安装未被确认，请重新执行更新',
        backupPath: pending['previousBackupPath']?.toString() ?? '',
      );
    }
    if (completion != 'ok') return null;
    final backup = pending['backupPath']?.toString() ?? '';
    if (crashTime == null) return null;

    // Windows 以助手完成替换的时间为准，避免把退出前的旧进程崩溃误判为新版本崩溃。
    final installedAt = await _installedAt(pending);
    if (installedAt != null && crashTime.isBefore(installedAt)) return null;
    if (backup.isEmpty) {
      await clearPending();
      return const UpdateInstallResult(
        ok: false,
        message: '上次更新后异常退出，但没有备份目录，无法自动回滚',
      );
    }
    final result = await _install.rollback(backup);
    if (result.ok) {
      if (result.completionMarker.isEmpty) {
        await clearPending();
      } else {
        await markPending(
          backupPath: result.backupPath,
          version: pending['version']?.toString() ?? 'rollback',
          completionMarker: result.completionMarker,
          previousBackupPath: backup,
        );
      }
    }
    return result;
  }

  /// Dart 已进入启动恢复流程：先解除外部原生崩溃监护，但仍保留 pending
  /// 供现有「30 秒无崩溃」自检使用。
  Future<void> markStartupHealthy() async {
    final pending = await readPending();
    final marker = pending?['completionMarker']?.toString() ?? '';
    if (marker.isEmpty) return;
    final healthy = File(healthMarkerPath(marker));
    await healthy.parent.create(recursive: true);
    await healthy.writeAsString('ok', flush: true);
  }

  /// 自检通过后先通知外部监护脚本，再清除待确认标记。
  ///
  /// Windows 原生崩溃可能发生在 Dart 入口之前，因此不能只依赖崩溃文件。
  /// 健康标记写入失败时保留 pending，让监护脚本仍可回滚。
  Future<void> confirmHealthy() async {
    await markStartupHealthy();
    await clearPending();
  }
}
