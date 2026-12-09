import 'dart:io';

import '../platform/private_path.dart';
import 'update_archive_safety.dart';

/// 一次安装 / 回滚的结果。
///
/// `needsRestart` 为真表示磁盘上的文件已经替换，但当前进程仍运行旧代码，
/// 必须由用户重启应用才会生效——绝不假装「已经用上新版本」。
class UpdateInstallResult {
  const UpdateInstallResult({
    required this.ok,
    required this.message,
    this.backupPath = '',
    this.completionMarker = '',
    this.needsRestart = false,
  });

  final bool ok;
  final String message;

  /// 安装前旧版本的备份目录，供 [UpdateInstaller.rollback] 使用。
  final String backupPath;

  /// Windows 退出后替换助手的完成标记；为空表示替换已同步完成。
  final String completionMarker;

  final bool needsRestart;
}

/// Linux 桌面版的应用内安装器。
///
/// 安全策略：
/// 1. 只接受 tar.gz 且解包前逐条检查路径（拒绝绝对路径与 `..` 穿越）；
/// 2. 解包到同级暂存目录，校验 bundle 结构后才切换；
/// 3. 切换采用「旧目录 → 备份 / 新目录 → 正式目录」两次 rename，
///    任一步失败立刻反向恢复；新目录校验失败同样回滚；
/// 4. 保留备份目录，用户可显式回滚。
class UpdateInstaller {
  /// 与 `update_installer_stub.dart` 保持同一契约（含 const 性）：
  /// 条件导入的两个实现必须可互换，否则 analyze 与编译器判断会分歧。
  const UpdateInstaller({String? installRoot}) : _installRoot = installRoot;

  final String? _installRoot;

  /// 从当前可执行文件推导安装根目录：向上找到同时含 `archive7` 与
  /// `lib/libapp.so` 的目录。测试环境（flutter_tester）必须显式传入 root。
  static String? discoverInstallRoot() {
    try {
      var dir = File(Platform.resolvedExecutable).parent;
      for (var i = 0; i < 5; i++) {
        if (Platform.isWindows) {
          if (File('${dir.path}/archive7.exe').existsSync() &&
              Directory('${dir.path}/data/flutter_assets').existsSync()) {
            return dir.path;
          }
        } else if (File('${dir.path}/archive7').existsSync() &&
            File('${dir.path}/lib/libapp.so').existsSync()) {
          return dir.path;
        }
        final parent = dir.parent;
        if (parent.path == dir.path) break;
        dir = parent;
      }
    } catch (_) {}
    return null;
  }

