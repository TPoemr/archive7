import 'dart:io';
import 'dart:ui' as ui;

/// 读取图片真实像素尺寸；无法解码时返回 null。
Future<(int width, int height)?> readImageSize(String path) async {
  if (path.isEmpty) return null;
  try {
    final bytes = await File(path).readAsBytes();
    final codec = await ui.instantiateImageCodec(bytes);
    final frame = await codec.getNextFrame();
    final w = frame.image.width;
    final h = frame.image.height;
    frame.image.dispose();
    codec.dispose();
    return (w, h);
  } catch (_) {
    return null;
  }
}
