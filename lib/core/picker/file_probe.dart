/// 文件存在性与大小的跨平台查询。
///
/// 隔离 `dart:io`，Web 端恒返回「不存在」。
abstract class FileProbe {
  /// 文件是否存在。
  Future<bool> exists(String path);

  /// 文件大小（字节）；不存在时返回 0。
  Future<int> size(String path);

  /// 文件最后修改时间（epoch 毫秒）；不存在或不可读时返回 0。
  ///
  /// 用于增量校验：只有 mtime 变化过的归档才需要重新校验。
  Future<int> modified(String path);
}
