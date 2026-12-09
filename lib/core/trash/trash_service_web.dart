import 'trash_models.dart';

/// Web 端回收站：无文件系统能力，全部为空操作。
///
/// 浏览器沙箱禁止访问本地文件系统，因此 Web 端不提供真回收站；
/// 界面应隐藏「移动到回收站」入口或提示该能力不可用。
class WebTrashService {
  const WebTrashService();

  /// 回收站根目录（Web 端无实际目录，返回空串）。
  static String root() => '';

  /// 移动到回收站（Web 端不支持）。
  static Future<String?> moveToTrash(String path) async => null;

  /// 还原（Web 端不支持）。
  static Future<String?> restore(String trashPath) async => null;

  /// 彻底删除（Web 端不支持）。
  static Future<bool> purge(String trashPath) async => false;

  /// 列出回收站（Web 端恒空）。
  static Future<List<TrashItem>> list() async => const [];

  /// 清空回收站（Web 端不支持）。
  static Future<int> empty() async => 0;
}
