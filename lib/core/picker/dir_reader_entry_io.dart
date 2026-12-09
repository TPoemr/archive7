import 'dir_reader.dart';
import 'dir_reader_io.dart';
import 'dir_reader_web.dart';

/// 目录读取器工厂：按平台选型。
///
/// - 具备 `dart:io` 的平台（Linux / Windows / macOS / 鸿蒙）→ [IoDirReader]
/// - Web → [WebDirReader]（恒空，因浏览器禁止访问本地文件系统）
class DirReaderFactory {
  const DirReaderFactory._();

  /// 当前平台的目录读取器。
  static DirReader get instance =>
      _hasIo ? const IoDirReader() : const WebDirReader();
}

/// 是否具备文件系统访问能力。
///
/// 由条件导入注入：IO 平台为 true，Web 平台为 false。
const bool _hasIo = true;
