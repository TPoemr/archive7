import 'directory_watcher.dart';

/// Web 端目录监控器：浏览器无文件系统访问，恒不监控。
class WebDirectoryWatcher extends DirectoryWatcher {
  WebDirectoryWatcher();

  @override
  bool watch(String dir) => false;
}