  Future<UpdateInstallResult> installTarGz(
    String archivePath, {
    String versionLabel = '',
  }) async {
    if (!Platform.isLinux) {
      return const UpdateInstallResult(
        ok: false,
        message: '当前平台不支持应用内安装替换，请使用系统发行渠道',
      );
    }
    final rootPath = _installRoot ?? discoverInstallRoot();
    if (rootPath == null || rootPath.isEmpty) {
      return const UpdateInstallResult(
        ok: false,
        message: '无法定位安装目录，未执行任何替换',
      );
    }
    final archive = File(archivePath);
    if (!await archive.exists()) {
      return UpdateInstallResult(
        ok: false,
        message: '更新包不存在：$archivePath',
      );
    }
    final entriesCheck = await _checkArchiveEntries(archivePath);
    if (!entriesCheck.ok) return entriesCheck;

    final root = Directory(rootPath);
    final stamp = DateTime.now().toUtc().microsecondsSinceEpoch.toString();
    final label = versionLabel.isEmpty
        ? 'unknown'
        : versionLabel.replaceAll(RegExp(r'[^0-9A-Za-z.+-]'), '_');
    final staging = Directory('${root.path}.a7-stage-$stamp');
    final backup = Directory('${root.path}.a7-backup-$label-$stamp');
    try {
      if (await staging.exists()) await staging.delete(recursive: true);
      await staging.create(recursive: true);
      // -m：不还原归档里的时间戳（沙箱/普通用户目录会拒绝 touch -d，
      // 而这不影响 bundle 内容正确性）。
      final extract = await _run([
        'bsdtar',
        '-xmzf',
        archivePath,
        '-C',
        staging.path,
      ]);
      if (extract.exitCode != 0) {
        return UpdateInstallResult(
          ok: false,
          message: '解包失败：${_tail(extract.stderr)}',
        );
      }
      final validation = _validateBundle(staging);
      if (validation != null) {
        return UpdateInstallResult(ok: false, message: '更新包结构无效：$validation');
      }
      await _markExecutable(staging.path);
      if (!await root.exists()) {
        return const UpdateInstallResult(
          ok: false,
          message: '当前安装目录不存在，未执行替换',
        );
      }

      // 旧目录先让位，腾出正式路径。
      await root.rename(backup.path);
      try {
        await staging.rename(root.path);
      } catch (e) {
        await _restoreBackup(root, backup);
        return UpdateInstallResult(ok: false, message: '安装替换失败，已回滚：$e');
      }
      final after = _validateBundle(root);
      if (after != null) {
        // 新目录不可用：删掉它，把旧目录换回来。
        try {
          await root.delete(recursive: true);
        } catch (_) {}
        await _restoreBackup(root, backup);
        return UpdateInstallResult(
          ok: false,
          message: '替换后校验失败，已回滚：$after',
        );
      }
      return UpdateInstallResult(
        ok: true,
        message: '已安装到 ${root.path}，重启应用后生效；旧版本备份在 ${backup.path}',
        backupPath: backup.path,
        needsRestart: true,
      );
    } catch (e) {
      // 兜底：只要正式路径空了且备份还在，就恢复旧版本。
      if (!await root.exists() && await backup.exists()) {
        try {
          await _restoreBackup(root, backup);
        } catch (_) {}
      }
      return UpdateInstallResult(ok: false, message: '安装失败：$e');
    } finally {
      if (await staging.exists()) {
        try {
          await staging.delete(recursive: true);
        } catch (_) {}
      }
    }
  }

  Future<UpdateInstallResult> installZip(
    String archivePath, {
    String versionLabel = '',
  }) async {
    if (!Platform.isWindows) {
      return const UpdateInstallResult(
        ok: false,
        message: 'Windows 更新仅支持 ZIP 安装包',
      );
    }
    final rootPath = _installRoot ?? discoverInstallRoot();
    if (rootPath == null || rootPath.isEmpty) {
      return const UpdateInstallResult(
        ok: false,
        message: '无法定位 Windows 安装目录，未执行任何替换',
      );
    }
    final root = Directory(rootPath);
    if (!await root.exists()) {
      return const UpdateInstallResult(
        ok: false,
        message: 'Windows 安装目录不存在，未执行任何替换',
      );
    }
    final archive = File(archivePath);
    if (!await archive.exists()) {
      return UpdateInstallResult(ok: false, message: '更新包不存在：$archivePath');
    }
    final entriesCheck = await _checkArchiveEntries(archivePath);
    if (!entriesCheck.ok) return entriesCheck;
    final stamp = DateTime.now().toUtc().microsecondsSinceEpoch.toString();
    final label = versionLabel.isEmpty
        ? 'unknown'
        : versionLabel.replaceAll(RegExp(r'[^0-9A-Za-z.+-]'), '_');
    final staging = Directory('${root.path}.a7-stage-$stamp');
    final backup = Directory('${root.path}.a7-backup-$label-$stamp');
    final completionMarker = File('${backup.path}.complete');
    var swapStarted = false;
    try {
      await staging.create(recursive: true);
      final extract =
          await _run(['tar', '-xf', archivePath, '-C', staging.path]);
      if (extract.exitCode != 0) {
        return UpdateInstallResult(
            ok: false, message: '解包失败：${_tail(extract.stderr)}');
      }
      final validation = _validateBundle(staging);
      if (validation != null) {
        return UpdateInstallResult(ok: false, message: '更新包结构无效：$validation');
      }
      swapStarted = await _scheduleWindowsSwap(
        root,
        staging,
        backup,
        completionMarker,
      );
      if (!swapStarted) {
        return const UpdateInstallResult(
            ok: false, message: '无法启动 Windows 更新助手');
      }
      return UpdateInstallResult(
        ok: true,
        message: '更新已暂存，将在应用退出后自动替换；旧版本备份在 ${backup.path}',
        backupPath: backup.path,
        completionMarker: completionMarker.path,
        needsRestart: true,
      );
    } catch (error) {
      return UpdateInstallResult(ok: false, message: 'Windows 更新准备失败：$error');
    } finally {
      if (!swapStarted && await staging.exists()) {
        try {
          await staging.delete(recursive: true);
        } catch (_) {}
      }
    }
  }

