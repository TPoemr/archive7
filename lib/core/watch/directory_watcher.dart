import 'dart:async';

/// 目录监控事件。
class WatchEvent {
  /// 变化的路径。
  final String path;

  /// 事件类型：created / modified / deleted。
  final String type;

  const WatchEvent({required this.path, required this.type});

  @override
  String toString() => 'WatchEvent($type, $path)';
}

/// 后台目录监控（基类）。
///
/// 平台后端：
/// - Linux / macOS / Windows：Dart 内置 `Directory.watch()`（底层为 inotify / FSEvents /
///   ReadDirectoryChangesW），无需额外依赖
/// - Web：不支持（浏览器无文件系统访问）
///
/// 设计要点：
/// - **去抖**：文件系统事件往往成簇触发，这里做 400ms 合并，避免重复刷新
/// - **递归**：监控子目录
/// - **资源回收**：停止监控时务必取消所有订阅，否则会泄漏
abstract class DirectoryWatcher {
  /// 活跃的订阅。
  final Map<String, StreamSubscription<Object>> subscriptions = {};

  /// 去抖计时器。
  Timer? _debounce;

  /// 待处理事件。
  final Map<String, String> _pending = {};

  /// 事件回调。
  void Function(List<WatchEvent> events)? onChanged;

  /// 错误回调。
  void Function(Object error)? onError;

  /// 正在监控的目录。
  List<String> get watchedPaths => subscriptions.keys.toList();

  /// 是否正在监控。
  bool get isActive => subscriptions.isNotEmpty;

  /// 开始监控目录（递归）。
  ///
  /// 已在监控的目录会被跳过。目录不存在时返回 false。
  bool watch(String dir);

  /// 停止监控某个目录。
  void unwatch(String dir) {
    final sub = subscriptions.remove(dir);
    sub?.cancel();
  }

  /// 停止全部监控。
  void stopAll() {
    _debounce?.cancel();
    _debounce = null;
    _pending.clear();
    for (final sub in subscriptions.values) {
      sub.cancel();
    }
    subscriptions.clear();
  }

  /// 处理平台层上报的原始事件。
  void handleEvent(String path, String type) {
    _pending[path] = type;

    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 400), () {
      if (_pending.isEmpty) return;
      final list = _pending.entries
          .map((e) => WatchEvent(path: e.key, type: e.value))
          .toList();
      _pending.clear();
      onChanged?.call(list);
    });
  }

  /// 上报错误。
  void reportError(Object e) {
    onError?.call(e);
  }

  /// 释放资源。
  void dispose() {
    stopAll();
  }
}
