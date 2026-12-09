import 'package:flutter/material.dart';

import '../core/state/models.dart';
import 'archive_engine.dart';
import 'archive_format_capabilities.dart';
import 'engine_factory.dart';

/// 带失败原因的查询结果。
///
/// 用于区分「查询成功但结果为空」与「查询失败」——原实现把异常吞成空列表，
/// 上层无法判断是归档为空还是后端出错（安全检查尤甚，会把读不到当成没问题）。
class ArchiveQuery<T> {
  final T data;

  /// 失败原因；null 表示调用成功（[data] 可能为空）。
  final String? error;

  const ArchiveQuery.ok(this.data) : error = null;
  const ArchiveQuery.fail(this.data, this.error);

  bool get ok => error == null;
  bool get failed => error != null;
}

/// 归档服务：把 [ArchiveEngine] 的原始能力包装为应用可直接消费的结果。
class ArchiveService {
  ArchiveService({ArchiveEngine? engine})
      : _engine = engine ?? ArchiveEngineFactory.create();

  final ArchiveEngine _engine;

  ArchiveEngine get engine => _engine;

  /// 当前后端是否支持真实任务控制。
  bool get supportsTaskControl => _engine.supportsTaskControl;

  /// 后端是否可用（供基准测试等调用方提前判断）。
  Future<bool> isAvailable() async {
    try {
      return await _engine.isAvailable();
    } catch (_) {
      return false;
    }
  }

  /// 扫描目录，返回适配 UI 的文件列表（失败时为空列表且无法与「空目录」区分）。
  ///
  /// 需要区分时请用 [scanDirectoryChecked]。
  Future<List<ArchiveFile>> scanDirectory(String dir) async {
    final r = await scanDirectoryChecked(dir);
    return r.data;
  }

  /// 扫描目录，保留失败原因。
  Future<ArchiveQuery<List<ArchiveFile>>> scanDirectoryChecked(
      String dir) async {
    try {
      final raw = await _engine.list(dir, options: const ArchiveQueryOptions());
      return ArchiveQuery.ok(raw.map(_toArchiveFile).toList());
    } catch (e) {
      return ArchiveQuery.fail(const <ArchiveFile>[], '读取目录失败：$e');
    }
  }

  /// 列出归档内部文件（免解压预览）。
  Future<List<ArchiveEntry>> listInside(String archivePath) async {
    final r = await listInsideChecked(archivePath);
    return r.data;
  }

  Future<List<int>> readInside(
    String archivePath,
    String entryPath, {
    int maxBytes = 64 * 1024,
    String? password,
  }) =>
      _engine.readInsideWithPassword(
        archivePath,
        entryPath,
        maxBytes: maxBytes,
        password: password,
      );

  /// 完整提取一个归档条目到临时文件。
  Future<bool> extractEntryToFile(
    String archivePath,
    String entryPath,
    String outputPath, {
    String? password,
  }) =>
      _engine.extractEntryToFile(
        archivePath,
        entryPath,
        outputPath,
        password: password,
      );

  /// 列出归档内部文件，保留失败原因。
  ///
  /// 部分可读（截断/损坏但已解析出条目）时返回「有数据 + 有错误」，
  /// 上层据此展示部分清单并附警告横幅。
  Future<ArchiveQuery<List<ArchiveEntry>>> listInsideChecked(
    String archivePath, {
    String? password,
  }) async {
    try {
      final entries = await _engine.listInsideWithPassword(
        archivePath,
        password: password,
      );
      return ArchiveQuery.ok(entries);
    } on ArchivePartialListException catch (e) {
      return ArchiveQuery.fail(e.entries, e.message);
    } catch (e) {
      return ArchiveQuery.fail(const <ArchiveEntry>[], '读取归档失败：$e');
    }
  }

  /// 计算哈希（失败时为空 map 且无法与「文件不存在」区分）。
  ///
  /// 需要区分时请用 [hashChecked]。
  Future<Map<String, String>> hash(String path, List<String> algorithms) async {
    final r = await hashChecked(path, algorithms);
    return r.data;
  }

