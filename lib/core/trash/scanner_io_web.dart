import 'scanner_io.dart';

/// 文件系统操作抽象（Web 端空实现）。
///
/// 浏览器禁止访问本地文件系统，所有操作均返回空结果。
class ScannerIO {
  const ScannerIO._();

  /// 平台环境变量（Web 端恒为空）。
  static Map<String, String> get environment => const {};

  /// 目录是否存在（Web 端恒为 false）。
  static Future<bool> exists(String path) async => false;

  /// 列出目录内容（Web 端恒空）。
  static Future<List<ScannedFile>> listDir(String path) async => const [];

  /// 文件哈希（Web 端恒为 null）。
  static Future<String?> hashOf(String path) async => null;

  static Future<String?> fullHashOf(String path) async => null;
}
