import 'dart:async';

/// 归档引擎抽象层：屏蔽 7-Zip 的调用方式差异。
///
/// 实现策略：
/// - Linux / Windows：优先使用系统上的 `7zz` / `7z` / `7za` 可执行文件，
///   通过子进程调用（[ProcessArchiveEngine]）。
/// - HarmonyOS：进程受限，改用 FFI 直连 `lib7z.so`（[FfiArchiveEngine]）。
/// - Web / 无 7-Zip：降级为内置的纯 Dart 实现（[PureDartArchiveEngine]），
///   仅支持 ZIP 的读写，用于演示与降级。
abstract class ArchiveEngine {
  /// 引擎标识（用于设置页显示）。
  String get name;

  /// 是否支持对正在执行的任务做真实进程控制。
  bool get supportsTaskControl => false;

  /// 引擎是否可用。
  Future<bool> isAvailable();

  /// 引擎能力描述。
  Future<List<String>> supportedFormats();

  /// 可创建（而不只是读取）的格式。
  Future<List<String>> supportedCreateFormats() => supportedFormats();

  /// 通过真实样本压缩估算完整任务的体积与耗时。
  Future<ArchiveCompressionEstimate?> estimateCompression({
    required List<String> inputs,
    required String format,
    int level = 6,
  }) async =>
      null;

  /// 列目录：返回 [dir] 下各归档文件的条目。
  Future<List<ArchiveEntry>> list(String dir, {ArchiveQueryOptions? options});

  /// 列出归档内部文件。
  Future<List<ArchiveEntry>> listInside(String archivePath);

  /// 列出需要密码（尤其是加密文件名）的归档内容。
  Future<List<ArchiveEntry>> listInsideWithPassword(
    String archivePath, {
    String? password,
  }) =>
      listInside(archivePath);

  /// 从归档内直接读取前 [maxBytes] 字节，用于免落盘预览。
  Future<List<int>> readInside(
    String archivePath,
    String entryPath, {
    int maxBytes = 64 * 1024,
  }) async =>
      const [];

  Future<List<int>> readInsideWithPassword(
    String archivePath,
    String entryPath, {
    int maxBytes = 64 * 1024,
    String? password,
  }) =>
      readInside(archivePath, entryPath, maxBytes: maxBytes);

  /// 把归档内单个条目完整提取到临时文件。
  ///
  /// 全文检索与音视频预览不能使用截断的 [readInside] 数据；实现必须
  /// 在提取失败时返回 `false`，不能留下“读到了一半”的假成功。
  Future<bool> extractEntryToFile(
    String archivePath,
    String entryPath,
    String outputPath, {
    String? password,
  }) async =>
      false;

