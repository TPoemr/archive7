/// 目录读取抽象：隔离 `dart:io`，让文件浏览器在 Web 端也能编译。
///
/// Web 端无文件系统访问权限，实现返回空列表；
/// 应用在该环境下应回退到原生「上传文件」流程或让用户手动输入路径。
library;

/// 目录中的一个条目。
class DirEntry {
  /// 文件名（含扩展名）。
  final String name;

  /// 完整路径。
  final String path;

  /// 是否为目录。
  final bool isDirectory;

  /// 文件大小（字节）；目录或未知时为 0。
  final int size;

  const DirEntry({
    required this.name,
    required this.path,
    required this.isDirectory,
    this.size = 0,
  });
}

/// 目录读取器接口。
abstract class DirReader {
  /// 目录是否存在。
  bool exists(String path);

  /// 列出目录内容。
  ///
  /// 目录不存在或不可读时返回空列表（不抛异常）。
  Future<List<DirEntry>> list(String path);
}
