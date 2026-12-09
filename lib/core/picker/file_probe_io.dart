import 'dart:io';

import 'file_probe.dart';

/// 基于 `dart:io` 的文件查询。
class IoFileProbe implements FileProbe {
  const IoFileProbe();

  @override
  Future<bool> exists(String path) async {
    if (path.isEmpty) return false;
    try {
      return await File(path).exists();
    } catch (_) {
      return false;
    }
  }

  @override
  Future<int> size(String path) async {
    try {
      final f = File(path);
      if (!await f.exists()) return 0;
      return await f.length();
    } catch (_) {
      return 0;
    }
  }

  @override
  Future<int> modified(String path) async {
    try {
      final f = File(path);
      if (!await f.exists()) return 0;
      final st = await f.stat();
      return st.modified.millisecondsSinceEpoch;
    } catch (_) {
      return 0;
    }
  }
}