  /// 创建归档。
  ///
  /// [onProgress] 在执行期间回调真实进度（百分比 / 当前文件 / 已处理字节）。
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
  });

  /// 解压归档。
  ///
  /// [onProgress] 在执行期间回调真实进度。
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
  });

  /// 测试归档完整性。
  Future<ArchiveResult> test(
    String archivePath, {
    String? password,
    String? taskId,
    int speedLimit = 100,
  });

  /// 恢复损坏归档中的可读条目。
  ///
  /// 7-Zip 不提供真正的“重建归档”命令，因此实现必须明确区分
  /// 完整校验、部分恢复和完全失败，不能把普通解压包装成修复成功。
  Future<ArchiveResult> repair({
    required String archivePath,
    required String outputDir,
    String? password,
    bool keepStructure = true,
    String? taskId,
    int speedLimit = 100,
    ArchiveProgress? onProgress,
  }) async =>
      const ArchiveResult(
        success: false,
        message: '当前归档后端不支持损坏数据恢复',
      );

  /// 生成一个删除指定内部条目的新归档，保留原归档不变。
  Future<ArchiveResult> removeEntries({
    required String archivePath,
    required List<String> entryPaths,
    required String outputPath,
    String? password,
    ArchiveProgress? onProgress,
  }) async =>
      const ArchiveResult(
        success: false,
        message: '当前归档后端不支持归档内条目重建',
      );

  Future<ArchiveResult> editArchive(ArchiveEditRequest request) async =>
      const ArchiveResult(
        success: false,
        message: '当前归档后端不支持归档内容编辑',
      );

  /// 判断已存在的文件是否为损坏归档（如上次压缩被中断的残留）。
  ///
  /// 需要密码的加密归档不算损坏；探测失败时保守返回 false。
  Future<bool> isCorruptArchive(String path) async => false;

  /// 探测归档是否加密（内容加密或文件名加密）。
  ///
  /// 供解压向导自动提示输入密码 / 自动尝试密码本。
  Future<bool> isEncrypted(String path) async => false;

  /// 列出解压目标中已经存在的条目。
  ///
  /// 交互式“询问”策略需要在启动 7-Zip 前完成冲突检测。
  Future<List<String>> extractConflicts({
    required String archivePath,
    required String outputDir,
    bool createSubFolder = true,
    String? password,
  }) async =>
      const [];

  /// 暂停正在执行的任务。
  Future<bool> pauseTask(String taskId) async => false;

  /// 继续已暂停的任务。
  Future<bool> resumeTask(String taskId) async => false;

  /// 动态调整正在执行任务的速度上限（0–100%）。
  Future<bool> setTaskSpeedLimit(String taskId, int speedLimit) async => false;

  /// 终止正在执行的任务。
  Future<bool> cancelTask(String taskId) async => false;

  /// 计算哈希。
  Future<Map<String, String>> hash(String path, List<String> algorithms);

  /// 生成 7z 命令行（供「批处理命令行」向导使用）。
  String buildCommand({
    required String operation,
    required String source,
    required String output,
    String format = '7z',
    int level = 5,
    bool recursive = true,
    bool showProgress = false,
    bool overwrite = true,
  });
}

/// 同名文件冲突策略。
enum OverwritePolicy {
  ask,
  overwriteAll,
  skip,

  /// 保留两者：解出的文件自动改名（7-Zip `-aou`）。
  renameExtracted,

  /// 保留两者：磁盘上已存在的文件自动改名（7-Zip `-aot`）。
  renameExisting,
}

/// 复合 TAR 创建时，多个输入拥有同名顶层条目的处理策略。
enum TarNameConflictPolicy {
  /// 拒绝创建（默认，保持既有行为）。
  reject,

  /// 自动改名：第二个同名条目变为 `name (2)`，依此类推。
  autoRename,
}

/// 归档条目。
class ArchiveEntry {
  final String path;
  final String name;
  final int size;
  final int packedSize;
  final String? crc;
  final DateTime? modified;
  final bool isDirectory;
  final int? attributes;

  const ArchiveEntry({
    required this.path,
    required this.name,
    this.size = 0,
    this.packedSize = 0,
    this.crc,
    this.modified,
    this.isDirectory = false,
    this.attributes,
  });

  /// 节省百分比；负值表示归档比原始数据更大。
  int get ratio {
    if (size <= 0) return 0;
    return ((size - packedSize) * 100 / size).round();
  }
}

class ArchiveCompressionEstimate {
  final int totalInputBytes;
  final int sampledBytes;
  final int estimatedArchiveBytes;
  final Duration estimatedDuration;
  final String format;
  final int level;

  const ArchiveCompressionEstimate({
    required this.totalInputBytes,
    required this.sampledBytes,
    required this.estimatedArchiveBytes,
    required this.estimatedDuration,
    required this.format,
    required this.level,
  });
}

class ArchiveEditRequest {
  final String archivePath;
  final List<String> addPaths;
  final List<String> deleteEntries;
  final Map<String, String> renames;
  final String outputPath;
  final bool updateOriginal;
  final String? password;
  final bool encryptContent;
  final bool encryptNames;
  final int? imageIndex;

  const ArchiveEditRequest({
    required this.archivePath,
    required this.outputPath,
    this.addPaths = const [],
    this.deleteEntries = const [],
    this.renames = const {},
    this.updateOriginal = false,
    this.password,
    this.encryptContent = false,
    this.encryptNames = false,
    this.imageIndex,
  });
}

/// 归档操作结果。
class ArchiveResult {
  final bool success;
  final String message;
  final int exitCode;
  final List<String> output;
  final Duration elapsed;

  /// 修复操作实际恢复的文件数。
  final int recoveredFiles;

  /// 修复是否只恢复了部分可读数据。
  final bool partial;

