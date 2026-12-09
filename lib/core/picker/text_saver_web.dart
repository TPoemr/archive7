import 'text_saver.dart';

/// Web 端文本保存器：浏览器沙箱禁止写任意磁盘路径。
///
/// 统一返回失败，由调用方降级为「复制到剪贴板」。
class WebTextSaver implements TextSaver {
  const WebTextSaver();

  @override
  bool get supported => false;

  @override
  Future<SaveTextResult> save(String path, String content) async =>
      const SaveTextResult.failure('Web 环境不支持保存到磁盘');
}
