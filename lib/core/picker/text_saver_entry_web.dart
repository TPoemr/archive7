import 'text_saver.dart';
import 'text_saver_web.dart';

/// 文本保存器工厂（Web 平台：降级为不支持）。
class TextSaverFactory {
  const TextSaverFactory._();

  static TextSaver get instance => const WebTextSaver();
}