  /// 修复后重建出的新归档路径。
  final String? repairedArchivePath;

  final String? editedArchivePath;

  const ArchiveResult({
    required this.success,
    required this.message,
    this.exitCode = 0,
    this.output = const [],
    this.elapsed = Duration.zero,
    this.recoveredFiles = 0,
    this.partial = false,
    this.repairedArchivePath,
    this.editedArchivePath,
  });

  static const ok = ArchiveResult(success: true, message: '操作成功');
}

/// 查询选项。
class ArchiveQueryOptions {
  final String? filter;
  final bool recursive;
  final List<String> extensions;

  const ArchiveQueryOptions({
    this.filter,
    this.recursive = false,
    this.extensions = const [],
  });
}

/// 进度回调。
///
/// 由引擎在真实执行过程中调用，把后端解析出的进度回传给 UI。
typedef ArchiveProgress = void Function(ArchiveProgressInfo info);

/// 归档后端执行失败。
///
/// 查询类接口（列目录 / 列归档内容）无法用返回值表达失败，
/// 因此失败时抛此异常，由服务层转成可展示的错误信息——
/// 否则「读不到」会被上层当成「空结果」。
class ArchiveBackendException implements Exception {
  final String message;
  const ArchiveBackendException(this.message);

  @override
  String toString() => message;
}

/// 归档可部分读取：后端报告失败，但已能从输出解析出部分条目。
///
/// 典型场景：tar.gz / 流式归档下载中断导致尾部截断——
/// 清单与预览应展示可读出的条目并附截断警告，而不是整体失败。
/// 是 [ArchiveBackendException] 的子类，解压等严格路径的既有
/// catch 行为不受影响。
class ArchivePartialListException extends ArchiveBackendException {
  /// 已能解析出的条目（顺序与后端输出一致）。
  final List<ArchiveEntry> entries;

  const ArchivePartialListException(super.message, this.entries);
}

/// 去掉归档文件名上的归档扩展名，得到用于建目录的基名。
///
/// 处理复合扩展名与分卷后缀：
/// - `photo.tar.gz` → `photo`
/// - `backup.7z.001` → `backup`
String archiveStemOf(String fileName) {
  final norm = fileName.replaceAll('\\', '/');
  final name = norm.substring(norm.lastIndexOf('/') + 1);

  var stem = name.replaceFirst(
    RegExp(r'\.(00\d|part\d+|r\d\d)$', caseSensitive: false),
    '',
  );
  for (var i = 0; i < 2; i++) {
    final next = stem.replaceFirst(
      RegExp(
        r'\.(7z|zip|rar|tar|gz|tgz|bz2|xz|zst|lzma|iso|cab|lzh|arj|cpio|rpm|deb|wim|z)$',
        caseSensitive: false,
      ),
      '',
    );
    if (next == stem) break;
    stem = next;
  }
  stem = stem.trim();
  if (stem.isEmpty ||
      stem == '.' ||
      stem == '..' ||
      !stem.contains(RegExp(r'[^.\s]')) ||
      stem.contains('\u0000') ||
      RegExp(r'[<>:"/\\|?*]').hasMatch(stem) ||
      RegExp(
        r'^(?:con|prn|aux|nul|clock\$|conin\$|conout\$|com[1-9¹²³]|lpt[1-9¹²³])[ .]*(?:\.|$)',
        caseSensitive: false,
      ).hasMatch(stem)) {
    return 'extracted';
  }
  return stem;
}

/// 一次真实执行过程中的进度快照。
class ArchiveProgressInfo {
  /// 总进度百分比（0–100）。
  final int percent;

  /// 当前正在处理的文件名（可为空）。
  final String currentFile;

  /// 已处理字节数（未知时为 0）。
  final int processedBytes;

  /// 总字节数（未知时为 0）。
  final int totalBytes;

  /// 阶段说明（如「正在压缩」「正在解压」）。
  final String phase;

  const ArchiveProgressInfo({
    required this.percent,
    this.currentFile = '',
    this.processedBytes = 0,
    this.totalBytes = 0,
    this.phase = '',
  });

  /// 已处理字节占总字节的比例（0–1），未知时为 0。
  double get ratio =>
      (totalBytes <= 0) ? 0 : (processedBytes / totalBytes).clamp(0.0, 1.0);
}
