import 'trash_models.dart';
import 'trash_service_web.dart';

/// 回收站服务入口（Web 端）。
///
/// 浏览器禁止访问本地文件系统，因此所有操作均为空实现。
class TrashEntry {
  const TrashEntry._();

  /// 移动到回收站（Web 端不支持）。
  static Future<String?> moveToTrash(String path) =>
      WebTrashService.moveToTrash(path);

  /// 还原（Web 端不支持）。
  static Future<String?> restore(String trashPath) =>
      WebTrashService.restore(trashPath);

  /// 手动还原到指定目录（Web 端不支持）。
  static Future<String?> restoreTo(String trashPath, String targetDir) async =>
      null;

  /// 彻底删除（Web 端不支持）。
  static Future<bool> purge(String trashPath) =>
      WebTrashService.purge(trashPath);

  /// 列出回收站（Web 端恒空）。
  static Future<List<TrashItem>> list() => WebTrashService.list();

  /// 清空回收站（Web 端不支持）。
  static Future<int> empty() => WebTrashService.empty();

  /// 回收站根目录（Web 端为空串）。
  static String root() => WebTrashService.root();

  /// 自定义根目录覆盖（Web 端无效，仅为 API 一致）。
  static set rootOverride(String? v) {}
}
