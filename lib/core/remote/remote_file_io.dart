import 'dart:io';

/// 桌面/移动端本地文件流（dart:io）。
///
/// 上传/下载都走流，不把大文件整体载入内存——项目已有 6.4 GiB 单文件场景，
/// 这里必须保持同样的约束。

Stream<List<int>> readRemoteFile(String path) => File(path).openRead();

int remoteFileLength(String path) => File(path).lengthSync();

Future<void> writeRemoteFile(String path, Stream<List<int>> source) async {
  final target = File(path);
  final parent = target.parent;
  if (!await parent.exists()) await parent.create(recursive: true);
  await source.pipe(target.openWrite());
}
