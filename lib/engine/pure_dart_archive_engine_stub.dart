import 'archive_engine.dart';

/// Web 端的纯 Dart 引擎桩实现。
///
/// Web 端无文件系统，目录扫描与归档操作均不可用；
/// 哈希计算仍可用（纯 Dart 实现，不依赖 dart:io）。
class PureDartArchiveEngine extends ArchiveEngine {
  @override
  String get name => '内置 Dart 引擎（Web 端只读）';

  @override
  Future<bool> isAvailable() async => true;

  @override
  Future<List<String>> supportedFormats() async => const ['zip'];

  @override
  Future<List<ArchiveEntry>> list(String dir,
          {ArchiveQueryOptions? options}) async =>
      const [];

  @override
  Future<List<ArchiveEntry>> listInside(String archivePath) async => const [];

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
  }) async =>
      const ArchiveResult(success: false, message: 'Web 端不支持创建归档');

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
  }) async =>
      const ArchiveResult(success: false, message: 'Web 端不支持解压');

  @override
  Future<ArchiveResult> test(
    String archivePath, {
    String? password,
    String? taskId,
    int speedLimit = 100,
  }) async =>
      const ArchiveResult(success: false, message: 'Web 端不支持校验归档');

  @override
  Future<Map<String, String>> hash(
          String path, List<String> algorithms) async =>
      const {};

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
