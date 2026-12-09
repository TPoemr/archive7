import 'dart:io';

import 'text_saver.dart';

/// 基于 `dart:io` 的文本保存器（Linux / Windows / macOS / 鸿蒙）。
class IoTextSaver implements TextSaver {
  const IoTextSaver();

  @override
  bool get supported => true;

  @override
  Future<SaveTextResult> save(String path, String content) async {
    if (path.isEmpty) {
      return const SaveTextResult.failure('保存路径为空');
    }
    try {
      final f = File(path);
      final parent = f.parent;
      if (!await parent.exists()) {
        await parent.create(recursive: true);
      }
      await f.writeAsString(content, flush: true);
      return SaveTextResult.success(path);
    } catch (e) {
      return SaveTextResult.failure('$e');
    }
  }
}
