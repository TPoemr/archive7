import 'dart:io';

import 'dir_reader.dart';

/// 基于 `dart:io` 的目录读取器（Linux / Windows / macOS / 鸿蒙）。
class IoDirReader implements DirReader {
  const IoDirReader();

  @override
  bool exists(String path) {
    try {
      return Directory(path).existsSync();
    } catch (_) {
      return false;
    }
  }

  @override
  Future<List<DirEntry>> list(String path) async {
    try {
      final d = Directory(path);
      if (!await d.exists()) return const [];

      final out = <DirEntry>[];
      await for (final e in d.list(followLinks: false)) {
        final name = _baseName(e.path);
        if (name.isEmpty || name == '.' || name == '..') continue;

        if (e is Directory) {
          out.add(DirEntry(
            name: name,
            path: e.path,
            isDirectory: true,
          ));
        } else if (e is File) {
          var size = 0;
          try {
            size = await e.stat().then((s) => s.size);
          } catch (_) {
            size = 0;
          }
          out.add(DirEntry(
            name: name,
            path: e.path,
            isDirectory: false,
            size: size,
          ));
        }
      }

      // 目录优先 + 名称排序（不区分大小写）
      out.sort((a, b) {
        if (a.isDirectory != b.isDirectory) return a.isDirectory ? -1 : 1;
        return a.name.toLowerCase().compareTo(b.name.toLowerCase());
      });
      return out;
    } catch (_) {
      return const [];
    }
  }

  static String _baseName(String p) {
    final i = p.lastIndexOf('/');
    final j = p.lastIndexOf(r'\');
    final k = i > j ? i : j;
    return k < 0 ? p : p.substring(k + 1);
  }
}