  Future<bool> _scheduleWindowsSwap(
    Directory root,
    Directory staging,
    Directory backup,
    File completionMarker,
  ) async {
    final stamp = DateTime.now().microsecondsSinceEpoch;
    final script = File('${root.path}.a7-update-$stamp.ps1');
    final watchdog = File('${root.path}.a7-watchdog-$stamp.ps1');
    var launched = false;
    try {
      final healthy = File('${completionMarker.path}.healthy');
      if (healthy.existsSync()) await healthy.delete();
      await script.writeAsString(_windowsUpdateScript, flush: true);
      await watchdog.writeAsString(_windowsWatchdogScript, flush: true);
      protectPrivatePathSync(script);
      protectPrivatePathSync(watchdog);
      final result = await Process.run(
        'powershell.exe',
        [
          '-NoProfile',
          '-NonInteractive',
          '-ExecutionPolicy',
          'Bypass',
          '-Command',
          _windowsUpdateLauncherScript,
        ],
        environment: {
          'A7_UPDATE_HELPER': script.path,
          'A7_UPDATE_WATCHDOG': watchdog.path,
          'A7_UPDATE_ROOT': root.path,
          'A7_UPDATE_STAGE': staging.path,
          'A7_UPDATE_BACKUP': backup.path,
          'A7_UPDATE_MARKER': completionMarker.path,
          'A7_UPDATE_PID': '$pid',
        },
      );
      launched = result.exitCode == 0;
      return launched;
    } on Object {
      return false;
    } finally {
      // 仅启动失败时由 Dart 清理；成功启动后由助手/监护脚本自行清理。
      if (!launched) {
        try {
          if (script.existsSync()) await script.delete();
        } on FileSystemException catch (_) {}
        try {
          if (watchdog.existsSync()) await watchdog.delete();
        } on FileSystemException catch (_) {}
      }
    }
  }

  static const _windowsUpdateLauncherScript = r'''
$ErrorActionPreference = 'Stop'
$helperPath = '"' + $env:A7_UPDATE_HELPER + '"'
$helper = Start-Process -FilePath 'powershell.exe' -WindowStyle Hidden -WorkingDirectory $env:TEMP -PassThru -ArgumentList @(
  '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $helperPath
)
if ($null -eq $helper) { exit 1 }
''';

