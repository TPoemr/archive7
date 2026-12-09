/// 文本保存抽象：隔离 `dart:io`，让向导结果页在 Web 端也能编译。
///
/// 保存批处理脚本（.bat / .sh）等纯文本文件。
/// 具体实现通过条件导入注入：
/// - `text_saver_entry.dart` → IO 平台真实写盘 / Web 平台降级为不支持。
library;

/// 文本保存结果。
class SaveTextResult {
  /// 是否成功写入。
  final bool ok;

  /// 写入的完整路径（成功时）。
  final String path;

  /// 失败原因（失败时）。
  final String message;

  const SaveTextResult(this.ok, {this.path = '', this.message = ''});

  const SaveTextResult.success(this.path)
      : ok = true,
        message = '';

  const SaveTextResult.failure(this.message)
      : ok = false,
        path = '';
}

/// 文本保存器接口。
abstract class TextSaver {
  /// 当前平台能否写入真实磁盘路径。
  bool get supported;

  /// 把 [content] 写入 [path]。
  ///
  /// 失败时返回 [SaveTextResult.failure]，不抛异常。
  Future<SaveTextResult> save(String path, String content);
}
