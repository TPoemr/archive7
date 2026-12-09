import 'file_probe.dart';
import 'file_probe_web.dart';

/// 文件查询工厂：Web 端。
class FileProbeFactory {
  const FileProbeFactory._();

  /// 当前平台的文件查询器（无真实路径访问能力）。
  static FileProbe get instance => const WebFileProbe();
}
