import 'dart:io';

import 'directory_watcher.dart';

/// 基于 `dart:io` 的目录监控器。
///
/// `Directory.watch()` 在各平台底层分别使用：
/// - Linux：inotify
/// - macOS：FSEvents
/// - Windows：ReadDirectoryChangesW
///
/// 无需额外依赖，且性能优秀。
class IoDirectoryWatcher extends DirectoryWatcher {
  IoDirectoryWatcher();

  @override
  bool watch(String dir) {
    if (dir.isEmpty) return false;
    if (subscriptions.containsKey(dir)) return true;

    try {
      final d = Directory(dir);
      if (!d.existsSync()) return false;

      final sub = d.watch(recursive: true).listen(
            (e) => handleEvent(e.path, _typeOf(e)),
            onError: (Object e) => reportError(e),
            cancelOnError: false,
          );
      subscriptions[dir] = sub;
      return true;
    } catch (e) {
      reportError(e);
      return false;
    }
  }

  /// 事件类型判定。
  ///
  /// Dart 3.5 起 `FileSystemEvent` 改为 sealed class + 位掩码 `type`，
  /// 子类为 `FileSystemCreateEvent` / `FileSystemModifyEvent` /
  /// `FileSystemDeleteEvent` / `FileSystemMoveEvent`。
  static String _typeOf(FileSystemEvent e) {
    if (e.type & FileSystemEvent.create != 0) return 'created';
    if (e.type & FileSystemEvent.delete != 0) return 'deleted';
    return 'modified';
  }
}
