import 'file_probe.dart';
import 'file_probe_io.dart';

/// 文件查询工厂：具备 `dart:io` 的平台。
class FileProbeFactory {
  const FileProbeFactory._();

  /// 当前平台的文件查询器。
  static FileProbe get instance => const IoFileProbe();
}