  /// 更新助手只操作同卷的副本；正式目录从备份到校验完成始终存在。
  static const _windowsUpdateScript = r'''
$ErrorActionPreference = 'Stop'
$root = [IO.Path]::GetFullPath($env:A7_UPDATE_ROOT)
$stage = [IO.Path]::GetFullPath($env:A7_UPDATE_STAGE)
$backup = [IO.Path]::GetFullPath($env:A7_UPDATE_BACKUP)
$marker = $env:A7_UPDATE_MARKER
$watchdogPath = $env:A7_UPDATE_WATCHDOG
$watchdogReady = "$watchdogPath.ready"
$processId = [int]$env:A7_UPDATE_PID
$watchdogProcess = $null
$backupReady = $false

function Test-Bundle([string]$Path) {
  return (Test-Path -LiteralPath (Join-Path $Path 'archive7.exe') -PathType Leaf) -and
    (Test-Path -LiteralPath (Join-Path $Path 'data/flutter_assets/AssetManifest.bin') -PathType Leaf)
}

function Invoke-Robocopy([string]$Source, [string]$Destination, [switch]$Mirror) {
  $arguments = @($Source, $Destination, '/COPY:DAT', '/DCOPY:DAT', '/R:2', '/W:1',
    '/XJ', '/NFL', '/NDL', '/NJH', '/NJS', '/NP')
  if ($Mirror) { $arguments += '/MIR' } else { $arguments += '/E' }
  & robocopy.exe @arguments | Out-Null
  if ($LASTEXITCODE -gt 7) { throw "robocopy failed: $LASTEXITCODE" }
}

function Stop-OwnedSidecars {
  $toolsBin = [IO.Path]::GetFullPath((Join-Path $root 'resources/tools/bin')).TrimEnd('\') + '\'
  $owned = @(Get-CimInstance Win32_Process | Where-Object {
    $_.ExecutablePath -and
    $_.ExecutablePath.StartsWith($toolsBin, [StringComparison]::OrdinalIgnoreCase)
  })
  foreach ($item in $owned) {
    Stop-Process -Id $item.ProcessId -Force -ErrorAction SilentlyContinue
    Wait-Process -Id $item.ProcessId -Timeout 10 -ErrorAction SilentlyContinue
    if (Get-Process -Id $item.ProcessId -ErrorAction SilentlyContinue) {
      throw "owned sidecar did not exit: $($item.ProcessId)"
    }
  }
}

function Stop-Watchdog {
  if ($null -ne $watchdogProcess) {
    Stop-Process -Id $watchdogProcess.Id -Force -ErrorAction SilentlyContinue
    Wait-Process -Id $watchdogProcess.Id -Timeout 10 -ErrorAction SilentlyContinue
  }
}

try {
  Wait-Process -Id $processId -ErrorAction SilentlyContinue
  if (!(Test-Path -LiteralPath $root -PathType Container) -or
      !(Test-Path -LiteralPath $stage -PathType Container)) { throw 'missing install directory' }
  $volume = [IO.Path]::GetPathRoot($root)
  if ([IO.Path]::GetPathRoot($stage) -ine $volume -or
      [IO.Path]::GetPathRoot($backup) -ine $volume) { throw 'update paths are not on one volume' }

  // 在改动任何文件前，只终止本安装 resources/tools/bin 下的自带进程。
  Stop-OwnedSidecars
  if (Test-Path -LiteralPath $backup) { throw 'backup path already exists' }
  Invoke-Robocopy $root $backup
  if (!(Test-Bundle $backup)) { throw 'invalid backup bundle' }
  $backupReady = $true

  // 监护脚本必须早于 /MIR 启动，才能覆盖 Dart 入口之前的原生崩溃。
  $watchdogProcess = Start-Process -FilePath 'powershell.exe' -WindowStyle Hidden `
    -WorkingDirectory $env:TEMP -PassThru -ArgumentList @(
      '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $watchdogPath
    )
  if ($null -eq $watchdogProcess) { throw 'watchdog did not start' }
  $runOnce = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\RunOnce'
  New-Item -Path $runOnce -Force | Out-Null
  $watchdogCommand = 'powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $watchdogPath + '"'
  Set-ItemProperty -Path $runOnce -Name 'ARCHIVE7UpdateWatchdog' -Value $watchdogCommand
  $watchdogDeadline = (Get-Date).AddSeconds(10)
  while (-not (Test-Path -LiteralPath $watchdogReady -PathType Leaf)) {
    if ($watchdogProcess.HasExited -or (Get-Date) -ge $watchdogDeadline) {
      throw 'watchdog did not become ready'
    }
    Start-Sleep -Milliseconds 100
  }

  Invoke-Robocopy $stage $root -Mirror
  if (!(Test-Bundle $root)) { throw 'invalid installed bundle' }
  Set-Content -LiteralPath $marker -Value 'ok' -ErrorAction Stop
  Remove-Item -LiteralPath $PSCommandPath -Force -ErrorAction SilentlyContinue
  exit 0
} catch {
  Stop-Watchdog
  try { Stop-OwnedSidecars } catch {}
  try {
    # 备份副本未验证前绝不覆盖 root；验证失败时 root 本来就未被改动。
    if ($backupReady) {
      if (!(Test-Path -LiteralPath $root -PathType Container)) {
        New-Item -ItemType Directory -Path $root -Force | Out-Null
      }
      Invoke-Robocopy $backup $root -Mirror
    }
  } catch {}
  Set-Content -LiteralPath $marker -Value 'failed' -ErrorAction SilentlyContinue
  Remove-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\RunOnce' -Name 'ARCHIVE7UpdateWatchdog' -ErrorAction SilentlyContinue
  Remove-Item -LiteralPath $PSCommandPath -Force -ErrorAction SilentlyContinue
  if ($watchdogPath -and (Test-Path -LiteralPath $watchdogPath)) {
    Remove-Item -LiteralPath $watchdogPath -Force -ErrorAction SilentlyContinue
  }
  if ($watchdogReady -and (Test-Path -LiteralPath $watchdogReady)) {
    Remove-Item -LiteralPath $watchdogReady -Force -ErrorAction SilentlyContinue
  }
  exit 1
}
''';

