import 'directory_watcher.dart';
import 'directory_watcher_web.dart';

/// 目录监控器工厂：Web 端。
class WatcherFactory {
  const WatcherFactory._();

  /// 创建当前平台的监控器（恒无监控能力）。
  static DirectoryWatcher create() => WebDirectoryWatcher();

  /// 是否具备文件系统监控能力（Web 端恒为 false）。
  static bool get isSupported => false;
}
