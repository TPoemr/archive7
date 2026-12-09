import 'directory_watcher.dart';
import 'directory_watcher_io.dart';
import 'directory_watcher_web.dart';

/// 目录监控器工厂：按平台选型。
///
/// - 具备 `dart:io` 的平台 → [IoDirectoryWatcher]（inotify / FSEvents / Win32）
/// - Web → [WebDirectoryWatcher]（恒不监控）
class WatcherFactory {
  const WatcherFactory._();

  /// 创建当前平台的监控器（IO 平台）。
  static DirectoryWatcher create() => IoDirectoryWatcher();

  /// 是否具备文件系统监控能力。
  static bool get isSupported => _hasIo;
}

/// 由条件导入注入的能力标记。
const bool _hasIo = true;