  /// 外部监护只识别本安装路径的 archive7.exe，不按进程名误杀其他实例。
  static const _windowsWatchdogScript = r'''
$ErrorActionPreference = 'Stop'
$root = [IO.Path]::GetFullPath($env:A7_UPDATE_ROOT)
$backup = [IO.Path]::GetFullPath($env:A7_UPDATE_BACKUP)
$marker = $env:A7_UPDATE_MARKER
$healthyMarker = "$marker.healthy"
$appExe = [IO.Path]::GetFullPath((Join-Path $root 'archive7.exe'))
$watchdogStartedAt = Get-Date
$watchdogReady = "$PSCommandPath.ready"
Set-Content -LiteralPath $watchdogReady -Value 'ready' -ErrorAction Stop

function Test-Bundle([string]$Path) {
  return (Test-Path -LiteralPath (Join-Path $Path 'archive7.exe') -PathType Leaf) -and
    (Test-Path -LiteralPath (Join-Path $Path 'data/flutter_assets/AssetManifest.bin') -PathType Leaf)
}

function Invoke-Robocopy([string]$Source, [string]$Destination) {
  & robocopy.exe $Source $Destination /MIR /COPY:DAT /DCOPY:DAT /R:2 /W:1 `
    /XJ /NFL /NDL /NJH /NJS /NP | Out-Null
  if ($LASTEXITCODE -gt 7) { throw "robocopy rollback failed: $LASTEXITCODE" }
}

function Stop-OwnedProcesses {
  $owned = @(Get-CimInstance Win32_Process | Where-Object {
    $_.ExecutablePath -and
    [string]::Equals($_.ExecutablePath, $appExe, [StringComparison]::OrdinalIgnoreCase)
  })
  foreach ($item in $owned) {
    Stop-Process -Id $item.ProcessId -Force -ErrorAction SilentlyContinue
    Wait-Process -Id $item.ProcessId -Timeout 10 -ErrorAction SilentlyContinue
    if (Get-Process -Id $item.ProcessId -ErrorAction SilentlyContinue) {
      throw "owned app did not exit: $($item.ProcessId)"
    }
  }
  $toolsBin = [IO.Path]::GetFullPath((Join-Path $root 'resources/tools/bin')).TrimEnd('\') + '\'
  $sidecars = @(Get-CimInstance Win32_Process | Where-Object {
    $_.ExecutablePath -and
    $_.ExecutablePath.StartsWith($toolsBin, [StringComparison]::OrdinalIgnoreCase)
  })
  foreach ($item in $sidecars) {
    Stop-Process -Id $item.ProcessId -Force -ErrorAction SilentlyContinue
    Wait-Process -Id $item.ProcessId -Timeout 10 -ErrorAction SilentlyContinue
    if (Get-Process -Id $item.ProcessId -ErrorAction SilentlyContinue) {
      throw "owned sidecar did not exit: $($item.ProcessId)"
    }
  }
}

try {
  # 等待更新助手退出后启动的新进程；PID 与创建时间共同防止 PID 复用误判。
  $appProcess = $null
  while ($null -eq $appProcess) {
    if (Test-Path -LiteralPath $healthyMarker -PathType Leaf) { exit 0 }
    $appProcess = Get-CimInstance Win32_Process | Where-Object {
      $_.ExecutablePath -and
      [string]::Equals($_.ExecutablePath, $appExe, [StringComparison]::OrdinalIgnoreCase) -and
      $_.CreationDate -ge $watchdogStartedAt
    } | Select-Object -First 1
    if ($null -eq $appProcess) { Start-Sleep -Milliseconds 250 }
  }

  $processId = [int]$appProcess.ProcessId
  $creationDate = $appProcess.CreationDate
  $deadline = (Get-Date).AddSeconds(30)
  while ((Get-Date) -lt $deadline) {
    if (Test-Path -LiteralPath $healthyMarker -PathType Leaf) { exit 0 }
    $current = Get-CimInstance Win32_Process -Filter "ProcessId=$processId" |
      Where-Object { $_.CreationDate -eq $creationDate }
    if ($null -eq $current) { throw 'new app exited before health confirmation' }
    Start-Sleep -Milliseconds 250
  }
  if (!(Test-Path -LiteralPath $healthyMarker -PathType Leaf)) {
    throw 'new app did not confirm health within 30 seconds'
  }
  exit 0
} catch {
  try { Stop-OwnedProcesses } catch {}
  try {
    if (!(Test-Path -LiteralPath $root -PathType Container)) {
      New-Item -ItemType Directory -Path $root -Force | Out-Null
    }
    Invoke-Robocopy $backup $root
    if (!(Test-Bundle $root)) { throw 'restored bundle is invalid' }
  } catch {}
  Set-Content -LiteralPath $marker -Value 'failed' -ErrorAction SilentlyContinue
  exit 1
} finally {
  Remove-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\RunOnce' -Name 'ARCHIVE7UpdateWatchdog' -ErrorAction SilentlyContinue
  Remove-Item -LiteralPath $PSCommandPath -Force -ErrorAction SilentlyContinue
  Remove-Item -LiteralPath $watchdogReady -Force -ErrorAction SilentlyContinue
}
''';

