import 'text_saver.dart';
import 'text_saver_io.dart';

/// 文本保存器工厂（具备 `dart:io` 的平台）。
class TextSaverFactory {
  const TextSaverFactory._();

  static TextSaver get instance => const IoTextSaver();
}
