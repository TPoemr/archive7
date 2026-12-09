/// 回收站条目（跨平台模型，不依赖 `dart:io`）。
class TrashItem {
  /// 回收站内的完整路径。
  final String trashPath;

  /// 文件名。
  final String name;

  /// 原始路径（删除前）。
  final String originalPath;

  /// 删除时间（ISO8601）。
  final String deletedAt;

  /// 文件大小（字节）。
  final int size;

  const TrashItem({
    required this.trashPath,
    required this.name,
    required this.originalPath,
    required this.deletedAt,
    this.size = 0,
  });
}
