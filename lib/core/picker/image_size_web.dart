/// Web 端无法直接读取本地磁盘路径，返回 null（UI 显示"无法读取"而非编造）。
Future<(int width, int height)?> readImageSize(String path) async => null;
