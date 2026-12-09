import 'dir_reader.dart';

/// Web 端目录读取器：浏览器安全模型禁止访问本地文件系统。
///
/// 因此：
/// - [exists] 恒返回 false
/// - [list] 恒返回空列表
///
/// 应用在该环境下应回退到「原生文件上传」或让用户手动输入路径。
class WebDirReader implements DirReader {
  const WebDirReader();

  @override
  bool exists(String path) => false;

  @override
  Future<List<DirEntry>> list(String path) async => const [];
}
