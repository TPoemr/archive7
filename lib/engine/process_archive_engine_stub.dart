import 'archive_engine.dart';

/// 桌面平台的进程引擎入口占位。
///
/// 真正的实现位于 `process_archive_engine.dart`（依赖 `dart:io`），
/// Web 端通过条件导入回退到本文件。
class ProcessArchiveEngine extends ArchiveEngine {
  ProcessArchiveEngine({
    this.executablePath,
    this.resourceRoots = const [],
  });

  final String? executablePath;
  final List<String> resourceRoots;

  @override
  String get name => '7-Zip 命令行（Web 端不可用）';

  @override
  Future<bool> isAvailable() async => false;

  @override
  Future<List<String>> supportedFormats() async => const [];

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
      const ArchiveResult(success: false, message: 'Web 端不支持子进程调用 7-Zip');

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
      const ArchiveResult(success: false, message: 'Web 端不支持子进程调用 7-Zip');

  @override
  Future<ArchiveResult> test(
    String archivePath, {
    String? password,
    String? taskId,
    int speedLimit = 100,
  }) async =>
      const ArchiveResult(success: false, message: 'Web 端不支持子进程调用 7-Zip');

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