  /// 把当前安装目录与备份目录互换，回到上一版本。
  Future<UpdateInstallResult> rollback(String backupPath) async {
    if (!Platform.isLinux && !Platform.isWindows) {
      return const UpdateInstallResult(
        ok: false,
        message: '当前平台不支持应用内回滚',
      );
    }
    final rootPath = _installRoot ?? discoverInstallRoot();
    final backup = Directory(backupPath);
    if (rootPath == null || !await backup.exists()) {
      return const UpdateInstallResult(
        ok: false,
        message: '备份目录不存在，无法回滚',
      );
    }
    final root = Directory(rootPath);
    final failed = Directory(
        '${root.path}.a7-failed-${DateTime.now().microsecondsSinceEpoch}');
    if (Platform.isWindows) {
      final completionMarker = File('${failed.path}.complete');
      final started = await _scheduleWindowsSwap(
        root,
        backup,
        failed,
        completionMarker,
      );
      return UpdateInstallResult(
        ok: started,
        message: started ? '回滚已暂存，将在应用退出后自动恢复' : '无法启动 Windows 回滚助手',
        backupPath: failed.path,
        completionMarker: completionMarker.path,
        needsRestart: started,
      );
    }
    try {
      if (await failed.exists()) await failed.delete(recursive: true);
      await root.rename(failed.path);
      try {
        await backup.rename(root.path);
      } catch (e) {
        await failed.rename(root.path);
        return UpdateInstallResult(ok: false, message: '回滚失败，已恢复当前版本：$e');
      }
      final problem = _validateBundle(root);
      if (problem != null) {
        await root.delete(recursive: true);
        await failed.rename(root.path);
        return UpdateInstallResult(
          ok: false,
          message: '备份版本校验失败，已恢复当前版本：$problem',
        );
      }
      return UpdateInstallResult(
        ok: true,
        message: '已回滚到 ${backup.path}，重启应用后生效',
        needsRestart: true,
      );
    } catch (e) {
      if (!await root.exists() && await failed.exists()) {
        try {
          await failed.rename(root.path);
        } catch (_) {}
      }
      return UpdateInstallResult(ok: false, message: '回滚失败：$e');
    }
  }

