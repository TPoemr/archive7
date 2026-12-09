import 'dart:io';

import 'package:crypto/crypto.dart';

/// 扫描过程中的文件条目（跨平台模型）。
class ScannedFile {
  /// 完整路径。
  final String path;

  /// 文件名。
  final String name;

  /// 是否为目录。
  final bool isDirectory;

  /// 文件大小（字节）。
  final int size;

  /// 最后修改时间。
  final DateTime modified;

  const ScannedFile({
    required this.path,
    required this.name,
    required this.isDirectory,
    required this.size,
    required this.modified,
  });
}

/// 文件系统操作抽象（隔离 `dart:io`）。
///
/// 由条件导入注入：IO 平台为真实实现，Web 端为空实现。
class ScannerIO {
  const ScannerIO._();

  /// 平台环境变量（供上层判断受保护路径）。
  static Map<String, String> get environment => Platform.environment;

  /// 目录是否存在。
  static Future<bool> exists(String path) async {
    try {
      return await Directory(path).exists();
    } catch (_) {
      return false;
    }
  }

  /// 列出目录内容（不递归）。
  static Future<List<ScannedFile>> listDir(String path) async {
    final out = <ScannedFile>[];
    try {
      final dir = Directory(path);
      if (!await dir.exists()) return out;

      await for (final e in dir.list(followLinks: false)) {
        final name = e.path.split('/').last;
        var size = 0;
        var modified = DateTime.fromMillisecondsSinceEpoch(0);
        final isDir = e is Directory;
        try {
          final st = await e.stat();
          size = st.size;
          modified = st.modified;
        } catch (_) {
          // 权限不足等，用默认值
        }
        out.add(ScannedFile(
          path: e.path,
          name: name,
          isDirectory: isDir,
          size: size,
          modified: modified,
        ));
      }
    } catch (_) {
      return out;
    }
    return out;
  }

  /// 文件内容哈希（前 64KB + 大小，FNV-1a 32 位）。
  ///
  /// 只读前 64KB 是刻意的取舍：足以区分绝大多数文件，
  /// 且避免大文件全量读入内存。**仅作预分桶，不可作为重复判定依据**
  /// （同头部同大小的不同文件、32 位碰撞都会误判）。
  static Future<String?> hashOf(String path) async {
    try {
      final f = File(path);
      final len = await f.length();
      final n = len < 65536 ? len : 65536;
      final handle = await f.open();
      final bytes = await (() async {
        try {
          return await handle.read(n);
        } finally {
          await handle.close();
        }
      })();
      int h = 2166136261;
      for (final b in bytes) {
        h = ((h ^ b) * 16777619) & 4294967295;
      }
      return '${len}_${h.toRadixString(16)}';
    } catch (_) {
      return null;
    }
  }

  /// 全量内容 SHA-256（流式，1 MB  chunks，不整文件入内存）。
  ///
  /// 重复判定的最终依据：只有全量哈希一致才允许建议删除冗余副本。
  static Future<String?> fullHashOf(String path) async {
    try {
      final sink = _DigestSink();
      final input = sha256.startChunkedConversion(sink);
      final raf = await File(path).open();
      try {
        const chunk = 1024 * 1024;
        while (true) {
          final bytes = await raf.read(chunk);
          if (bytes.isEmpty) break;
          input.add(bytes);
        }
      } finally {
        await raf.close();
      }
      input.close();
      return sink.value?.toString();
    } catch (_) {
      return null;
    }
  }
}

class _DigestSink implements Sink<Digest> {
  Digest? value;

  @override
  void add(Digest data) => value = data;

  @override
  void close() {}
}
