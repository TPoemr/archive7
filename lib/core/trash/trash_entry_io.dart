import 'trash_models.dart';
import 'trash_service.dart';

/// 回收站服务入口（具备 `dart:io` 的平台）。
///
/// 静态方法转发到 [TrashService]（XDG 规范实现）。
/// Web 端由条件导入切换到 `trash_service_web.dart`。
class TrashEntry {
  const TrashEntry._();

  /// 把文件移动到回收站，返回新路径；失败返回 `null`。
  static Future<String?> moveToTrash(String path) =>
      TrashService.moveToTrash(path);

  /// 从回收站还原到原始路径（需要签名 sidecar）。
  static Future<String?> restore(String trashPath) =>
      TrashService.restore(trashPath);

  /// 手动还原无签名旧条目到指定目录。
  static Future<String?> restoreTo(String trashPath, String targetDir) =>
      TrashService.restoreTo(trashPath, targetDir);

  /// 彻底删除（从回收站移除）。
  static Future<bool> purge(String trashPath) => TrashService.purge(trashPath);

  /// 列出回收站内容。
  static Future<List<TrashItem>> list() => TrashService.list();

  /// 清空回收站，返回移除的文件数。
  static Future<int> empty() => TrashService.empty();

  /// 回收站根目录（展示用）。
  static String root() => TrashService.trashRoot();

  /// 自定义根目录覆盖（测试隔离用）。
  static set rootOverride(String? v) => TrashService.rootOverride = v;
}
