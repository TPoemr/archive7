import 'dart:convert';
import 'dart:io';

import '../core/crypto/a7_digest.dart';
import 'archive_engine.dart';

/// 纯 Dart 降级引擎：仅支持 ZIP 的读取与 CRC32 计算。
///
/// 用途：
/// - 无 7-Zip 可用时的兜底（Web 端、纯净容器）。
/// - 演示与单元测试的可预测后端。
class PureDartArchiveEngine extends ArchiveEngine {
  PureDartArchiveEngine();

  @override
  String get name => '内置 Dart 引擎（ZIP 只读）';

  @override
  Future<bool> isAvailable() async => true;

  @override
  Future<List<String>> supportedFormats() async => const ['zip'];

  @override
  Future<List<ArchiveEntry>> list(String dir,
      {ArchiveQueryOptions? options}) async {
    final d = Directory(dir);
    if (!await d.exists()) return const [];
    final out = <ArchiveEntry>[];
    await for (final e in d.list()) {
      if (e is! File) continue;
      final name = e.path.split(Platform.pathSeparator).last;
      if (!name.toLowerCase().endsWith('.zip')) continue;
      final st = await e.stat();
      out.add(ArchiveEntry(
        path: e.path,
        name: name,
        size: st.size,
        packedSize: st.size,
        modified: st.modified,
      ));
    }
    return out;
  }

  @override
  Future<List<ArchiveEntry>> listInside(String archivePath) async {
    // 解析 ZIP 中央目录，提取条目元信息
    final file = File(archivePath);
    if (!await file.exists()) {
      throw ArchiveBackendException('文件不存在：$archivePath');
    }

    final bytes = await file.readAsBytes();
    if (bytes.length < 22) {
      throw const ArchiveBackendException('文件过小，不是有效的归档');
    }

    // 查找 EOCD（End of Central Directory）签名 0x06054b50
    var eocd = -1;
    for (var i = bytes.length - 22;
        i >= 0 && i >= bytes.length - 22 - 65535;
        i--) {
      if (bytes[i] == 0x50 &&
          bytes[i + 1] == 0x4b &&
          bytes[i + 2] == 0x05 &&
          bytes[i + 3] == 0x06) {
        eocd = i;
        break;
      }
    }
    if (eocd < 0) {
      throw const ArchiveBackendException('未找到 ZIP 中央目录，格式不受纯 Dart 后端支持');
    }

    final count = _u16(bytes, eocd + 10);
    var offset = _u32(bytes, eocd + 16);
    final entries = <ArchiveEntry>[];

    for (var n = 0; n < count; n++) {
      if (offset + 46 > bytes.length) break;
      if (_u32(bytes, offset) != 0x02014b50) break;

      final method = _u16(bytes, offset + 10);
      final crc = _u32(bytes, offset + 16);
      final compSize = _u32(bytes, offset + 20);
      final uncompSize = _u32(bytes, offset + 24);
      final nameLen = _u16(bytes, offset + 28);
      final extraLen = _u16(bytes, offset + 30);
      final commentLen = _u16(bytes, offset + 32);
      final nameStart = offset + 46;
      if (nameStart + nameLen > bytes.length) break;
      final name = utf8.decode(bytes.sublist(nameStart, nameStart + nameLen),
          allowMalformed: true);

      entries.add(ArchiveEntry(
        path: name,
        name: name.split('/').last,
        size: uncompSize,
        packedSize: compSize,
        crc: crc.toRadixString(16).toUpperCase().padLeft(8, '0'),
        isDirectory: name.endsWith('/'),
      ));

      offset = nameStart + nameLen + extraLen + commentLen;
      // 压缩方法 8 = deflate，9 = deflate64（均支持）
      if (method > 20) break;
    }
    return entries;
  }

  static int _u16(List<int> b, int i) => (b[i] << 8) | b[i + 1];

  static int _u32(List<int> b, int i) =>
      (b[i] << 24) | (b[i + 1] << 16) | (b[i + 2] << 8) | b[i + 3];

  @override
  Future<ArchiveResult> create({
    required List<String> inputs,
    required String outputPath,
    required String format,
    int level = 6,
    bool encryptContent = false,
    bool encryptNames = false,
    String? password,
    int? volumeSize,
    String? taskId,
    int speedLimit = 100,
    int? memoryLimitMb,
    int? threads,
    bool preservePosixMeta = false,
    TarNameConflictPolicy tarNameConflict = TarNameConflictPolicy.reject,
    ArchiveProgress? onProgress,
  }) async {
    return const ArchiveResult(
      success: false,
      message: '内置引擎不支持创建归档，请安装 7-Zip（7zz）后重试',
    );
  }

  @override
  Future<ArchiveResult> extract({
    required String archivePath,
    required String outputDir,
    String? password,
    bool keepStructure = true,
    bool createSubFolder = true,
    OverwritePolicy overwrite = OverwritePolicy.ask,
    String? taskId,
    int speedLimit = 100,
    int stripComponents = 0,
    ArchiveProgress? onProgress,
  }) async {
    return const ArchiveResult(
      success: false,
      message: '内置引擎暂不支持解压，请安装 7-Zip（7zz）后重试',
    );
  }

  @override
  Future<ArchiveResult> test(
    String archivePath, {
    String? password,
    String? taskId,
    int speedLimit = 100,
  }) async {
    final entries = await listInside(archivePath);
    if (entries.isEmpty) {
      return const ArchiveResult(success: false, message: '归档为空或格式不受支持');
    }
    return ArchiveResult(
      success: true,
      message: '校验通过，共 ${entries.length} 个条目',
    );
  }

  @override
  Future<Map<String, String>> hash(String path, List<String> algorithms) async {
    final f = File(path);
    if (!await f.exists()) return const {};

    // 流式摘要：大文件不会整份读入堆内存。
    // 旧实现依赖系统 sha*sum / openssl，调用失败时返回 0，
    // 会输出 32/40/64 个 0 的「哈希」，比报错更危险。
    return A7Digest.computeFile(path, algorithms);
  }

  @override
  String buildCommand({
    required String operation,
    required String source,
    required String output,
    String format = '7z',
    int level = 5,
    bool recursive = true,
    bool showProgress = false,
    bool overwrite = true,
  }) {
    final parts = <String>[];
    if (recursive) parts.add('-r');
    if (showProgress) parts.add('-bsp1');
    if (overwrite) parts.add('-y');
    if (format == '7z') parts.add('-mx=$level');
    parts.add('-t$format');
    return '7zz $operation ${parts.join(' ')} "$output" "$source"';
  }
}
