import 'dir_reader.dart';
import 'dir_reader_web.dart';

/// 目录读取器工厂：Web 端。
class DirReaderFactory {
  const DirReaderFactory._();

  /// 当前平台的目录读取器（恒为无文件系统访问能力）。
  static DirReader get instance => const WebDirReader();
}