  /// 计算哈希，保留失败原因。
  Future<ArchiveQuery<Map<String, String>>> hashChecked(
    String path,
    List<String> algorithms,
  ) async {
    try {
      final map = await _engine.hash(path, algorithms);
      if (map.isEmpty) {
        return const ArchiveQuery.fail({}, '后端未返回任何摘要（算法可能不受支持）');
      }
      return ArchiveQuery.ok(map);
    } catch (e) {
      return ArchiveQuery.fail(const {}, '计算哈希失败：$e');
    }
  }

  /// 执行压缩。
  ///
  /// [onProgress] 回传真实进度（由引擎解析 7-Zip 的 `-bsp1` 输出）。
  Future<ArchiveResult> compress({
    required List<String> inputs,
    required String outputPath,
    String format = '7z',
    int level = 6,
    String? password,
    bool encryptContent = false,
    bool encryptNames = false,
    int? volumeSize,
    String? taskId,
    int speedLimit = 100,
    int? memoryLimitMb,
    int? threads,
    bool preservePosixMeta = false,
    TarNameConflictPolicy tarNameConflict = TarNameConflictPolicy.reject,
    ArchiveProgress? onProgress,
  }) async {
    return _engine.create(
      inputs: inputs,
      outputPath: outputPath,
      format: format,
      level: level,
      encryptContent: encryptContent,
      encryptNames: encryptNames,
      password: password,
      volumeSize: volumeSize,
      taskId: taskId,
      speedLimit: speedLimit,
      memoryLimitMb: memoryLimitMb,
      threads: threads,
      preservePosixMeta: preservePosixMeta,
      tarNameConflict: tarNameConflict,
      onProgress: onProgress,
    );
  }