  static Future<void> _restoreBackup(Directory root, Directory backup) async {
    await backup.rename(root.path);
  }

  /// 解包前检查归档条目，阻断路径穿越。
  static Future<UpdateInstallResult> _checkArchiveEntries(String path) async {
    final r = await _run([Platform.isWindows ? 'tar' : 'bsdtar', '-tzf', path]);
    if (r.exitCode != 0) {
      return UpdateInstallResult(
        ok: false,
        message: '无法读取更新包条目：${_tail(r.stderr)}',
      );
    }
    for (final line in r.stdout.split('\n')) {
      final name = line.trim();
      if (name.isEmpty) continue;
      if (!isSafeUpdateArchiveEntry(name)) {
        return UpdateInstallResult(
          ok: false,
          message: '更新包包含不安全路径：$name',
        );
      }
    }
    return const UpdateInstallResult(ok: true, message: 'ok');
  }

  /// 校验 bundle 结构，返回问题描述；null 表示通过。
  static String? _validateBundle(Directory dir) {
    if (Platform.isWindows) {
      if (!File('${dir.path}/archive7.exe').existsSync()) {
        return '缺少 archive7.exe';
      }
      if (!File('${dir.path}/data/flutter_assets/AssetManifest.bin')
          .existsSync()) {
        return '缺少 data/flutter_assets';
      }
      return null;
    }
    if (!File('${dir.path}/archive7').existsSync()) {
      return '缺少 archive7 可执行文件';
    }
    if (!File('${dir.path}/lib/libapp.so').existsSync()) {
      return '缺少 lib/libapp.so';
    }
    if (!Directory('${dir.path}/data/flutter_assets').existsSync()) {
      return '缺少 data/flutter_assets';
    }
    return null;
  }

  static Future<void> _markExecutable(String root) async {
    if (Platform.isWindows) return;
    await _run(['chmod', '+x', '$root/archive7']);
    final tools = Directory('$root/resources/tools/bin');
    if (tools.existsSync()) {
      for (final entity in tools.listSync()) {
        if (entity is File) await _run(['chmod', '+x', entity.path]);
      }
    }
  }

  static Future<_Proc> _run(List<String> args) async {
    try {
      final r = await Process.run(args.first, args.sublist(1));
      return _Proc(r.exitCode, r.stdout.toString(), r.stderr.toString());
    } catch (e) {
      return _Proc(-1, '', '$e');
    }
  }

  static String _tail(String text) {
    const max = 240;
    final s = text.trim();
    return s.length <= max ? s : s.substring(s.length - max);
  }
}

class _Proc {
  const _Proc(this.exitCode, this.stdout, this.stderr);
  final int exitCode;
  final String stdout;
  final String stderr;
}
