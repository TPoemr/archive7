import 'archive_engine.dart';

/// Web 端的 FFI 引擎桩实现。
///
/// `dart:ffi` 在 Web 不可用，通过条件导入（`dart.library.ffi`）自动切换到本实现。
class FfiArchiveEngine extends ArchiveEngine {
  @override
  String get name => '原生归档库（Web 端不可用）';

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
      const ArchiveResult(success: false, message: 'Web 端不支持原生归档库');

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
      const ArchiveResult(success: false, message: 'Web 端不支持原生归档库');

  @override
  Future<ArchiveResult> test(
    String archivePath, {
    String? password,
    String? taskId,
    int speedLimit = 100,
  }) async =>
      const ArchiveResult(success: false, message: 'Web 端不支持原生归档库');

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