  /// 执行解压。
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
    return _engine.extract(
      archivePath: archivePath,
      outputDir: outputDir,
      password: password,
      keepStructure: keepStructure,
      createSubFolder: createSubFolder,
      overwrite: overwrite,
      taskId: taskId,
      speedLimit: speedLimit,
      stripComponents: stripComponents,
      onProgress: onProgress,
    );
  }

  /// 测试归档。
  Future<ArchiveResult> test(
    String archivePath, {
    String? password,
    String? taskId,
    int speedLimit = 100,
  }) async {
    return _engine.test(
      archivePath,
      password: password,
      taskId: taskId,
      speedLimit: speedLimit,
    );
  }

  /// 使用正式完整性测试验证一个候选密码。
  Future<bool> verifyPassword(
    String archivePath,
    String password, {
    String? taskId,
  }) async {
    if (archivePath.isEmpty || password.isEmpty) return false;
    final result = await test(archivePath, password: password, taskId: taskId);
    return result.success;
  }

  /// 恢复损坏归档中的可读条目。
  Future<ArchiveResult> repair({
    required String archivePath,
    required String outputDir,
    String? password,
    bool keepStructure = true,
    String? taskId,
    int speedLimit = 100,
    ArchiveProgress? onProgress,
  }) =>
      _engine.repair(
        archivePath: archivePath,
        outputDir: outputDir,
        password: password,
        keepStructure: keepStructure,
        taskId: taskId,
        speedLimit: speedLimit,
        onProgress: onProgress,
      );

  Future<ArchiveResult> removeEntries({
    required String archivePath,
    required List<String> entryPaths,
    required String outputPath,
    String? password,
    ArchiveProgress? onProgress,
  }) =>
      _engine.removeEntries(
        archivePath: archivePath,
        entryPaths: entryPaths,
        outputPath: outputPath,
        password: password,
        onProgress: onProgress,
      );

  Future<ArchiveResult> editArchive(ArchiveEditRequest request) =>
      _engine.editArchive(request);

  /// 已存在的输出文件是否为损坏归档（压缩中断残留等）。
  Future<bool> isCorruptArchive(String path) => _engine.isCorruptArchive(path);

  /// 归档是否加密（内容或文件名），供解压向导自动提示/密码本匹配。
  Future<bool> isEncrypted(String path) => _engine.isEncrypted(path);

  /// 检查解压目标中的冲突条目。
  Future<List<String>> extractConflicts({
    required String archivePath,
    required String outputDir,
    bool createSubFolder = true,
    String? password,
  }) async {
    try {
      return await _engine.extractConflicts(
        archivePath: archivePath,
        outputDir: outputDir,
        createSubFolder: createSubFolder,
        password: password,
      );
    } catch (_) {
      // 无法预读时让实际解压流程返回明确的格式/密码错误，避免在确认阶段崩溃。
      return const [];
    }
  }

  Future<ArchiveCompressionEstimate?> estimateCompression({
    required List<String> inputs,
    required String format,
    int level = 6,
  }) =>
      _engine.estimateCompression(
        inputs: inputs,
        format: format,
        level: level,
      );

  /// 暂停真实执行任务。
  Future<bool> pauseTask(String taskId) => _engine.pauseTask(taskId);

  /// 继续真实执行任务。
  Future<bool> resumeTask(String taskId) => _engine.resumeTask(taskId);

  /// 更新真实执行任务的限速。
  Future<bool> setTaskSpeedLimit(String taskId, int speedLimit) =>
      _engine.setTaskSpeedLimit(taskId, speedLimit);

  /// 终止真实执行任务。
  Future<bool> cancelTask(String taskId) => _engine.cancelTask(taskId);

  /// 生成 7z 命令行。
  String buildCommand({
    required String operation,
    required String source,
    required String output,
    String format = '7z',
    int level = 5,
    bool recursive = true,
    bool showProgress = false,
    bool overwrite = true,
  }) =>
      _engine.buildCommand(
        operation: operation,
        source: source,
        output: output,
        format: format,
        level: level,
        recursive: recursive,
        showProgress: showProgress,
        overwrite: overwrite,
      );

  /// 把引擎条目转换为 UI 模型。
  ArchiveFile _toArchiveFile(ArchiveEntry e) {
    final name = e.name;
    if (e.isDirectory) {
      return ArchiveFile(
        name: name,
        ext: '',
        size: '—',
        packed: '—',
        ratio: 0,
        type: '文件夹',
        date: _formatDate(e.modified),
        crc: '—',
        kind: 'directory',
        path: e.path.contains('/')
            ? e.path.substring(0, e.path.lastIndexOf('/'))
            : '.',
        color: const Color(0xFF60A5FA),
        fullPath: e.path,
      );
    }
    final dot = name.lastIndexOf('.');
    final ext = dot > 0 ? name.substring(dot + 1) : '';
    final base = dot > 0 ? name.substring(0, dot) : name;

    return ArchiveFile(
      name: base,
      ext: ext,
      size: AppStateBytes.format(e.size),
      packed: AppStateBytes.format(e.packedSize),
      ratio: e.ratio,
      type: _typeLabel(ext),
      date: _formatDate(e.modified),
      crc: e.crc ?? '—',
      kind: _kindOf(ext),
      path: e.path.contains('/')
          ? e.path.substring(0, e.path.lastIndexOf('/'))
          : '.',
      color: _colorOf(ext),
      sizeBytes: e.size,
      packedBytes: e.packedSize,
      fullPath: e.path,
    );
  }

  static String _typeLabel(String ext) => switch (ext.toLowerCase()) {
        'zip' => 'ZIP 归档',
        '7z' => '7Z 归档',
        'rar' => 'RAR 归档',
        'tar' => 'TAR 归档',
        'gz' || 'gzip' => 'GZIP 压缩',
        'xz' => 'XZ 压缩',
        'zst' => 'ZSTD 压缩',
        'bz2' => 'BZIP2 压缩',
        'iso' => 'ISO 镜像',
        'cab' => 'CAB 归档',
        'wim' || 'swm' || 'esd' => 'WIM 镜像',
        'cpio' => 'CPIO 归档',
        'arj' => 'ARJ 归档',
        'lzh' || 'lha' => 'LZH 归档',
        'deb' => 'Debian 包',
        'rpm' => 'RPM 包',
        'lzma' => 'LZMA 压缩',
        'exe' => '可执行文件',
        'dll' => '动态库',
        'mp4' => 'MP4 视频',
        'mov' => 'MOV 视频',
        'mkv' => 'MKV 视频',
        'jpg' || 'jpeg' => 'JPEG 图像',
        'png' => 'PNG 图像',
        'webp' => 'WebP 图像',
        'psd' => 'PSD 图像',
        'pdf' => 'PDF 文档',
        'doc' || 'docx' => 'Word 文档',
        'xls' || 'xlsx' => 'XLSX 表格',
        'ppt' || 'pptx' => 'PPTX 演示',
        'csv' => 'CSV 表格',
        'json' => 'JSON 配置',
        'xml' => 'XML 配置',
        'yaml' || 'yml' => 'YAML 配置',
        'md' => 'Markdown',
        'txt' => '纯文本',
        'html' => 'HTML 页面',
        'css' => '样式表',
        _ => ext.toUpperCase().isEmpty ? '未知' : '${ext.toUpperCase()} 文件',
      };

  static String _kindOf(String ext) {
    if (ArchiveFormatCapabilities.isArchiveExtension(ext)) return 'archive';
    return switch (ext.toLowerCase()) {
      'mp4' || 'mov' || 'mkv' || 'avi' => 'video',
      'mp3' || 'm4a' || 'aac' || 'flac' || 'ogg' || 'opus' || 'wav' => 'audio',
      'jpg' || 'jpeg' || 'png' || 'webp' || 'psd' || 'gif' => 'image',
      'xls' || 'xlsx' || 'csv' => 'sheet',
      'pdf' => 'pdf',
      'json' ||
      'md' ||
      'txt' ||
      'xml' ||
      'yaml' ||
      'dart' ||
      'cpp' ||
      'h' =>
        'code',
      _ => 'file',
    };
  }

  static Color _colorOf(String ext) => switch (ext.toLowerCase()) {
        'zip' => const Color(0xFF6366f1),
        '7z' => const Color(0xFF4f46e5),
        'rar' => const Color(0xFFf59e0b),
        'tar' || 'gz' || 'xz' || 'zst' || 'bz2' => const Color(0xFF22d3ee),
        'iso' => const Color(0xFF8b5cf6),
        'mp4' || 'mov' || 'mkv' => const Color(0xFF0ea5e9),
        'jpg' || 'jpeg' || 'png' || 'webp' || 'gif' => const Color(0xFFec4899),
        'psd' => const Color(0xFFa855f7),
        'pdf' => const Color(0xFFE11d48),
        'xls' || 'xlsx' || 'csv' => const Color(0xFF059669),
        'ppt' || 'pptx' => const Color(0xFFea580c),
        'json' || 'xml' || 'yaml' => const Color(0xFF64748b),
        'md' || 'txt' => const Color(0xFF475569),
        _ => const Color(0xFF64748b),
      };

  static String _formatDate(DateTime? d) {
    if (d == null) return '—';
    String p(int v) => v.toString().padLeft(2, '0');
    return '${d.year}-${p(d.month)}-${p(d.day)} ${p(d.hour)}:${p(d.minute)}';
  }
}

/// 字节格式化（独立工具，避免与 UI 层耦合）。
class AppStateBytes {
  const AppStateBytes._();

  static String format(int bytes) {
    if (bytes <= 0) return '0 B';
    const units = ['B', 'KB', 'MB', 'GB', 'TB'];
    var v = bytes.toDouble();
    var i = 0;
    while (v >= 1024 && i < units.length - 1) {
      v /= 1024;
      i++;
    }
    final s = v >= 100 || i == 0 ? v.toStringAsFixed(0) : v.toStringAsFixed(1);
    return '$s ${units[i]}';
  }
}
