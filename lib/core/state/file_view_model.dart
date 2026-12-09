import '../sync/sync_center_state.dart';
import 'models.dart';

enum FileSmartFilter {
  all,
  large,
  syncFolders,
  archives,
  recent,
  duplicates,
  conflicts
}

extension FileSmartFilterX on FileSmartFilter {
  bool get needsScan =>
      this == FileSmartFilter.recent ||
      this == FileSmartFilter.duplicates ||
      this == FileSmartFilter.conflicts;
}

String fileSmartFilterLabel(FileSmartFilter filter) => switch (filter) {
      FileSmartFilter.all => '全部',
      FileSmartFilter.large => '大文件',
      FileSmartFilter.syncFolders => '同步目录',
      FileSmartFilter.archives => '归档文件',
      FileSmartFilter.recent => '最近修改',
      FileSmartFilter.duplicates => '重复候选',
      FileSmartFilter.conflicts => '冲突文件',
    };

bool matchesFileSmartFilter(
  ArchiveFile file,
  FileSmartFilter filter,
  List<SyncFolder> syncFolders,
) {
  switch (filter) {
    case FileSmartFilter.all:
      return true;
    case FileSmartFilter.large:
      return file.sizeBytes >= 100 * 1024 * 1024;
    case FileSmartFilter.archives:
      return file.kind == 'archive';
    case FileSmartFilter.syncFolders:
      final path = file.fullPath.replaceAll('\\', '/');
      if (path.isEmpty) return false;
      return syncFolders.any((folder) {
        final root = folder.localPath.trim().replaceAll('\\', '/');
        if (root.isEmpty) return false;
        final normalizedRoot = root.endsWith('/') ? root : '$root/';
        return path.startsWith(normalizedRoot);
      });
    case FileSmartFilter.recent:
    case FileSmartFilter.duplicates:
    case FileSmartFilter.conflicts:
      return false;
  }
}

List<int> globalFileIndexes(
  List<ArchiveFile> all,
  List<ArchiveFile> visible,
) {
  final byIdentity = <ArchiveFile, int>{
    for (var i = 0; i < all.length; i++) all[i]: i,
  };
  final byPath = <String, int>{
    for (var i = 0; i < all.length; i++)
      if (all[i].fullPath.isNotEmpty) all[i].fullPath: i,
  };
  return [
    for (final file in visible)
      byIdentity[file] ??
          (file.fullPath.isEmpty ? -1 : byPath[file.fullPath] ?? -1),
  ];
}

/// 把筛选视图中的局部下标映射回完整文件列表。
///
/// [ArchiveFile] 没有值相等语义，因此优先按对象身份，其次按真实路径匹配。
/// 返回 -1 表示该局部条目已经不在当前完整列表中。
int globalFileIndex(
  List<ArchiveFile> all,
  List<ArchiveFile> visible,
  int localIndex,
) {
  if (localIndex < 0 || localIndex >= visible.length) return -1;
  return globalFileIndexes(all, visible)[localIndex];
}
