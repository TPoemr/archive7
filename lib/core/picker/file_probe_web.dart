import 'file_probe.dart';

/// Web 端文件查询：浏览器不提供真实路径，恒为「不存在」。
class WebFileProbe implements FileProbe {
  const WebFileProbe();

  @override
  Future<bool> exists(String path) async => false;

  @override
  Future<int> size(String path) async => 0;

  @override
  Future<int> modified(String path) async => 0;
}
