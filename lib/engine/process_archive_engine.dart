import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as path_util;

import '../core/crypto/a7_digest.dart';
import '../core/files/archive_version_service.dart';
import '../core/files/file_operations.dart';
import '../core/files/posix_metadata.dart';
import '../core/search/bundled_tool_resolver.dart';
import 'archive_engine.dart';
import 'archive_format_capabilities.dart';
import 'compression_memory_guard.dart';
import 'speed_governor.dart';

typedef _OpenProcessNative = Pointer<Void> Function(Uint32, Int32, Uint32);
typedef _OpenProcessDart = Pointer<Void> Function(int, int, int);
typedef _ProcessOperationNative = Int32 Function(Pointer<Void>);
typedef _ProcessOperationDart = int Function(Pointer<Void>);
typedef _CloseHandleNative = Int32 Function(Pointer<Void>);
typedef _CloseHandleDart = int Function(Pointer<Void>);

String? _tarCreateExtension(String format) => switch (format.toLowerCase()) {
      'tar' => 'tar',
      'tar.gz' || 'tgz' => 'tar.gz',
      'tar.bz2' || 'tbz2' => 'tar.bz2',
      'tar.xz' || 'txz' => 'tar.xz',
      'tar.zst' || 'tar.zstd' || 'tzst' => 'tar.zst',
      _ => null,
    };

String? _tarCompoundExtensionOfPath(String archivePath) {
  final lower = archivePath.toLowerCase();
  for (final extension in const [
    'tar.gz',
    'tgz',
    'tar.bz2',
    'tbz2',
    'tar.xz',
    'txz',
    'tar.zst',
    'tar.zstd',
  ]) {
    if (lower.endsWith('.$extension')) return extension;
  }
  return null;
}

String _decodeProcessText(Object? value) {
  if (value is String) return value;
  if (value is! List<int>) return '$value';
  if (value.length >= 2 && value[0] == 0xFF && value[1] == 0xFE) {
    return _decodeUtf16(value.sublist(2));
  }
  if (value.length >= 2 && value[0] == 0xFE && value[1] == 0xFF) {
    return _decodeUtf16(value.sublist(2), bigEndian: true);
  }
  return value.contains(0)
      ? _decodeUtf16(value)
      : utf8.decode(value, allowMalformed: true);
}

String _decodeUtf16(List<int> bytes, {bool bigEndian = false}) {
  final buffer = StringBuffer();
  for (var index = 0; index + 1 < bytes.length; index += 2) {
    final code = bigEndian
        ? (bytes[index] << 8) | bytes[index + 1]
        : bytes[index] | (bytes[index + 1] << 8);
    buffer.writeCharCode(code);
  }
  return buffer.toString();
}

String _externalToolPath(String path) {
  if (!Platform.isWindows) return path;
  final normalized = path.replaceAll('\\', '/');
  final stdio = RegExp(r'^stdio:([A-Za-z]:/)(.*)$').firstMatch(normalized);
  if (stdio != null) {
    return 'stdio:/cygdrive/${stdio.group(1)![0].toLowerCase()}/${stdio.group(2)}';
  }
  if (RegExp(r'^[A-Za-z]:/').hasMatch(normalized)) {
    return '/cygdrive/${normalized[0].toLowerCase()}/${normalized.substring(3)}';
  }
  return normalized;
}

String? _validateCreateRoots(List<String> inputs) {
  if (inputs.isEmpty) return '没有可写入归档的输入';
  final seen = <String, String>{};
  for (final input in inputs) {
    final type = FileSystemEntity.typeSync(input, followLinks: false);
    if (type == FileSystemEntityType.notFound) {
      return '输入不存在：$input';
    }
    final rootName = path_util.basename(input);
    if (rootName.isEmpty || rootName == '.' || rootName == '..') {
      return '无法确定输入条目的名称：$input';
    }
    final key = rootName.toLowerCase();
    final previous = seen[key];
    if (previous != null && previous != input) {
      return '多个输入拥有同名顶层条目「$rootName」，归档内路径会冲突；'
          '请选择它们的共同父目录后重试';
    }
    seen[key] = input;
  }
  return null;
}

/// 解析每个输入在归档内的顶层名称。同名冲突时按策略拒绝或自动改名。
({List<String> names, String? error}) _resolveTarRootNames(
  List<String> inputs,
  TarNameConflictPolicy policy,
) {
  final names = <String>[];
  final used = <String>{};
  for (final input in inputs) {
    final type = FileSystemEntity.typeSync(input, followLinks: false);
    if (type == FileSystemEntityType.notFound) {
      return (names: names, error: '输入不存在：$input');
    }
    var rootName = path_util.basename(input);
    if (rootName.isEmpty || rootName == '.' || rootName == '..') {
      return (names: names, error: '无法确定输入条目的名称：$input');
    }
    final key = rootName.toLowerCase();
    if (used.contains(key)) {
      if (policy == TarNameConflictPolicy.reject) {
        return (
          names: names,
          error: '多个输入拥有同名顶层条目「$rootName」，归档内路径会冲突；'
              '请选择它们的共同父目录后重试，或启用自动改名',
        );
      }
      for (var i = 2; i < 10000; i++) {
        final candidate = '$rootName ($i)';
        if (!used.contains(candidate.toLowerCase())) {
          rootName = candidate;
          break;
        }
      }
    }
    used.add(rootName.toLowerCase());
    names.add(rootName);
  }
  return (names: names, error: null);
}

/// 把输入以新顶层名复制到暂存目录（文件复制，目录递归复制）。
Future<void> _copyEntryForRename(String source, String destination) async {
  final type = FileSystemEntity.typeSync(source, followLinks: false);
  if (type == FileSystemEntityType.directory) {
    final target = Directory(destination)..createSync(recursive: true);
    await for (final entity
        in Directory(source).list(recursive: true, followLinks: false)) {
      final rel = path_util.relative(entity.path, from: source);
      final dest = path_util.join(target.path, rel);
      if (entity is File) {
        await File(dest).parent.create(recursive: true);
        await entity.copy(dest);
      } else if (entity is Directory) {
        await Directory(dest).create(recursive: true);
      } else if (entity is Link) {
        await File(dest).parent.create(recursive: true);
        await Link(dest).create(entity.targetSync());
      }
    }
    return;
  }
  await File(destination).parent.create(recursive: true);
  if (type == FileSystemEntityType.link) {
    await Link(destination).create(Link(source).targetSync());
    return;
  }
  await File(source).copy(destination);
}

/// 剥离归档条目前 N 层目录，返回归档内相对路径；层级不足时返回空串。
String _stripEntryPath(String raw, int strip) {
  var p = raw.replaceAll('\\', '/');
  while (p.startsWith('./')) {
    p = p.substring(2);
  }
  while (p.startsWith('/')) {
    p = p.substring(1);
  }
  if (p.isEmpty || p == '.') return '';
  final parts = p.split('/').where((s) => s.isNotEmpty).toList();
  if (parts.length <= strip) return '';
  return parts.skip(strip).join('/');
}

/// 为已存在的路径生成 `name (2).ext` 形式的唯一兄弟路径。
String _siblingRenamePath(String path) {
  final dir = path_util.dirname(path);
  final name = path_util.basename(path);
  final dot = name.lastIndexOf('.');
  final stem = dot > 0 ? name.substring(0, dot) : name;
  final ext = dot > 0 ? name.substring(dot) : '';
  for (var i = 2; i < 10000; i++) {
    final candidate = path_util.join(dir, '$stem ($i)$ext');
    if (FileSystemEntity.typeSync(candidate, followLinks: false) ==
        FileSystemEntityType.notFound) {
      return candidate;
    }
  }
  return path_util.join(dir, '$stem (renamed)$ext');
}

Future<void> _renameEntityOnDisk(String from, String to) async {
  final type = FileSystemEntity.typeSync(from, followLinks: false);
  if (type == FileSystemEntityType.directory) {
    await Directory(from).rename(to);
  } else if (type == FileSystemEntityType.link) {
    await Link(from).rename(to);
  } else {
    try {
      await File(from).rename(to);
    } catch (_) {
      await File(from).copy(to);
      await File(from).delete();
    }
  }
}

/// renameExisting：解压前把目标中与归档同名的条目改名，保留旧文件。
Future<void> _renameExistingTargets(
  List<ArchiveEntry> entries,
  String targetDir,
  int strip,
) async {
  final rels = <String>{};
  for (final entry in entries) {
    if (path_util.isAbsolute(entry.path)) continue;
    final rel = _stripEntryPath(entry.path, strip);
    if (rel.isEmpty) continue;
    if (rel.split('/').contains('..')) continue;
    rels.add(rel);
  }
  // 只改叶子冲突项；父目录整体改名会把旧文件移到意料之外的目录。
  final leaves = rels
      .where((rel) =>
          !rels.any((other) => other != rel && other.startsWith('$rel/')))
      .toList();
  final sorted = leaves..sort((a, b) => a.length.compareTo(b.length));
  for (final rel in sorted) {
    final target = path_util.join(targetDir, rel);
    if (FileSystemEntity.typeSync(target, followLinks: false) ==
        FileSystemEntityType.notFound) {
      continue;
    }
    await _renameEntityOnDisk(target, _siblingRenamePath(target));
  }
}

/// renameExtracted：把暂存目录中的条目合并到目标目录，同名解出项改名。
Future<void> _mergeExtractedWithRename(
  String stageDir,
  String targetDir,
) async {
  await Directory(targetDir).create(recursive: true);
  final entities = <FileSystemEntity>[];
  await for (final entity
      in Directory(stageDir).list(recursive: true, followLinks: false)) {
    entities.add(entity);
  }
  entities.sort((a, b) => b.path.length.compareTo(a.path.length));
  for (final entity in entities) {
    final rel = path_util.relative(entity.path, from: stageDir);
    final dest = path_util.join(targetDir, rel);
    if (FileSystemEntity.typeSync(dest, followLinks: false) !=
        FileSystemEntityType.notFound) {
      await _renameEntityOnDisk(entity.path, _siblingRenamePath(dest));
    }
  }
  for (final entity in Directory(stageDir).listSync()) {
    final dest = path_util.join(targetDir, path_util.basename(entity.path));
    await _renameEntityOnDisk(entity.path, dest);
  }
}

/// Windows 原生进程挂起/恢复。
///
/// 7-Zip 没有暂停参数，因此通过 ntdll 的进程级 API 挂起它的全部线程。
/// 这与直接调整任务状态不同：一旦成功，7-Zip 不再占用 CPU 或继续写入。
class _WindowsProcessControl {
  static const int _processSuspendResume = 0x0800;

  static final DynamicLibrary _kernel32 = DynamicLibrary.open('kernel32.dll');
  static final DynamicLibrary _ntdll = DynamicLibrary.open('ntdll.dll');

  static final _OpenProcessDart _openProcess =
      _kernel32.lookupFunction<_OpenProcessNative, _OpenProcessDart>(
    'OpenProcess',
  );
  static final _CloseHandleDart _closeHandle =
      _kernel32.lookupFunction<_CloseHandleNative, _CloseHandleDart>(
    'CloseHandle',
  );
  static final _ProcessOperationDart _suspend =
      _ntdll.lookupFunction<_ProcessOperationNative, _ProcessOperationDart>(
    'NtSuspendProcess',
  );
  static final _ProcessOperationDart _resume =
      _ntdll.lookupFunction<_ProcessOperationNative, _ProcessOperationDart>(
    'NtResumeProcess',
  );

  static bool setPaused(int pid, bool paused) {
    final handle = _openProcess(_processSuspendResume, 0, pid);
    if (handle.address == 0) return false;
    try {
      return (paused ? _suspend(handle) : _resume(handle)) == 0;
    } finally {
      _closeHandle(handle);
    }
  }
}

extension _ProcessArchiveEditing on ProcessArchiveEngine {
  Future<ArchiveResult> _replaceSingleStreamPayload(
    ArchiveEditRequest request,
    String ext,
  ) async {
    if (request.addPaths.length != 1 ||
        request.deleteEntries.isNotEmpty ||
        request.renames.isNotEmpty) {
      return ArchiveResult(
        success: false,
        message: '.$ext 是单流压缩，只包含一个负载；只能替换该负载，'
            '不能添加、删除或重命名多个内部条目。'
            '如需多文件请使用 TAR.GZ 或 7z。',
      );
    }
    if (request.encryptContent || request.encryptNames) {
      return const ArchiveResult(
        success: false,
        message: '单流压缩不支持归档加密',
      );
    }
    Directory? temp;
    try {
      temp = await Directory.systemTemp.createTemp('a7_single_stream_');
      final working = '${temp.path}/payload.$ext';
      final format = switch (ext) {
        'gz' || 'gzip' => 'gzip',
        'bz2' => 'bzip2',
        'zst' || 'zstd' => 'zstd',
        _ => ext,
      };
      final created = await create(
        inputs: [request.addPaths.single],
        outputPath: working,
        format: format,
      );
      if (!created.success) return created;
      final verified = await test(working);
      if (!verified.success) {
        return ArchiveResult(
          success: false,
          message: '替换单流负载后校验失败：${verified.message}',
        );
      }
      final destination =
          request.updateOriginal ? request.archivePath : request.outputPath;
      final backup = await ProcessArchiveEngine._replaceArchiveFile(
        source: working,
        destination: destination,
        createBackup: true,
      );
      return ArchiveResult(
        success: true,
        message: '已替换 .$ext 单流负载'
            '${backup == null ? '' : '；原文件备份为 $backup'}',
        editedArchivePath: destination,
      );
    } catch (e) {
      return ArchiveResult(success: false, message: '替换单流负载失败：$e');
    } finally {
      try {
        await temp?.delete(recursive: true);
      } catch (_) {}
    }
  }

  Future<ArchiveResult> _editCompositeTar(
    ArchiveEditRequest request,
    String extension,
  ) async {
    final bsdtar = BundledToolResolver.execute('bsdtar');
    if (bsdtar == null) {
      return const ArchiveResult(
        success: false,
        message: '未检测到 bsdtar，无法安全保留 POSIX 元数据',
      );
    }
    Directory? temp;
    try {
      temp = await Directory.systemTemp.createTemp('a7_tar_edit_');
      final extracted = Directory('${temp.path}/root')..createSync();
      final unpack = await Process.run(
        bsdtar,
        [
          '-xpf',
          request.archivePath,
          '-C',
          extracted.path,
          '--acls',
          '--xattrs',
          '--numeric-owner',
        ],
        environment: BundledToolResolver.processEnvironment(),
      );
      if (unpack.exitCode != 0) {
        return ArchiveResult(
          success: false,
          message: 'TAR 解包失败：${unpack.stderr}',
        );
      }
      final applied = await _applyFilesystemEdits(request, extracted.path);
      if (applied != null) return applied;
      final output = '${temp.path}/edited.$extension';
      final compressionFlag = switch (extension) {
        'tar.gz' => '-czf',
        'tar.bz2' => '-cjf',
        'tar.xz' => '-cJf',
        _ => '--zstd',
      };
      final args = <String>[
        '--format=pax',
        '--acls',
        '--xattrs',
        '--numeric-owner',
        compressionFlag,
        if (compressionFlag == '--zstd') '-f',
        output,
        '-C',
        extracted.path,
        '.',
      ];
      final pack = await Process.run(
        bsdtar,
        args,
        environment: BundledToolResolver.processEnvironment(),
      );
      if (pack.exitCode != 0) {
        return ArchiveResult(
          success: false,
          message: 'TAR 重建失败：${pack.stderr}',
        );
      }
      if (!await File(output).exists()) {
        return ArchiveResult(
          success: false,
          message: 'TAR 重建命令未生成输出文件：${pack.stderr}',
        );
      }
      final verified = await test(output);
      if (!verified.success) {
        return ArchiveResult(
          success: false,
          message: '编辑后的 TAR 校验失败：${verified.message}',
        );
      }
      return await _finishExternalEdit(request, output, 'bsdtar');
    } catch (e) {
      return ArchiveResult(success: false, message: '编辑 TAR 失败：$e');
    } finally {
      try {
        await temp?.delete(recursive: true);
      } catch (_) {}
    }
  }

  Future<ArchiveResult> _editExternalContainer(
    ArchiveEditRequest request,
    String extension,
  ) async {
    if (request.password != null && request.password!.isNotEmpty) {
      return ArchiveResult(
        success: false,
        message: '.$extension 外部编辑后端暂不接受密码参数',
      );
    }
    return switch (extension) {
      'wim' => _editWim(request),
      'iso' => _editIso(request),
      'cab' => _editCab(request),
      'rar' => _editRar(request),
      _ => ArchiveResult(
          success: false,
          message: '没有 .$extension 编辑后端',
        ),
    };
  }

  Future<ArchiveResult> _editCpio(ArchiveEditRequest request) async {
    final bsdtar = BundledToolResolver.execute('bsdtar');
    if (bsdtar == null) {
      return const ArchiveResult(success: false, message: '未检测到 bsdtar');
    }
    Directory? temp;
    try {
      temp = await Directory.systemTemp.createTemp('a7_cpio_edit_');
      final root = Directory('${temp.path}/root')..createSync();
      final unpack = await Process.run(
        bsdtar,
        ['-xpf', request.archivePath, '-C', root.path],
      );
      if (unpack.exitCode != 0) {
        return ArchiveResult(
          success: false,
          message: 'CPIO 解包失败：${unpack.stderr}',
        );
      }
      final applied = await _applyFilesystemEdits(request, root.path);
      if (applied != null) return applied;
      final output = '${temp.path}/edited.cpio';
      final pack = await Process.run(
        bsdtar,
        ['--format=cpio', '-cf', output, '-C', root.path, '.'],
      );
      if (pack.exitCode != 0) {
        return ArchiveResult(
          success: false,
          message: 'CPIO 重建失败：${pack.stderr}',
        );
      }
      return await _finishExternalEdit(request, output, 'bsdtar');
    } finally {
      try {
        await temp?.delete(recursive: true);
      } catch (_) {}
    }
  }

  Future<ArchiveResult> _editDeb(ArchiveEditRequest request) async {
    final dpkg = BundledToolResolver.execute('dpkg-deb');
    if (dpkg == null) {
      return const ArchiveResult(
        success: false,
        message: '未检测到 dpkg-deb；可运行安装脚本获取可选格式工具',
      );
    }
    Directory? temp;
    try {
      temp = await Directory.systemTemp.createTemp('a7_deb_edit_');
      final root = Directory('${temp.path}/root')..createSync();
      final unpack =
          await Process.run(dpkg, ['-R', request.archivePath, root.path]);
      if (unpack.exitCode != 0) {
        return ArchiveResult(
          success: false,
          message: 'DEB 解包失败：${unpack.stderr}',
        );
      }
      final applied = await _applyFilesystemEdits(request, root.path);
      if (applied != null) return applied;
      final output = '${temp.path}/edited.deb';
      final pack = await Process.run(dpkg, ['--build', root.path, output]);
      if (pack.exitCode != 0) {
        return ArchiveResult(
          success: false,
          message: 'DEB 重建失败：${pack.stderr}',
        );
      }
      return await _finishExternalEdit(request, output, 'dpkg-deb');
    } finally {
      try {
        await temp?.delete(recursive: true);
      } catch (_) {}
    }
  }

  Future<ArchiveResult> _editArj(ArchiveEditRequest request) async {
    final arj = BundledToolResolver.execute('arj');
    if (arj == null) {
      return const ArchiveResult(
        success: false,
        message: '未检测到 arj；可运行安装脚本获取可选格式工具',
      );
    }
    Directory? temp;
    try {
      temp = await Directory.systemTemp.createTemp('a7_arj_edit_');
      final root = Directory('${temp.path}/root')..createSync();
      final unpack = await Process.run(
        arj,
        ['x', '-y', request.archivePath, '${root.path}/'],
      );
      if (unpack.exitCode != 0) {
        return ArchiveResult(
          success: false,
          message: 'ARJ 解包失败：${unpack.stderr}',
        );
      }
      final applied = await _applyFilesystemEdits(request, root.path);
      if (applied != null) return applied;
      final output = '${temp.path}/edited.arj';
      final children = await root.list().map((e) => e.path).toList();
      final pack = await Process.run(
        arj,
        ['a', '-r', output, ...children],
      );
      if (pack.exitCode != 0) {
        return ArchiveResult(
          success: false,
          message: 'ARJ 重建失败：${pack.stderr}',
        );
      }
      return await _finishExternalEdit(request, output, 'arj');
    } finally {
      try {
        await temp?.delete(recursive: true);
      } catch (_) {}
    }
  }

  Future<ArchiveResult> _createTar(
    List<String> inputs, {
    required String outputPath,
    required String extension,
    required int level,
    required bool preservePosixMeta,
    required TarNameConflictPolicy tarNameConflict,
    required int? threads,
    required int? memoryLimitMb,
    required String? taskId,
    required int speedLimit,
    ArchiveProgress? onProgress,
  }) async {
    final bsdtar = BundledToolResolver.execute('bsdtar');
    if (bsdtar == null) {
      return const ArchiveResult(
        success: false,
        message: '未检测到 bsdtar，无法创建保留 POSIX 元数据的 TAR',
      );
    }
    final resolved = _resolveTarRootNames(inputs, tarNameConflict);
    if (resolved.error != null) {
      return ArchiveResult(success: false, message: resolved.error!);
    }
    final staging = Directory(
      '${path_util.dirname(outputPath)}/.a7tarstage-${DateTime.now().microsecondsSinceEpoch}',
    );
    var stagingCreated = false;
    final stagedInputs = <String>[];
    try {
      for (var i = 0; i < inputs.length; i++) {
        final abs = path_util.absolute(inputs[i]);
        if (resolved.names[i] == path_util.basename(abs)) {
          stagedInputs.add(abs);
        } else {
          if (!stagingCreated) {
            await staging.create(recursive: true);
            stagingCreated = true;
          }
          final staged = path_util.join(staging.path, resolved.names[i]);
          await _copyEntryForRename(abs, staged);
          stagedInputs.add(staged);
        }
      }
    } catch (e) {
      if (stagingCreated) {
        try {
          await staging.delete(recursive: true);
        } catch (_) {}
      }
      return ArchiveResult(success: false, message: '准备自动改名失败：$e');
    }

    final plan = CompressionMemoryPlan.calculate(
      snapshot: HostMemorySnapshot.detect(),
      processorCount: Platform.numberOfProcessors,
      requestedLimitMb: memoryLimitMb,
      automatic: memoryLimitMb == null,
      requestedThreads: threads,
    );
    if (!plan.canStart) {
      return ArchiveResult(
        success: false,
        message:
            '可用内存不足（${CompressionMemoryPlan.formatBytes(plan.snapshot.availableBytes)}），'
            '已停止创建 TAR 以避免系统内存耗尽',
      );
    }

    final target = File(outputPath);
    await target.parent.create(recursive: true);
    final tempPath = _temporaryCreatePath(outputPath);
    final codecOption = switch (extension) {
      'tar.gz' => 'gzip:compression-level=${level.clamp(1, 9)}',
      'tar.bz2' => 'bzip2:compression-level=${level.clamp(1, 9)}',
      'tar.xz' => 'xz:compression-level=${level.clamp(1, 9)}',
      'tar.zst' => 'zstd:compression-level=${level.clamp(1, 9)}',
      _ => null,
    };
    final args = <String>[
      '--format=pax',
      if (preservePosixMeta) ...['--acls', '--xattrs'],
      '--numeric-owner',
      if (codecOption != null) ...['--options', codecOption],
      if (extension == 'tar.gz') '-czf',
      if (extension == 'tar.bz2') '-cjf',
      if (extension == 'tar.xz') '-cJf',
      if (extension == 'tar.zst') ...['--zstd', '-cf'],
      if (extension == 'tar') '-cf',
      tempPath,
      '-v',
    ];
    for (final input in stagedInputs) {
      final abs = path_util.absolute(input);
      args.addAll(['-C', path_util.dirname(abs), path_util.basename(abs)]);
    }

    final env = BundledToolResolver.processEnvironment();
    if (extension == 'tar.zst') {
      env['ZSTD_NBTHREADS'] = '${plan.threads}';
    } else if (extension == 'tar.xz') {
      env['XZ_OPT'] = '-T${plan.threads}';
    }

    final totalBytes = await ProcessArchiveEngine._estimateTotalBytes(inputs);
    try {
      final pack = await _run(
        args,
        executablePath: bsdtar,
        environment: env,
        totalBytes: totalBytes,
        phase: '正在创建 TAR',
        taskId: taskId,
        speedLimit: speedLimit,
        searchDirs: inputs
            .map((e) => path_util.dirname(path_util.absolute(e)))
            .toList(),
        onProgress: onProgress,
        failureLabel: 'bsdtar',
      );
      if (!pack.success || !await File(tempPath).exists()) {
        return ArchiveResult(
          success: false,
          message: pack.success ? 'bsdtar 未生成输出文件' : 'TAR 创建失败：${pack.message}',
          exitCode: pack.exitCode,
          output: pack.output,
          elapsed: pack.elapsed,
        );
      }
      await _commitCreatedArchive(tempPath, outputPath);
      return pack;
    } finally {
      await _deleteFileQuietly(tempPath);
      if (stagingCreated) {
        try {
          await staging.delete(recursive: true);
        } catch (_) {}
      }
    }
  }

  Future<ArchiveResult> _createWim(
    List<String> inputs, {
    required String outputPath,
    required int level,
    required bool preservePosixMeta,
    required int? threads,
    required int? memoryLimitMb,
    required String? taskId,
    required int speedLimit,
    ArchiveProgress? onProgress,
  }) async {
    final wimlib = BundledToolResolver.execute('wimlib-imagex');
    if (wimlib == null) {
      return const ArchiveResult(
        success: false,
        message: '未检测到 wimlib-imagex，无法创建 WIM',
      );
    }
    final inputError = _validateCreateRoots(inputs);
    if (inputError != null) {
      return ArchiveResult(success: false, message: inputError);
    }
    final plan = CompressionMemoryPlan.calculate(
      snapshot: HostMemorySnapshot.detect(),
      processorCount: Platform.numberOfProcessors,
      requestedLimitMb: memoryLimitMb,
      automatic: memoryLimitMb == null,
      requestedThreads: threads,
    );
    if (!plan.canStart) {
      return ArchiveResult(
        success: false,
        message:
            '可用内存不足（${CompressionMemoryPlan.formatBytes(plan.snapshot.availableBytes)}），'
            '已停止创建 WIM 以避免系统内存耗尽',
      );
    }

    final target = File(outputPath);
    await target.parent.create(recursive: true);
    final tempPath = _temporaryCreatePath(outputPath);
    Directory? staging;
    try {
      // 始终以所选条目的顶层名称建立 WIM 根，行为与 7z/TAR 一致。
      // 若直接把目录交给 wimlib，目录名会丢失，只保留目录内容。
      staging = await Directory.systemTemp.createTemp('a7_wim_stage_');
      for (final input in inputs) {
        final base = path_util.basename(input);
        await _copyTree(
          input,
          '${staging.path}${Platform.pathSeparator}$base',
        );
      }

      final compression = level <= 2 ? 'XPRESS' : (level <= 6 ? 'LZX' : 'LZMS');
      final args = <String>[
        'capture',
        staging.path,
        tempPath,
        'ARCHIVE7',
        '--check',
        '--threads=${plan.threads}',
        '--compress=$compression',
        if (compression == 'LZMS') '--solid',
        if (preservePosixMeta && !Platform.isWindows) '--unix-data',
        '--verbose',
      ];
      final totalBytes = await ProcessArchiveEngine._estimateTotalBytes(inputs);
      final cap = await _run(
        args,
        executablePath: wimlib,
        environment:
            BundledToolResolver.processEnvironment(tool: 'wimlib-imagex'),
        totalBytes: totalBytes,
        phase: '正在创建 WIM',
        taskId: taskId,
        speedLimit: speedLimit,
        searchDirs: inputs
            .map((e) => path_util.dirname(path_util.absolute(e)))
            .toList(),
        onProgress: onProgress,
        failureLabel: 'wimlib-imagex',
      );
      if (!cap.success || !await File(tempPath).exists()) {
        return ArchiveResult(
          success: false,
          message:
              cap.success ? 'wimlib-imagex 未生成输出文件' : 'WIM 创建失败：${cap.message}',
          exitCode: cap.exitCode,
          output: cap.output,
          elapsed: cap.elapsed,
        );
      }
      await _commitCreatedArchive(tempPath, outputPath);
      return cap;
    } finally {
      if (staging != null) {
        try {
          await staging.delete(recursive: true);
        } catch (_) {}
      }
      await _deleteFileQuietly(tempPath);
    }
  }

  static String _temporaryCreatePath(String outputPath) {
    final token = DateTime.now().microsecondsSinceEpoch;
    return '$outputPath.a7tmp-$token';
  }

  static Future<void> _deleteFileQuietly(String path) async {
    try {
      final file = File(path);
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  static Future<void> _commitCreatedArchive(
    String tempPath,
    String outputPath,
  ) async {
    final target = File(outputPath);
    if (!await target.exists()) {
      await File(tempPath).rename(outputPath);
      return;
    }
    if (!Platform.isWindows) {
      // POSIX rename 对同目录文件是原子的，旧归档会在新归档就绪后一次替换。
      await File(tempPath).rename(outputPath);
      return;
    }
    final backup = '$outputPath.a7old-${DateTime.now().microsecondsSinceEpoch}';
    await target.rename(backup);
    try {
      await File(tempPath).rename(outputPath);
      await _deleteFileQuietly(backup);
    } catch (_) {
      if (await target.exists()) await target.delete();
      if (await File(backup).exists()) await File(backup).rename(outputPath);
      rethrow;
    }
  }

  static Future<void> _copyTree(String source, String destination) async {
    final type = FileSystemEntity.typeSync(source, followLinks: false);
    switch (type) {
      case FileSystemEntityType.file:
        await File(source).copy(destination);
      case FileSystemEntityType.link:
        await Link(destination).create(await Link(source).target());
      case FileSystemEntityType.directory:
        final target = Directory(destination);
        await target.create(recursive: true);
        await for (final entity in Directory(source).list(followLinks: false)) {
          final child = path_util.basename(entity.path);
          await _copyTree(
            entity.path,
            '$destination${Platform.pathSeparator}$child',
          );
        }
      default:
        throw FileSystemException('不支持的输入类型', source);
    }
  }

  Future<List<ArchiveEntry>> _listTarCompound(String archivePath) async {
    final bsdtar = BundledToolResolver.execute('bsdtar');
    if (bsdtar == null) {
      throw const ArchiveBackendException('未检测到 bsdtar，无法读取复合 TAR');
    }
    // 强制 C.UTF-8 locale：英文列格式（解析稳定）+ 保留 UTF-8 文件名——
    // 纯 C locale 会把非 ASCII 路径转义并拒绝提取（真机验证）；
    // zh_CN 下日期列格式随 locale 变化导致解析错位。
    final result = await _run(
      ['-tvf', archivePath, '--numeric-owner'],
      executablePath: bsdtar,
      environment: {
        ...BundledToolResolver.processEnvironment(),
        'LC_ALL': 'C.UTF-8',
      },
      failureLabel: 'bsdtar',
    );
    final entries = _parseTarTvfLines(result.output);
    if (!result.success) {
      // 截断/损坏的流式归档往往已列出大部分条目：清单走「部分可读」
      // 降级（带条目抛出），解压等严格路径仍按整体失败处理。
      if (entries.isNotEmpty) {
        throw ArchivePartialListException(result.message, entries);
      }
      throw ArchiveBackendException(result.message);
    }
    return entries;
  }

  /// 解析 bsdtar -tvf 的长清单输出（locale 已锁 C.UTF-8 的英文列格式）。
  ///
  /// 输出可能混有 stderr 行（如 `bsdtar: Truncated input file ...`），
  /// 权限串恒为 10 字符（`-rw-r--r--` / `drwxr-xr-x` / `lrwxrwxrwx`），
  /// 以此过滤非清单行，避免截断报错被解析成垃圾条目。
  List<ArchiveEntry> _parseTarTvfLines(List<String> output) {
    final entries = <ArchiveEntry>[];
    for (final raw in output) {
      final line = raw.trimRight();
      if (line.isEmpty) continue;
      final parts = line.trim().split(RegExp(r'\s+'));
      if (parts.length < 9) continue;
      final mode = parts.first;
      if (mode.length != 10) continue;
      final size = int.tryParse(parts[4]) ?? 0;
      var entryPath = parts.skip(8).join(' ');
      final linkMarker = entryPath.indexOf(' -> ');
      if (linkMarker >= 0) entryPath = entryPath.substring(0, linkMarker);
      final isDirectory = mode.startsWith('d') || entryPath.endsWith('/');
      if (entryPath.endsWith('/')) {
        entryPath = entryPath.substring(0, entryPath.length - 1);
      }
      if (entryPath.isEmpty) continue;
      entries.add(
        ArchiveEntry(
          path: entryPath,
          name: entryPath.split(RegExp(r'[/\\]')).last,
          size: isDirectory ? 0 : size,
          packedSize: isDirectory ? 0 : size,
          attributes: isDirectory ? 1 : 0,
          isDirectory: isDirectory,
        ),
      );
    }
    return entries;
  }

  Future<ArchiveResult> _extractTarCompound({
    required String archivePath,
    required String targetDir,
    required bool keepStructure,
    required OverwritePolicy overwrite,
    required int stripComponents,
    required String? taskId,
    required int speedLimit,
    ArchiveProgress? onProgress,
  }) async {
    final bsdtar = BundledToolResolver.execute('bsdtar');
    if (bsdtar == null) {
      return const ArchiveResult(
        success: false,
        message: '未检测到 bsdtar，无法解压复合 TAR',
      );
    }
    if (!keepStructure) {
      return const ArchiveResult(
        success: false,
        message: '复合 TAR 当前不支持“忽略目录结构”解压；请保留目录结构',
      );
    }
    final strip = stripComponents.clamp(0, 64);
    await Directory(targetDir).create(recursive: true);
    final entries = await _listTarCompound(archivePath);
    final totalBytes = entries
        .where((entry) => !entry.isDirectory)
        .fold<int>(0, (sum, entry) => sum + entry.size);

    // 解出的文件自动改名：先解到目标目录下的暂存目录，再把冲突项改名后合并。
    if (overwrite == OverwritePolicy.renameExtracted) {
      final stage = Directory(
        '$targetDir/.a7tarstage-${DateTime.now().microsecondsSinceEpoch}',
      );
      await stage.create(recursive: true);
      try {
        final result = await _run(
          [
            '-xf',
            archivePath,
            '-C',
            stage.path,
            '-v',
            '-p',
            if (strip > 0) '--strip-components=$strip',
          ],
          executablePath: bsdtar,
          environment: BundledToolResolver.processEnvironment(),
          totalBytes: totalBytes,
          phase: '正在解压 TAR',
          taskId: taskId,
          speedLimit: speedLimit,
          searchDirs: [stage.path],
          onProgress: onProgress,
          failureLabel: 'bsdtar',
        );
        if (!result.success) return result;
        await _mergeExtractedWithRename(stage.path, targetDir);
        return result;
      } finally {
        try {
          await stage.delete(recursive: true);
        } catch (_) {}
      }
    }

    // 磁盘旧文件自动改名：先把冲突条目改名，再按覆盖语义解压。
    if (overwrite == OverwritePolicy.renameExisting) {
      await _renameExistingTargets(entries, targetDir, strip);
    }

    return _run(
      [
        '-xf',
        archivePath,
        '-C',
        targetDir,
        '-v',
        '-p',
        if (strip > 0) '--strip-components=$strip',
        if (overwrite == OverwritePolicy.skip) '-k',
      ],
      executablePath: bsdtar,
      environment: BundledToolResolver.processEnvironment(),
      totalBytes: totalBytes,
      phase: '正在解压 TAR',
      taskId: taskId,
      speedLimit: speedLimit,
      searchDirs: [targetDir],
      onProgress: onProgress,
      failureLabel: 'bsdtar',
    );
  }

  Future<List<int>> _readTarCompoundEntry(
    String archivePath,
    String entryPath, {
    required int maxBytes,
  }) async {
    final bsdtar = BundledToolResolver.execute('bsdtar');
    if (bsdtar == null || maxBytes <= 0) return const [];
    final proc = await Process.start(
      bsdtar,
      ['-xOf', archivePath, entryPath],
      environment: BundledToolResolver.processEnvironment(),
    );
    await ProcessArchiveEngine._closeStdin(proc);
    final bytes = <int>[];
    final done = Completer<void>();
    proc.stdout.listen(
      (chunk) {
        final left = maxBytes - bytes.length;
        if (left > 0) bytes.addAll(chunk.take(left));
        if (bytes.length >= maxBytes && !done.isCompleted) {
          proc.kill(ProcessSignal.sigterm);
          done.complete();
        }
      },
      onDone: () {
        if (!done.isCompleted) done.complete();
      },
      onError: (_) {
        if (!done.isCompleted) done.complete();
      },
    );
    unawaited(proc.stderr.drain<void>());
    await done.future.timeout(const Duration(seconds: 20), onTimeout: () {
      proc.kill(ProcessSignal.sigterm);
    });
    return bytes;
  }

  Future<bool> _extractTarCompoundEntryToFile(
    String archivePath,
    String entryPath,
    String outputPath,
  ) async {
    final bsdtar = BundledToolResolver.execute('bsdtar');
    if (bsdtar == null || entryPath.isEmpty || outputPath.isEmpty) return false;
    final target = File(outputPath);
    await target.parent.create(recursive: true);
    final sink = target.openWrite();
    Process? proc;
    try {
      proc = await Process.start(
        bsdtar,
        ['-xOf', archivePath, entryPath],
        environment: {
          ...BundledToolResolver.processEnvironment(),
          'LC_ALL': 'C.UTF-8',
        },
      );
      await ProcessArchiveEngine._closeStdin(proc);
      await proc.stdout.pipe(sink);
      final code = await proc.exitCode;
      if (code != 0) {
        throw ArchiveBackendException('bsdtar 提取成员失败（退出码 $code）');
      }
      return await target.exists() && await target.length() > 0;
    } catch (_) {
      try {
        await sink.close();
      } catch (_) {}
      try {
        if (await target.exists()) await target.delete();
      } catch (_) {}
      rethrow;
    } finally {
      try {
        await sink.close();
      } catch (_) {}
      proc?.kill();
    }
  }

  Future<ArchiveResult> _editWim(ArchiveEditRequest request) async {
    final tool = BundledToolResolver.execute('wimlib-imagex');
    if (tool == null) {
      return const ArchiveResult(
        success: false,
        message: '未检测到 wimlib-imagex',
      );
    }
    Directory? temp;
    try {
      temp = await Directory.systemTemp.createTemp('a7_wim_edit_');
      final working = '${temp.path}/work.wim';
      await File(request.archivePath).copy(working);
      final commands = <String>[];
      for (final entry in request.deleteEntries) {
        commands.add('delete \\${_windowsPath(entry)}');
      }
      for (final rename in request.renames.entries) {
        commands.add(
          'rename \\${_windowsPath(rename.key)} '
          '\\${_windowsPath(rename.value)}',
        );
      }
      for (final add in request.addPaths) {
        final type = FileSystemEntity.typeSync(add, followLinks: false);
        final name = path_util.basename(add);
        commands.add(
          'add "$add" "\\${_windowsPath(name)}"'
          '${type == FileSystemEntityType.directory ? ' --recursive' : ''}',
        );
      }
      final proc = await Process.start(
        tool,
        [
          'update',
          working,
          '${request.imageIndex ?? 1}',
          '--check',
        ],
        environment:
            BundledToolResolver.processEnvironment(tool: 'wimlib-imagex'),
      );
      proc.stdin.writeln(commands.join('\n'));
      await proc.stdin.close();
      final stdout = await utf8.decodeStream(proc.stdout);
      final stderr = await utf8.decodeStream(proc.stderr);
      final code = await proc.exitCode;
      if (code != 0) {
        return ArchiveResult(
          success: false,
          message: 'WIM 更新失败：${stderr.isEmpty ? stdout : stderr}',
        );
      }
      if (!await File(working).exists()) {
        return ArchiveResult(
          success: false,
          message: 'WIM 更新命令结束后工作文件消失：$stderr',
        );
      }
      final verify = await Process.run(
        tool,
        ['verify', working],
        environment:
            BundledToolResolver.processEnvironment(tool: 'wimlib-imagex'),
      );
      if (verify.exitCode != 0) {
        return ArchiveResult(
          success: false,
          message: 'WIM 校验失败：${verify.stderr}',
        );
      }
      return await _finishExternalEdit(request, working, 'wimlib-imagex');
    } catch (e) {
      return ArchiveResult(success: false, message: 'WIM 编辑失败：$e');
    } finally {
      try {
        await temp?.delete(recursive: true);
      } catch (_) {}
    }
  }

  Future<ArchiveResult> _editIso(ArchiveEditRequest request) async {
    final tool = BundledToolResolver.execute('xorriso');
    if (tool == null) {
      return const ArchiveResult(
        success: false,
        message: '未检测到 xorriso',
      );
    }
    Directory? temp;
    try {
      temp = await Directory.systemTemp.createTemp('a7_iso_edit_');
      final output = '${temp.path}/edited.iso';
      final args = <String>[
        '-indev',
        _externalToolPath(request.archivePath),
        '-outdev',
        _externalToolPath(output),
        '-boot_image',
        'any',
        'keep',
      ];
      // isohybrid 系统区（MBR/GPT）不会被 `keep` 自动保留：
      // 检测源镜像系统区，存在时显式导入前 32KB 并按 isohybrid
      // 惯例重建分区表，否则编辑后的混合启动盘将失去 USB 引导能力。
      final areaReport = await Process.run(
        tool,
        [
          '-indev',
          _externalToolPath(request.archivePath),
          '-report_system_area',
          'cmd',
        ],
        environment: BundledToolResolver.processEnvironment(tool: 'xorriso'),
      );
      final areaCmd = '${areaReport.stdout}';
      if (areaCmd.contains('system_area=') &&
          !request.archivePath.contains("'")) {
        final partType = RegExp(r'iso_mbr_part_type=(0x[0-9a-fA-F]+)')
                .firstMatch(areaCmd)
                ?.group(1) ??
            '0x17';
        args.addAll([
          '-boot_image',
          'any',
          // 该参数值内部含大量单引号（7-Zip 脚本语法），用双引号更易读。
          // ignore: prefer_single_quotes
          "system_area=--interval:imported_iso:0s-15s:zero_mbrpt:"
              "'${_externalToolPath(request.archivePath)}'",
          '-boot_image',
          'any',
          'partition_table=on',
          '-boot_image',
          'any',
          'part_like_isohybrid=on',
          '-boot_image',
          'any',
          'iso_mbr_part_type=$partType',
        ]);
      }
      for (final entry in request.deleteEntries) {
        args.addAll([
          '-rm',
          '/${entry.replaceFirst(RegExp(r'^/+'), '')}',
          '--',
        ]);
      }
      for (final rename in request.renames.entries) {
        args.addAll([
          '-mv',
          '/${rename.key.replaceFirst(RegExp(r'^/+'), '')}',
          '/${rename.value.replaceFirst(RegExp(r'^/+'), '')}',
          '--',
        ]);
      }
      for (final add in request.addPaths) {
        args.addAll([
          '-map',
          _externalToolPath(add),
          '/${path_util.basename(add)}',
          '--',
        ]);
      }
      args.addAll(['-commit', '-end']);
      final result = await Process.run(
        tool,
        args,
        environment: BundledToolResolver.processEnvironment(tool: 'xorriso'),
      );
      if (result.exitCode != 0 || !await File(output).exists()) {
        return ArchiveResult(
          success: false,
          message: 'ISO 更新失败：${result.stderr}',
        );
      }
      return await _finishExternalEdit(request, output, 'xorriso');
    } catch (e) {
      return ArchiveResult(success: false, message: 'ISO 编辑失败：$e');
    } finally {
      try {
        await temp?.delete(recursive: true);
      } catch (_) {}
    }
  }

  Future<ArchiveResult> _editCab(ArchiveEditRequest request) async {
    final tool = BundledToolResolver.execute('gcab');
    if (tool == null) {
      return const ArchiveResult(success: false, message: '未检测到 gcab');
    }
    Directory? temp;
    try {
      temp = await Directory.systemTemp.createTemp('a7_cab_edit_');
      final root = Directory('${temp.path}/root')..createSync();
      final unpacked = await extract(
        archivePath: request.archivePath,
        outputDir: root.path,
        createSubFolder: false,
        overwrite: OverwritePolicy.overwriteAll,
      );
      if (!unpacked.success) return unpacked;
      final applied = await _applyFilesystemEdits(request, root.path);
      if (applied != null) return applied;
      final files = <String>[];
      await for (final entity
          in root.list(recursive: true, followLinks: false)) {
        if (entity is File || entity is Link) {
          files.add(path_util.relative(entity.path, from: root.path));
        }
      }
      final output = '${temp.path}/edited.cab';
      final result = await Process.run(
        tool,
        ['-c', '-z', output, ...files],
        workingDirectory: root.path,
        environment: BundledToolResolver.processEnvironment(tool: 'gcab'),
      );
      if (result.exitCode != 0) {
        return ArchiveResult(
          success: false,
          message: 'CAB 重建失败：${result.stderr}',
        );
      }
      if (!await File(output).exists()) {
        return ArchiveResult(
          success: false,
          message: 'CAB 重建命令未生成输出文件：${result.stderr}',
        );
      }
      return await _finishExternalEdit(request, output, 'gcab');
    } catch (e) {
      return ArchiveResult(success: false, message: 'CAB 编辑失败：$e');
    } finally {
      try {
        await temp?.delete(recursive: true);
      } catch (_) {}
    }
  }

  Future<ArchiveResult> _editRar(ArchiveEditRequest request) async {
    final tool = BundledToolResolver.execute('rar');
    if (tool == null) {
      return const ArchiveResult(
        success: false,
        message: '未检测到 RARLAB rar；7-Zip 无法创建或修改 RAR',
      );
    }
    Directory? temp;
    try {
      temp = await Directory.systemTemp.createTemp('a7_rar_edit_');
      final root = Directory('${temp.path}/root')..createSync();
      final extract = await Process.run(
        tool,
        ['x', '-o+', '-idq', request.archivePath, '${root.path}/'],
      );
      if (extract.exitCode != 0) {
        return ArchiveResult(
          success: false,
          message: 'RAR 解包失败：${extract.stderr}',
        );
      }
      final applied = await _applyFilesystemEdits(request, root.path);
      if (applied != null) return applied;
      final output = '${temp.path}/edited.rar';
      final children = await root.list().map((e) => e.path).toList();
      final result = await Process.run(
        tool,
        ['a', '-idq', '-r', output, ...children],
      );
      if (result.exitCode != 0) {
        return ArchiveResult(
          success: false,
          message: 'RAR 重建失败：${result.stderr}',
        );
      }
      return await _finishExternalEdit(request, output, 'rar');
    } catch (e) {
      return ArchiveResult(success: false, message: 'RAR 编辑失败：$e');
    } finally {
      try {
        await temp?.delete(recursive: true);
      } catch (_) {}
    }
  }

  Future<ArchiveResult?> _applyFilesystemEdits(
    ArchiveEditRequest request,
    String root,
  ) async {
    final deletions = <String>[];
    final renames = <({String source, String target})>[];
    // Validate the complete edit before touching anything. A bad rename target
    // must not leave a valid delete from the same request partially applied.
    try {
      for (final entry in request.deleteEntries) {
        deletions.add(ProcessArchiveEngine.resolveStagingPath(root, entry));
      }
      for (final rename in request.renames.entries) {
        renames.add((
          source: ProcessArchiveEngine.resolveStagingPath(root, rename.key),
          target: ProcessArchiveEngine.resolveStagingPath(root, rename.value),
        ));
      }
    } on FileSystemException catch (e) {
      return ArchiveResult(
        success: false,
        message: e.message,
        exitCode: 2,
      );
    }

    for (final path in deletions) {
      final type = FileSystemEntity.typeSync(path, followLinks: false);
      if (type == FileSystemEntityType.file ||
          type == FileSystemEntityType.link) {
        await File(path).delete();
      } else if (type == FileSystemEntityType.directory) {
        await Directory(path).delete(recursive: true);
      }
    }
    for (final rename in renames) {
      await File(rename.target).parent.create(recursive: true);
      final type = FileSystemEntity.typeSync(rename.source, followLinks: false);
      if (type == FileSystemEntityType.file ||
          type == FileSystemEntityType.link) {
        await File(rename.source).rename(rename.target);
      } else if (type == FileSystemEntityType.directory) {
        await Directory(rename.source).rename(rename.target);
      }
    }
    for (final add in request.addPaths) {
      try {
        await FileOperations.copy(add, root);
      } catch (e) {
        return ArchiveResult(success: false, message: '添加条目失败：$e');
      }
    }
    return null;
  }

  Future<ArchiveResult> _finishExternalEdit(
    ArchiveEditRequest request,
    String edited,
    String backend,
  ) async {
    final verified = await test(edited);
    if (!verified.success) {
      return ArchiveResult(
        success: false,
        message: '$backend 已生成候选归档，但最终校验失败：${verified.message}',
      );
    }
    final destination =
        request.updateOriginal ? request.archivePath : request.outputPath;
    if (destination.isEmpty) {
      return const ArchiveResult(
        success: false,
        message: '编辑副本输出路径为空，未保存',
      );
    }
    final backup = await ProcessArchiveEngine._replaceArchiveFile(
      source: edited,
      destination: destination,
      createBackup: true,
    );
    return ArchiveResult(
      success: true,
      message: '已通过 $backend 保存归档编辑'
          '${backup == null ? '' : '；原文件备份为 $backup'}',
      editedArchivePath: destination,
    );
  }

  static String _windowsPath(String path) =>
      path.replaceAll('/', '\\').replaceFirst(RegExp(r'^\\+'), '');
}

/// 单个 7-Zip 子进程的控制器。
///
/// 限速不使用伪造的进度，而是按照百分比规律地挂起/恢复真实进程：
/// 100% 全速，50% 约有一半时间处于挂起状态，0% 保持暂停。
class _ActiveProcessControl {
  _ActiveProcessControl({
    required this.process,
    required int initialSpeedLimit,
    required this.controlSupported,
  }) : speedLimit = initialSpeedLimit.clamp(0, 100).toInt();

  final Process process;
  final bool controlSupported;

  int speedLimit;
  late final SpeedGovernor governor = SpeedGovernor(initialLimit: speedLimit);
  bool userPaused = false;
  bool throttlePaused = false;
  bool osPaused = false;
  bool disposed = false;

  bool get suspended => osPaused;

  Future<bool> start() async {
    _ProcessThrottleCoordinator.register(this);
    return _ProcessThrottleCoordinator.refresh();
  }

  Future<bool> pause() async {
    userPaused = true;
    throttlePaused = true;
    final ok = await _syncProcessState();
    await _ProcessThrottleCoordinator.refresh();
    if (!ok) userPaused = false;
    return ok;
  }

  Future<bool> resume() async {
    if (disposed) return false;
    userPaused = false;
    _ProcessThrottleCoordinator.register(this);
    return _ProcessThrottleCoordinator.refresh();
  }

  Future<bool> updateSpeedLimit(int value) async {
    if (disposed) return false;
    speedLimit = value.clamp(0, 100).toInt();
    governor.setLimit(speedLimit);
    return _ProcessThrottleCoordinator.refresh();
  }

  Future<bool> cancel() async {
    if (disposed) return false;
    userPaused = false;
    throttlePaused = false;
    disposed = true;
    _ProcessThrottleCoordinator.unregister(this);
    if (osPaused) {
      _setOsPaused(false);
      osPaused = false;
    }
    try {
      return process.kill(ProcessSignal.sigterm);
    } catch (_) {
      return false;
    }
  }

  void dispose() {
    disposed = true;
    _ProcessThrottleCoordinator.unregister(this);
  }

  void recordFeedback(int bytes, DateTime at) => governor.observe(bytes, at);

  Future<bool> setThrottlePaused(bool value) {
    throttlePaused = value;
    return _syncProcessState();
  }

  Future<bool> _syncProcessState() async {
    if (!controlSupported || disposed) return false;
    final shouldPause = userPaused || throttlePaused;
    if (shouldPause == osPaused) return true;

    final ok = _setOsPaused(shouldPause);
    if (ok) osPaused = shouldPause;
    return ok;
  }

  bool _setOsPaused(bool paused) {
    try {
      if (Platform.isWindows) {
        return _WindowsProcessControl.setPaused(process.pid, paused);
      }
      if (Platform.isLinux || Platform.isMacOS) {
        return process.kill(
          paused ? ProcessSignal.sigstop : ProcessSignal.sigcont,
        );
      }
    } catch (_) {
      // 进程恰好退出或平台不支持时，由调用方如实返回失败。
    }
    return false;
  }
}

/// 所有归档任务共享一个限速调度器。
///
/// 目标百分比表示所有运行任务合计可占用一个周期的工作时间。例如两个任务
/// 设置为 50%，每个周期合计只运行 125ms，而不是两个任务各自运行 125ms。
class _ProcessThrottleCoordinator {
  const _ProcessThrottleCoordinator._();

  static const Duration _cycle = Duration(milliseconds: 250);
  static final Set<_ActiveProcessControl> _controls = {};
  static int _generation = 0;

  static List<_ActiveProcessControl> get _active => _controls
      .where(
        (control) =>
            !control.disposed &&
            control.controlSupported &&
            !control.userPaused,
      )
      .toList(growable: false);

  static void register(_ActiveProcessControl control) {
    _controls.add(control);
  }

  static void unregister(_ActiveProcessControl control) {
    _controls.remove(control);
    _generation++;
    // 关键：任一任务退出都会让正在运行的 _runLoop 因 generation 变化而结束。
    // 若不重新调度，剩下的任务会停留在上一轮末尾的「暂停」状态（Linux 上是
    // SIGSTOP），其子进程永远无法结束。这里在仍有活跃任务时重启调度循环。
    if (_active.isNotEmpty) {
      unawaited(refresh());
    }
  }

  static Future<bool> refresh() async {
    final generation = ++_generation;
    final active = _active;
    if (active.isEmpty) {
      return true;
    }

    final limit = active.map((control) => control.speedLimit).reduce(math.min);
    if (limit >= 100) {
      var ok = true;
      for (final control in _controls) {
        ok = await control.setThrottlePaused(control.userPaused) && ok;
      }
      return ok;
    }

    var ok = true;
    for (final control in _controls) {
      ok = await control.setThrottlePaused(true) && ok;
    }
    unawaited(_runLoop(generation));
    return ok;
  }

  static Future<void> _runLoop(int generation) async {
    while (generation == _generation && _active.isNotEmpty) {
      final active = _active;
      final limit =
          active.map((control) => control.speedLimit).reduce(math.min);
      if (limit >= 100) {
        for (final control in active) {
          await control.setThrottlePaused(false);
        }
        return;
      }
      if (limit <= 0) {
        for (final control in active) {
          await control.setThrottlePaused(true);
        }
        await Future<void>.delayed(_cycle);
        continue;
      }

      // 闭环决定各任务相对占空比；旧全局语义仍要求总运行时间不超过
      // 最小限速百分比，多任务串行共享预算（不会同时全速运行）。
      final globalLimit = limit / 100;
      final raw = <(_ActiveProcessControl, double)>[];
      for (final control in active) {
        if (control.userPaused || control.disposed) continue;
        raw.add((
          control,
          control.speedLimit >= 100 ? 1.0 : control.governor.nextDuty(),
        ));
      }
      final sumDuty = raw.fold<double>(0, (s, e) => s + e.$2);
      final scale = sumDuty > globalLimit ? globalLimit / sumDuty : 1.0;
      var usedMs = 0;
      for (final entry in raw) {
        final control = entry.$1;
        if (generation != _generation ||
            control.disposed ||
            control.userPaused) {
          continue;
        }
        if (control.speedLimit >= 100) {
          await control.setThrottlePaused(false);
          continue;
        }
        if (control.speedLimit <= 0) {
          await control.setThrottlePaused(true);
          continue;
        }
        final duty = entry.$2 * scale;
        final runMs = (_cycle.inMilliseconds * duty).round().clamp(1, 249);
        await control.setThrottlePaused(false);
        await Future<void>.delayed(Duration(milliseconds: runMs));
        if (generation != _generation ||
            control.disposed ||
            control.userPaused) {
          continue;
        }
        await control.setThrottlePaused(true);
        usedMs += runMs;
      }
      final remainMs = math.max(0, _cycle.inMilliseconds - usedMs);
      if (remainMs > 0) {
        await Future<void>.delayed(Duration(milliseconds: remainMs));
      }
    }
  }
}

/// 通过子进程调用 7-Zip 命令行（`7zz` / `7z` / `7za`）。
///
/// 适用于 Linux 与 Windows；HarmonyOS 因沙箱禁止执行任意二进制，
/// 改走 [FfiArchiveEngine]。
class ProcessArchiveEngine extends ArchiveEngine {
  /// 可执行文件候选名（按优先级）。
  static const List<String> candidates =
      BundledToolResolver.archiveBackendCandidates;

  String? _resolvedPath;
  bool? _available;
  bool? _memoryUseSupported;
  final Map<String, _ActiveProcessControl> _activeTasks = {};
  final Set<String> _cancelRequests = {};

  ProcessArchiveEngine({
    this.executablePath,
    this.resourceRoots = const [],
  });

  /// 显式指定 7-Zip 可执行文件路径。
  final String? executablePath;
  final List<String> resourceRoots;

  /// Test seam for the filesystem edit backend used by external containers.
  @visibleForTesting
  static Future<ArchiveResult?> applyFilesystemEditsForTesting(
    ArchiveEditRequest request,
    String stagingRoot,
  ) =>
      _ProcessArchiveEditing(ProcessArchiveEngine())
          ._applyFilesystemEdits(request, stagingRoot);

  /// Resolves an archive-controlled edit path inside a canonical staging root.
  ///
  /// Both separators are accepted, but absolute paths, traversal, Windows
  /// device names and paths escaping through existing symbolic links are not.
  static String resolveStagingPath(String stagingRoot, String entryPath) {
    void reject(String reason) {
      throw FileSystemException('归档编辑路径不安全：$reason', entryPath);
    }

    final normalized = entryPath.replaceAll('\\', '/');
    if (normalized.isEmpty) reject('路径为空');
    if (normalized.contains('\u0000')) reject('路径包含 NUL');
    if (normalized.startsWith('/')) reject('绝对路径');
    if (RegExp(r'^[A-Za-z]:').hasMatch(normalized)) reject('驱动器路径');

    final segments = normalized.split('/');
    for (final segment in segments) {
      if (segment.isEmpty) reject('路径包含空片段');
      if (segment == '.' || segment == '..') reject('路径包含点片段');
      if (segment.endsWith('.') || segment.endsWith(' ')) {
        reject('路径片段以点或空格结尾');
      }
      if (segment.contains(':')) reject('路径片段包含驱动器或流分隔符');
      final deviceName =
          segment.split('.').first.replaceFirst(RegExp(r'[ .]+$'), '');
      if (RegExp(
        r'^(?:con|prn|aux|nul|clock\$|conin\$|conout\$|com[1-9¹²³]|lpt[1-9¹²³])$',
        caseSensitive: false,
      ).hasMatch(deviceName)) {
        reject('Windows 保留设备名');
      }
    }

    final context = Platform.isWindows ? path_util.windows : path_util.posix;
    final canonicalRoot = context.normalize(
      Directory(stagingRoot).absolute.resolveSymbolicLinksSync(),
    );
    final candidate = context.normalize(
      context.joinAll([canonicalRoot, ...segments]),
    );

    String canonicalWithMissingParts(String target) {
      var existing = target;
      final missing = <String>[];
      while (true) {
        final type = FileSystemEntity.typeSync(existing, followLinks: false);
        if (type != FileSystemEntityType.notFound) {
          final entity = switch (type) {
            FileSystemEntityType.directory => Directory(existing),
            FileSystemEntityType.file => File(existing),
            FileSystemEntityType.link => Link(existing),
            _ => throw FileSystemException('无法解析暂存路径', existing),
          };
          var resolved = context.normalize(entity.resolveSymbolicLinksSync());
          for (final part in missing.reversed) {
            resolved = context.join(resolved, part);
          }
          return context.normalize(resolved);
        }
        final parent = context.dirname(existing);
        if (context.equals(parent, existing)) {
          throw FileSystemException('暂存根目录不存在', stagingRoot);
        }
        missing.add(context.basename(existing));
        existing = parent;
      }
    }

    final canonicalCandidate = canonicalWithMissingParts(candidate);
    final canonicalParent =
        canonicalWithMissingParts(context.dirname(candidate));
    if (!context.isWithin(canonicalRoot, canonicalCandidate) ||
        (!context.equals(canonicalRoot, canonicalParent) &&
            !context.isWithin(canonicalRoot, canonicalParent))) {
      reject('解析后超出暂存根目录');
    }
    // Resolve parent links, but keep the leaf itself so editing a symlink
    // renames/deletes the link rather than silently following it.
    return context.join(canonicalParent, context.basename(candidate));
  }

  @override
  String get name =>
      '7-Zip 命令行（${_resolvedPath?.split(Platform.pathSeparator).last ?? '未检测到'}）';

  @override
  bool get supportsTaskControl =>
      Platform.isLinux || Platform.isWindows || Platform.isMacOS;

  /// 诊断/测试用：任务是否仍关联一个存活的 7-Zip 子进程。
  bool isTaskActive(String taskId) => _activeTasks.containsKey(taskId);

  /// 诊断/测试用：任务对应的系统进程当前是否被挂起。
  bool isTaskSuspended(String taskId) =>
      _activeTasks[taskId]?.suspended ?? false;

  @override
  Future<bool> pauseTask(String taskId) async {
    final control = _activeTasks[taskId];
    return control == null ? false : control.pause();
  }

  @override
  Future<bool> resumeTask(String taskId) async {
    final control = _activeTasks[taskId];
    return control == null ? false : control.resume();
  }

  @override
  Future<bool> setTaskSpeedLimit(String taskId, int speedLimit) async {
    final control = _activeTasks[taskId];
    return control == null ? false : control.updateSpeedLimit(speedLimit);
  }

  @override
  Future<bool> cancelTask(String taskId) async {
    final control = _activeTasks[taskId];
    if (control != null) return control.cancel();
    // 进程可能还在启动阶段；记录取消请求，Start 返回后立即终止。
    _cancelRequests.add(taskId);
    return true;
  }

  @override
  Future<bool> isAvailable() async {
    if (_available != null) return _available!;

    // 1) 显式指定路径
    final explicit = executablePath ??
        Platform.environment['A7_7ZIP_PATH'] ??
        Platform.environment['SEVEN_ZIP_PATH'];
    if (explicit != null && explicit.isNotEmpty) {
      final f = File(explicit);
      if (await f.exists()) {
        _resolvedPath = explicit;
        _available = true;
        return true;
      }
    }

    // 2) 随包工具优先于任何系统安装（Windows 自动补 PATHEXT）
    final resolved = BundledToolResolver.executeAny(
      candidates,
      resourceRoots: resourceRoots,
    );
    if (resolved != null) {
      _resolvedPath = resolved;
      _available = true;
      return true;
    }

    // 3) which / where 探测（跨平台，且能命中 shell 别名与配置）
    for (final probe in _probes) {
      try {
        final r = await Process.run(probe.$1, [probe.$2]);
        if (r.exitCode == 0) {
          final path = (r.stdout as String)
              .split('\n')
              .map((s) => s.trim())
              .firstWhere((s) => s.isNotEmpty, orElse: () => '');
          if (path.isNotEmpty && await File(path).exists()) {
            _resolvedPath = path;
            _available = true;
            return true;
          }
        }
      } catch (_) {
        // 该探测命令不存在，继续下一个
      }
    }

    // 4) 常见安装位置
    for (final p in _commonPaths) {
      if (await File(p).exists()) {
        _resolvedPath = p;
        _available = true;
        return true;
      }
    }

    _available = false;
    return false;
  }

  /// 探测命令：(命令, 参数)。
  static List<(String, String)> get _probes => [
        if (!Platform.isWindows) ('which', '7zz'),
        if (!Platform.isWindows) ('which', '7z'),
        if (Platform.isWindows) ('where', '7z.exe'),
        if (Platform.isWindows) ('where', '7za.exe'),
      ];

  /// 常见安装路径。
  static const List<String> _commonPaths = [
    '/usr/bin/7zz',
    '/usr/local/bin/7zz',
    '/usr/bin/7z',
    '/usr/local/bin/7z',
    '/opt/7zip/7zz',
    '/usr/bin/p7zip',
    '/usr/local/bin/p7zip',
    'C:/Program Files/7-Zip/7z.exe',
    'C:/Program Files (x86)/7-Zip/7z.exe',
  ];

  @override
  Future<List<String>> supportedFormats() async {
    final rows = await _formatCapabilities();
    return rows.map((e) => e.name).toList(growable: false);
  }

  @override
  Future<List<String>> supportedCreateFormats() async {
    final rows = await _formatCapabilities();
    final formats = rows.where((e) => e.canCreate).map((e) => e.name).toList();
    if (BundledToolResolver.execute('bsdtar') != null) {
      for (final format in const [
        'tar',
        'tar.gz',
        'tar.bz2',
        'tar.xz',
        'tar.zst',
      ]) {
        if (!formats.contains(format)) formats.add(format);
      }
    }
    // 创建路由固定使用 wimlib；7-Zip 自身的 WIM 写入不作为本应用承诺。
    if (BundledToolResolver.execute('wimlib-imagex') == null) {
      formats.remove('wim');
    } else if (!formats.contains('wim')) {
      formats.add('wim');
    }
    return formats;
  }

  @override
  Future<bool> isCorruptArchive(String path) async {
    if (!await File(path).exists()) return false;
    if (_tarCompoundExtensionOfPath(path) != null) {
      final bsdtar = BundledToolResolver.execute('bsdtar');
      if (bsdtar == null) return false;
      final result = await _run(
        ['-tf', path],
        executablePath: bsdtar,
        environment: BundledToolResolver.processEnvironment(),
        failureLabel: 'bsdtar',
      );
      return !result.success;
    }
    if (!await isAvailable()) return false;
    try {
      final r = await Process.run(
        _resolvedPath!,
        ['l', path],
        environment: {...Platform.environment, 'LC_ALL': 'C'},
      );
      if (r.exitCode == 0) return false;
      final out = '${_decodeProcessText(r.stdout)}\n'
          '${_decodeProcessText(r.stderr)}';
      // 仅结构损坏才判定；加密头需要密码等情形交给正常流程处理。
      return out.contains('Is not archive') ||
          out.contains('Cannot open the file as');
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> isEncrypted(String path) async {
    if (!await isAvailable()) return false;
    try {
      final r = await _run(['l', '-slt', path]);
      final out = r.output.join('\n');
      if (out.contains('Encrypted = +')) return true;
      // 文件名加密：无密码预读会进入交互提示并被中断，
      // 这些信号同样代表"需要密码"。
      return out.contains('Break signaled') ||
          out.contains('Wrong password') ||
          out.contains('Enter password');
    } catch (_) {
      return false;
    }
  }

  /// 7-Zip 25.01 起支持 `-mmemuse`。旧版至少继续使用 `-mmt` 限制线程，
  /// 不能把未知开关传给旧后端。
  Future<bool> _supportsMemoryUseSwitch() async {
    final cached = _memoryUseSupported;
    if (cached != null) return cached;
    try {
      final result = await Process.run(
        _resolvedPath!,
        ['i'],
        environment: {...Platform.environment, 'LC_ALL': 'C'},
      );
      final supported = result.exitCode == 0 &&
          SevenZipMemoryCapability.supportsMemoryUseFromVersion(
            _decodeProcessText(result.stdout),
          );
      _memoryUseSupported = supported;
      return supported;
    } catch (_) {
      _memoryUseSupported = false;
      return false;
    }
  }

  ArchiveResult _compressFailureWithMemoryHelp(
    ArchiveResult result,
    CompressionMemoryPlan plan,
  ) {
    if (result.success) return result;
    final output = result.output.join('\n');
    final memoryLimitReached =
        output.contains('Memory usage limit was exceeded');
    final killedBySystem = result.exitCode == -9 || result.exitCode == 137;
    if (!memoryLimitReached && !killedBySystem) return result;

    final reason = killedBySystem
        ? '压缩进程被系统强制终止，通常表示系统内存不足（OOM）'
        : '当前压缩级别需要的内存超过安全预算，7-Zip 已主动中止';
    return ArchiveResult(
      success: false,
      message: '$reason。本次预算 ${plan.budgetLabel}、${plan.threads} 线程；'
          '请降低压缩级别、改用 ZIP/TAR，或关闭其他大型应用后重试。',
      exitCode: result.exitCode,
      output: result.output,
      elapsed: result.elapsed,
    );
  }

  @override
  Future<ArchiveCompressionEstimate?> estimateCompression({
    required List<String> inputs,
    required String format,
    int level = 6,
  }) async {
    if (!await isAvailable() || inputs.isEmpty) return null;
    const maxSampleBytes = 32 * 1024 * 1024;
    const maxReadPerFile = 8 * 1024 * 1024;

    final totalBytes = await _estimateTotalBytes(inputs);
    final files = <File>[];
    for (final input in inputs) {
      final file = File(input);
      if (await file.exists()) {
        files.add(file);
        continue;
      }
      final dir = Directory(input);
      if (await dir.exists()) {
        await for (final entity
            in dir.list(recursive: true, followLinks: false)) {
          if (entity is File) files.add(entity);
        }
      }
    }
    if (files.isEmpty || totalBytes <= 0) return null;

    Directory? tmp;
    try {
      tmp = await Directory.systemTemp.createTemp('a7_estimate_');
      final sampleDir = Directory('${tmp.path}/sample')..createSync();
      var remaining = maxSampleBytes;
      var sampledBytes = 0;
      final sampleFiles = <String>[];
      for (var i = 0; i < files.length && remaining > 0; i++) {
        final source = files[i];
        final length = await source.length();
        final readLength = length < remaining && length < maxReadPerFile
            ? length
            : (remaining < maxReadPerFile ? remaining : maxReadPerFile);
        if (readLength <= 0) continue;
        final handle = await source.open();
        final bytes = await handle.read(readLength);
        await handle.close();
        if (bytes.isEmpty) continue;
        final name = source.uri.pathSegments.isEmpty
            ? 'sample_$i.bin'
            : '${i}_${source.uri.pathSegments.last}';
        final target = File('${sampleDir.path}/$name');
        await target.writeAsBytes(bytes, flush: true);
        sampleFiles.add(target.path);
        sampledBytes += bytes.length;
        remaining -= bytes.length;
      }
      if (sampledBytes <= 0) return null;

      final ext = _extensionForFormat(format);
      final archivePath = '${tmp.path}/sample.$ext';
      final watch = Stopwatch()..start();
      final tarExt = _tarCreateExtension(format);
      final ArchiveResult result;
      if (tarExt != null) {
        result = await _createTar(
          sampleFiles,
          outputPath: archivePath,
          extension: tarExt,
          level: level,
          preservePosixMeta: false,
          tarNameConflict: TarNameConflictPolicy.reject,
          threads: null,
          memoryLimitMb: null,
          taskId: null,
          speedLimit: 100,
        );
      } else if (format.toLowerCase() == 'wim') {
        result = await _createWim(
          sampleFiles,
          outputPath: archivePath,
          level: level,
          preservePosixMeta: false,
          threads: null,
          memoryLimitMb: null,
          taskId: null,
          speedLimit: 100,
        );
      } else {
        result = await _run([
          'a',
          '-t$format',
          '-mx=$level',
          '-y',
          archivePath,
          ...sampleFiles,
        ], phase: '正在试压缩');
      }
      watch.stop();
      if (!result.success || !await File(archivePath).exists()) return null;
      final sampleArchiveBytes = await File(archivePath).length();
      final scale = totalBytes / sampledBytes;
      final estimatedBytes =
          (sampleArchiveBytes * scale).round().clamp(0, totalBytes * 2).toInt();
      final estimatedMs = (watch.elapsedMilliseconds * scale)
          .round()
          .clamp(1, 86400000)
          .toInt();
      return ArchiveCompressionEstimate(
        totalInputBytes: totalBytes,
        sampledBytes: sampledBytes,
        estimatedArchiveBytes: estimatedBytes,
        estimatedDuration: Duration(milliseconds: estimatedMs),
        format: format,
        level: level,
      );
    } catch (_) {
      return null;
    } finally {
      try {
        await tmp?.delete(recursive: true);
      } catch (_) {
        // 临时目录清理失败不影响估算结果。
      }
    }
  }

  static String _extensionForFormat(String format) => switch (format) {
        'gzip' => 'gz',
        'bzip2' => 'bz2',
        'zstd' => 'zst',
        _ => format,
      };

  Future<List<({String name, bool canCreate})>> _formatCapabilities() async {
    if (!await isAvailable()) return const [];

    // 用 Process.run 同步获取完整输出：7-Zip 的 `i` 输出较长，
    // 流式读取在部分环境下会丢失尾部内容。
    String text;
    try {
      final r = await Process.run(
        _resolvedPath!,
        ['i'],
        environment: {...Platform.environment, 'LC_ALL': 'C'},
      );
      text = _decodeProcessText(r.stdout);
    } catch (_) {
      final r = await _run(['i']);
      text = r.output.join('\n');
    }

    // 7-Zip `i` 的输出含多个段落（Formats / Codecs / Hashers / ...）。
    // 只取 "Formats:" 段落，格式表行形如：
    //    C...F..........c.a.m+..  7z       7z            7 z BC AF ' 1C
    //    ......................  APFS     apfs img      offset=32 N X S B 00
    // 第 1 列为属性标志串（长度约 22），第 2 列为格式名。
    final fmts = <String, bool>{};
    final lines = const LineSplitter().convert(text);
    var start = -1;
    for (var i = 0; i < lines.length; i++) {
      if (lines[i].trim() == 'Formats:') {
        start = i + 1;
        break;
      }
    }
    if (start < 0) return const [];

    for (var i = start; i < lines.length; i++) {
      final trimmed = lines[i].trim();
      // 段落结束：遇到新的标题行（如 "Codecs:"）或分隔线
      if (trimmed.endsWith(':')) break;
      if (trimmed == '--' || trimmed.startsWith('---')) break;
      if (trimmed.isEmpty) continue; // 段落内空行可跳过

      var parts = trimmed.split(RegExp(r'\s+'));
      if (parts.isNotEmpty && RegExp(r'^\d+$').hasMatch(parts.first)) {
        parts = parts.sublist(1);
      }
      if (parts.isEmpty) continue;

      // 第 1 列是属性标志串（如 "C...F..........c.a.m+.."，长度约 22–23）；
      // 若第 1 列足够长，说明它是标志列，格式名在第 2 列，否则第 1 列即格式名。
      var nameIdx = parts[0].length >= 16 ? 1 : 0;
      if (nameIdx == 1 && parts.length > 2 && parts[1].contains('.')) {
        nameIdx = 2;
      }
      if (parts.length <= nameIdx) continue;
      final name = parts[nameIdx];
      if (name.isEmpty) continue;
      final flags = parts[0].length >= 16 ? parts[0] : '';
      fmts[name] = flags.contains('C');
    }

    final list = fmts.entries
        .map((e) => (name: e.key, canCreate: e.value))
        .toList()
      ..sort((a, b) => a.name.compareTo(b.name));
    return list;
  }

  @override
  Future<List<ArchiveEntry>> list(String dir,
      {ArchiveQueryOptions? options}) async {
    if (!await isAvailable()) return const [];
    final f = Directory(dir);
    if (!await f.exists()) {
      throw ArchiveBackendException('目录不存在或不可访问：$dir');
    }

    final entries = <ArchiveEntry>[];
    await for (final e in f.list(followLinks: false)) {
      final name = e.path.split(Platform.pathSeparator).last;
      if (_shouldFilter(options, name)) continue;
      if (e is File) {
        final st = await e.stat();
        entries.add(ArchiveEntry(
          path: e.path,
          name: name,
          size: st.size,
          packedSize: st.size,
          modified: st.modified,
        ));
      } else if (e is Directory) {
        final st = await e.stat();
        entries.add(ArchiveEntry(
          path: e.path,
          name: name,
          modified: st.modified,
          isDirectory: true,
        ));
        if (options?.recursive ?? false) {
          entries.addAll(await list(e.path, options: options));
        }
      } else if (options?.recursive ?? false) {
        entries.addAll(await list(e.path, options: options));
      }
    }
    return entries;
  }

  /// 判断文件名是否应被过滤掉。
  static bool _shouldFilter(ArchiveQueryOptions? o, String name) {
    if (o == null) return false;
    if (o.extensions.isNotEmpty &&
        !o.extensions
            .any((x) => name.toLowerCase().endsWith(x.toLowerCase()))) {
      return true;
    }
    if (o.filter != null &&
        o.filter!.isNotEmpty &&
        !name.toLowerCase().contains(o.filter!.toLowerCase())) {
      return true;
    }
    return false;
  }

  @override
  Future<List<ArchiveEntry>> listInside(String archivePath) =>
      listInsideWithPassword(archivePath);

  @override
  Future<List<ArchiveEntry>> listInsideWithPassword(
    String archivePath, {
    String? password,
  }) async {
    if (!await isAvailable()) return const [];
    if (archivePath.toLowerCase().endsWith('.deb')) {
      return _listDeb(archivePath);
    }
    if (_tarCompoundExtensionOfPath(archivePath) != null) {
      return _listTarCompound(archivePath);
    }
    // -slt 输出机器可读格式：Path / Size / Packed Size / CRC / Modified
    final r = await _run([
      'l',
      '-slt',
      if (password != null && password.isNotEmpty) '-p$password',
      archivePath,
    ]);
    final out = _parseSltEntries(r.output);
    if (!r.success) {
      // 与复合 TAR 同口径：已解析出条目即走「部分可读」降级。
      if (out.isNotEmpty) {
        throw ArchivePartialListException(r.message, out);
      }
      throw ArchiveBackendException(
        r.message.isNotEmpty ? r.message : '无法读取归档（退出码 ${r.exitCode}）',
      );
    }
    return out;
  }

  /// 解析 7z `l -slt` 的机器可读分块输出。
  List<ArchiveEntry> _parseSltEntries(List<String> output) {
    final out = <ArchiveEntry>[];
    ArchiveEntry? cur;
    for (final line in output) {
      final t = line.trim();
      if (t.isEmpty) {
        if (cur != null) out.add(cur);
        cur = null;
        continue;
      }
      final idx = t.indexOf(' = ');
      if (idx < 0) continue;
      final k = t.substring(0, idx).trim();
      final v = t.substring(idx + 3).trim();
      switch (k) {
        case 'Path':
          final entryPath = v.replaceAll('\\', '/');
          cur = ArchiveEntry(
            path: entryPath,
            name: entryPath.split(RegExp(r'[/\\]')).last,
          );
        case 'Size':
          cur ??= ArchiveEntry(
            path: v.replaceAll('\\', '/'),
            name: v.split(RegExp(r'[/\\]')).last,
          );
          cur = _copy(cur, size: int.tryParse(v) ?? 0);
        case 'Packed Size':
          cur ??= ArchiveEntry(path: v, name: v);
          cur = _copy(cur, packedSize: int.tryParse(v) ?? 0);
        case 'CRC':
          cur ??= ArchiveEntry(path: v, name: v);
          cur = _copy(cur, crc: v);
        case 'Modified':
          cur ??= ArchiveEntry(path: v, name: v);
          // 形如 2026-11-19 04:17:08.1912033，需去掉小数秒
          cur = _copy(cur, modified: _parseModified(v));
        case 'Attributes':
          cur ??= ArchiveEntry(path: v, name: v);
          cur = _copy(
            cur,
            attributes: v.toUpperCase().startsWith('D') ? 1 : 0,
            isDirectory: v.toUpperCase().startsWith('D'),
          );
        case 'Folder':
          cur ??= ArchiveEntry(path: v, name: v);
          cur = _copy(cur, isDirectory: v == '+');
      }
    }
    if (cur != null) out.add(cur);
    return out;
  }

  Future<List<ArchiveEntry>> _listDeb(String archivePath) async {
    final dpkg = BundledToolResolver.execute('dpkg-deb');
    if (dpkg == null) return const [];
    Directory? temp;
    try {
      temp = await Directory.systemTemp.createTemp('a7_deb_list_');
      final result = await Process.run(
        dpkg,
        ['--fsys-tarfile', archivePath],
        stdoutEncoding: null,
      );
      if (result.exitCode != 0) {
        throw ArchiveBackendException('${result.stderr}');
      }
      final bytes = result.stdout as List<int>;
      final tar = '${temp.path}/contents.tar';
      await File(tar).writeAsBytes(bytes, flush: true);
      return await listInsideWithPassword(tar);
    } finally {
      try {
        await temp?.delete(recursive: true);
      } catch (_) {}
    }
  }

  @override
  Future<List<int>> readInside(
    String archivePath,
    String entryPath, {
    int maxBytes = 64 * 1024,
  }) =>
      readInsideWithPassword(
        archivePath,
        entryPath,
        maxBytes: maxBytes,
      );

  @override
  Future<List<int>> readInsideWithPassword(
    String archivePath,
    String entryPath, {
    int maxBytes = 64 * 1024,
    String? password,
  }) async {
    if (_tarCompoundExtensionOfPath(archivePath) != null) {
      return _readTarCompoundEntry(
        archivePath,
        entryPath,
        maxBytes: maxBytes,
      );
    }
    if (!await isAvailable() || maxBytes <= 0) return const [];
    final proc = await Process.start(
      _resolvedPath!,
      [
        'x',
        '-so',
        if (password != null && password.isNotEmpty) '-p$password',
        archivePath,
        entryPath,
      ],
      environment: {...Platform.environment, 'LC_ALL': 'C'},
    );
    await _closeStdin(proc);
    final bytes = <int>[];
    final done = Completer<void>();
    proc.stdout.listen(
      (chunk) {
        final left = maxBytes - bytes.length;
        if (left > 0) bytes.addAll(chunk.take(left));
        if (bytes.length >= maxBytes && !done.isCompleted) {
          proc.kill(ProcessSignal.sigterm);
          done.complete();
        }
      },
      onDone: () {
        if (!done.isCompleted) done.complete();
      },
      onError: (_) {
        if (!done.isCompleted) done.complete();
      },
    );
    unawaited(proc.stderr.drain<void>());
    await done.future.timeout(const Duration(seconds: 20), onTimeout: () {
      proc.kill(ProcessSignal.sigterm);
    });
    return bytes;
  }

  @override
  Future<bool> extractEntryToFile(
    String archivePath,
    String entryPath,
    String outputPath, {
    String? password,
  }) async {
    if (_tarCompoundExtensionOfPath(archivePath) != null) {
      return _extractTarCompoundEntryToFile(
        archivePath,
        entryPath,
        outputPath,
      );
    }
    if (!await isAvailable() || entryPath.isEmpty || outputPath.isEmpty) {
      return false;
    }
    final target = File(outputPath);
    await target.parent.create(recursive: true);
    final sink = target.openWrite();
    Process? proc;
    try {
      proc = await Process.start(
        _resolvedPath!,
        [
          'x',
          '-so',
          if (password != null && password.isNotEmpty) '-p$password',
          '-y',
          archivePath,
          entryPath,
        ],
        environment: {...Platform.environment, 'LC_ALL': 'C'},
      );
      await _closeStdin(proc);
      final stderrFuture = proc.stderr
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .join('\n');
      await proc.stdout.pipe(sink);
      final code = await proc.exitCode;
      final stderr = await stderrFuture;
      if (code != 0) {
        throw ArchiveBackendException(
          stderr.isEmpty ? '提取归档条目失败（退出码 $code）' : stderr,
        );
      }
      return await target.exists() && await target.length() > 0;
    } catch (_) {
      try {
        await sink.close();
      } catch (_) {}
      try {
        if (await target.exists()) await target.delete();
      } catch (_) {}
      rethrow;
    } finally {
      try {
        await sink.close();
      } catch (_) {}
      proc?.kill();
    }
  }

  /// 解析 7-Zip 的 `Modified` 字段（可能带小数秒）。
  static DateTime? _parseModified(String v) {
    var s = v.trim();
    final dot = s.indexOf('.');
    if (dot > 0) s = s.substring(0, dot);
    return DateTime.tryParse(s.replaceFirst(' ', 'T'));
  }

  static ArchiveEntry _copy(
    ArchiveEntry e, {
    int? size,
    int? packedSize,
    String? crc,
    DateTime? modified,
    int? attributes,
    bool? isDirectory,
  }) =>
      ArchiveEntry(
        path: e.path,
        name: e.name,
        size: size ?? e.size,
        packedSize: packedSize ?? e.packedSize,
        crc: crc ?? e.crc,
        modified: modified ?? e.modified,
        isDirectory: isDirectory ?? e.isDirectory,
        attributes: attributes ?? e.attributes,
      );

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
    if (inputs.isEmpty) {
      return const ArchiveResult(success: false, message: '没有可写入归档的输入');
    }
    if (outputPath.trim().isEmpty) {
      return const ArchiveResult(success: false, message: '未指定输出路径');
    }

    final capability = ArchiveFormatCapabilities.forExtension(format);
    if (!capability.canCreate) {
      return ArchiveResult(
        success: false,
        message: '$format 当前不支持创建',
      );
    }

    // 密码字段非空也视为用户要求加密。能力不支持时必须在执行前拒绝，
    // 不能让 TAR/WIM helper 静默生成明文归档。
    final passwordProvided = password != null && password.isNotEmpty;
    final wantsEncrypt = encryptContent || encryptNames || passwordProvided;
    if (wantsEncrypt) {
      if (!capability.encryptContent) {
        return ArchiveResult(
          success: false,
          message: '$format 格式不支持加密，已取消创建，未生成明文归档',
        );
      }
      if (encryptNames && !capability.encryptNames) {
        return ArchiveResult(
          success: false,
          message: '$format 格式不支持加密文件名，请改用 7z',
        );
      }
      if (!passwordProvided) {
        return const ArchiveResult(
          success: false,
          message: '未提供密码，已取消加密（请勿在无密码情况下创建加密归档）',
        );
      }
    }
    if (volumeSize != null && volumeSize > 0 && !capability.volumes) {
      return ArchiveResult(
        success: false,
        message: '$format 当前创建后端不支持分卷；请改用 7z 或 ZIP',
      );
    }

    // TAR 复合格式与 WIM：7zz 不适合可靠保留这些格式的 POSIX 语义，
    // 改走 bsdtar / wimlib，并复用同一套真实进程控制。
    final tarExt = _tarCreateExtension(format);
    if (tarExt != null) {
      return _createTar(
        inputs,
        outputPath: outputPath,
        extension: tarExt,
        level: level,
        preservePosixMeta: preservePosixMeta,
        tarNameConflict: tarNameConflict,
        threads: threads,
        memoryLimitMb: memoryLimitMb,
        taskId: taskId,
        speedLimit: speedLimit,
        onProgress: onProgress,
      );
    }
    if (format.toLowerCase() == 'wim') {
      return _createWim(
        inputs,
        outputPath: outputPath,
        level: level,
        preservePosixMeta: preservePosixMeta,
        threads: threads,
        memoryLimitMb: memoryLimitMb,
        taskId: taskId,
        speedLimit: speedLimit,
        onProgress: onProgress,
      );
    }
    if (!await isAvailable()) {
      return const ArchiveResult(success: false, message: '未检测到 7-Zip 可执行文件');
    }

    // 已存在的损坏归档（如上次压缩被中断的残留）会让 7-Zip 的
    // “更新已有归档”路径报出难懂的错误；提前拦截并给出可执行建议。
    if (await File(outputPath).exists() && await isCorruptArchive(outputPath)) {
      return ArchiveResult(
        success: false,
        message: '目标文件已存在且不是有效归档（上次压缩可能被中断）：'
            '$outputPath。已中止以避免覆盖；请更换输出名称，'
            '或在向导中选择「覆盖重建」。',
      );
    }

    final memoryPlan = CompressionMemoryPlan.calculate(
      snapshot: HostMemorySnapshot.detect(),
      processorCount: Platform.numberOfProcessors,
      requestedLimitMb: memoryLimitMb,
      automatic: memoryLimitMb == null,
      requestedThreads: threads,
    );
    if (!memoryPlan.canStart) {
      return ArchiveResult(
        success: false,
        message:
            '可用内存不足（${CompressionMemoryPlan.formatBytes(memoryPlan.snapshot.availableBytes)}），'
            '已停止压缩以避免触发系统 OOM。请关闭占用内存的应用后重试。',
      );
    }
    final supportsMemoryUse = await _supportsMemoryUseSwitch();

    final args = <String>[
      'a',
      '-t$format',
      '-mx=$level',
      '-y',
      '-bb1',
      ...memoryPlan.switchArguments(
        supportsMemoryUse: supportsMemoryUse,
        format: format,
      ),
    ];
    if (wantsEncrypt) {
      args.add('-p$password');
      // 文件名加密仅 7z 支持
      if (encryptNames && format == '7z') args.add('-mhe=on');
    }
    if (volumeSize != null && volumeSize > 0) {
      args.add('-v${volumeSize}m');
    }

    // POSIX 元数据清单：7z/ZIP 本身不保存 ACL/xattr/硬链接，
    // 开启后把真实元数据写入归档内 `.a7-meta/metadata.json`。
    String? metaDir;
    var metaWarnings = <String>[];
    if (preservePosixMeta && (format == '7z' || format == 'zip')) {
      final captured = await PosixMetadataService.capture(inputs);
      metaDir = captured.metaDir;
      metaWarnings = captured.warnings;
    }

    args.add(outputPath);
    args.addAll(inputs);
    if (metaDir != null) args.add(metaDir);

    // 预估总量：输入文件总大小（用于换算速度与剩余时间）
    final totalBytes = await _estimateTotalBytes(inputs);
    final result = await _run(
      args,
      onProgress: onProgress,
      totalBytes: totalBytes,
      phase: '正在压缩',
      taskId: taskId,
      speedLimit: speedLimit,
      searchDirs: inputs.map(_searchDirectory).toList(),
    );
    if (metaDir != null) {
      try {
        Directory(metaDir).parent.deleteSync(recursive: true);
      } catch (_) {}
    }
    final helped = _compressFailureWithMemoryHelp(result, memoryPlan);
    if (metaWarnings.isEmpty && metaDir == null && preservePosixMeta) {
      metaWarnings = ['POSIX 元数据清单未写入（仅 7z/ZIP 支持）'];
    }
    if (metaWarnings.isEmpty) return helped;
    final note = metaWarnings.join('；');
    return ArchiveResult(
      success: helped.success,
      message: helped.message.isEmpty ? note : '${helped.message}；$note',
      exitCode: helped.exitCode,
      output: helped.output,
      elapsed: helped.elapsed,
      recoveredFiles: helped.recoveredFiles,
      partial: helped.partial,
      repairedArchivePath: helped.repairedArchivePath,
      editedArchivePath: helped.editedArchivePath,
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
    if (!await isAvailable()) {
      return const ArchiveResult(success: false, message: '未检测到 7-Zip 可执行文件');
    }
    final targetDir = createSubFolder
        ? '$outputDir/${archiveStemOf(archivePath)}'
        : outputDir;

    // “询问”不能交给无 TTY 的 7-Zip 子进程，否则它会直接等待输入或
    // 因 `-y` 变成静默覆盖。先扫描真实冲突；调用方（向导）可据此询问用户，
    // CLI 等无交互入口则安全中止，绝不覆盖。
    if (overwrite == OverwritePolicy.ask) {
      final List<String> conflicts;
      try {
        conflicts = await extractConflicts(
          archivePath: archivePath,
          outputDir: outputDir,
          createSubFolder: createSubFolder,
          password: password,
        );
      } catch (_) {
        // 加密文件名归档无密码时无法预读：给出可执行提示，
        // 而不是把交互式密码提示的 break 异常抛给用户。
        return const ArchiveResult(
          success: false,
          message: '无法预读归档条目以检测同名冲突（加密文件名归档需要密码）。'
              '已中止；请提供密码，或改用明确策略：覆盖全部 / 跳过已存在 / 保留两者。',
          exitCode: 2,
        );
      }
      if (conflicts.isNotEmpty) {
        return ArchiveResult(
          success: false,
          message: '目标中已有 ${conflicts.length} 个同名文件，已中止以避免覆盖；'
              '请选择“覆盖全部”“跳过已存在”或“保留两者（自动改名）”后重试',
          exitCode: 2,
        );
      }
    }

    if (_tarCompoundExtensionOfPath(archivePath) != null) {
      return _extractTarCompound(
        archivePath: archivePath,
        targetDir: targetDir,
        keepStructure: keepStructure,
        overwrite: overwrite,
        stripComponents: stripComponents,
        taskId: taskId,
        speedLimit: speedLimit,
        onProgress: onProgress,
      );
    }

    final args = <String>['x', '-bb1'];
    // 与校验同因：解压默认全核线程会按 线程×字典×~11 放大解码内存，
    // 按内存预算限制线程；不传 -mmemuse/-md 以免低内存机器解码硬失败。
    final decodePlan = CompressionMemoryPlan.calculate(
      snapshot: HostMemorySnapshot.detect(),
      processorCount: Platform.numberOfProcessors,
    );
    args.add('-mmt=${decodePlan.threads}');
    if (!keepStructure) args.add('-spf-');
    if (password != null && password.isNotEmpty) args.add('-p$password');
    switch (overwrite) {
      case OverwritePolicy.overwriteAll:
        args.addAll(['-y', '-aoa']);
      case OverwritePolicy.skip:
        args.addAll(['-y', '-aos']);
      case OverwritePolicy.renameExtracted:
        args.addAll(['-y', '-aou']);
      case OverwritePolicy.renameExisting:
        args.addAll(['-y', '-aot']);
      case OverwritePolicy.ask:
        // 预检后仍用“跳过”兜底，避免检测与执行之间新出现的冲突被覆盖。
        args.addAll(['-y', '-aos']);
    }
    args.addAll(['-o$targetDir', archivePath]);

    // 解压进度需要使用归档内部原始大小，而不是压紧后的归档文件大小。
    var totalBytes = 0;
    try {
      final entries = await listInsideWithPassword(
        archivePath,
        password: password,
      );
      totalBytes = entries
          .where((e) => !e.isDirectory)
          .fold<int>(0, (sum, e) => sum + e.size);
    } catch (_) {
      // 加密文件名等情况下无法预读，退回归档自身大小。
    }
    if (totalBytes <= 0) {
      totalBytes = await _estimateTotalBytes([archivePath]);
    }
    final result = await _run(
      args,
      onProgress: onProgress,
      totalBytes: totalBytes,
      phase: '正在解压',
      taskId: taskId,
      speedLimit: speedLimit,
      searchDirs: [targetDir],
    );
    if (!result.success) return result;

    // 归档带 `.a7-meta` 清单时恢复 POSIX 元数据；失败逐条诊断，
    // 不影响解压本身的成功判定（数据已完整落地）。
    final report = await PosixMetadataService.restoreIfPresent(targetDir);
    if (report == null) return result;
    final summary = report.summary();
    return ArchiveResult(
      success: true,
      message: result.message.isEmpty ? summary : '${result.message}；$summary',
      exitCode: result.exitCode,
      output: [
        ...result.output,
        if (report.hasIssues)
          ...report.issues.map((i) => '元数据诊断: ${i.describe()}'),
      ],
      elapsed: result.elapsed,
    );
  }

  @override
  Future<List<String>> extractConflicts({
    required String archivePath,
    required String outputDir,
    bool createSubFolder = true,
    String? password,
  }) async {
    // 加密归档必须带密码预读，否则冲突预检静默空列表，
    // “询问”策略会退化成执行期难懂中止。
    final entries =
        await listInsideWithPassword(archivePath, password: password);
    final targetDir = createSubFolder
        ? '$outputDir/${archiveStemOf(archivePath)}'
        : outputDir;
    final conflicts = <String>[];
    for (final entry in entries) {
      final path = entry.path.replaceAll('\\', '/');
      if (path.startsWith('/') || path.contains('../')) continue;
      final candidate = File(
        '$targetDir/${path.replaceAll('/', Platform.pathSeparator)}',
      );
      if (await candidate.exists()) conflicts.add(path);
    }
    return conflicts;
  }

  /// 估算输入集合的总字节数（文件取自身大小，目录递归累加）。
  static Future<int> _estimateTotalBytes(List<String> inputs) async {
    var total = 0;
    for (final input in inputs) {
      try {
        final f = File(input);
        if (await f.exists()) {
          total += await f.length();
          continue;
        }
        final d = Directory(input);
        if (await d.exists()) {
          await for (final e in d.list(recursive: true, followLinks: false)) {
            if (e is File) {
              try {
                total += await e.length();
              } catch (_) {
                // 忽略不可读条目
              }
            }
          }
        }
      } catch (_) {
        // 忽略统计失败
      }
    }
    return total;
  }

  @override
  Future<ArchiveResult> test(
    String archivePath, {
    String? password,
    String? taskId,
    int speedLimit = 100,
  }) async {
    if (_tarCompoundExtensionOfPath(archivePath) != null) {
      final bsdtar = BundledToolResolver.execute('bsdtar');
      if (bsdtar == null) {
        return const ArchiveResult(
          success: false,
          message: '未检测到 bsdtar，无法校验复合 TAR',
        );
      }
      return _run(
        ['-tf', archivePath],
        executablePath: bsdtar,
        environment: BundledToolResolver.processEnvironment(),
        phase: '正在校验 TAR',
        taskId: taskId,
        speedLimit: speedLimit,
        failureLabel: 'bsdtar',
      );
    }
    if (!await isAvailable()) {
      return const ArchiveResult(success: false, message: '未检测到 7-Zip 可执行文件');
    }
    final args = <String>['t', '-bsp1'];
    // 解码内存 ≈ 线程数 × 字典 × ~11。校验此前默认全核线程，
    // 实测 16 线程把 swap 推到 2.3 GiB；按内存预算限制线程即可约束。
    // 不传 -mmemuse/-md：解码字典来自归档流，硬上限会让低内存机器
    // 直接解码失败，线程数才是安全且充分的杠杆。
    final decodePlan = CompressionMemoryPlan.calculate(
      snapshot: HostMemorySnapshot.detect(),
      processorCount: Platform.numberOfProcessors,
    );
    args.add('-mmt=${decodePlan.threads}');
    if (password != null && password.isNotEmpty) args.add('-p$password');
    args.add(archivePath);
    return _run(
      args,
      taskId: taskId,
      speedLimit: speedLimit,
      phase: '正在校验',
    );
  }

  @override
  Future<ArchiveResult> repair({
    required String archivePath,
    required String outputDir,
    String? password,
    bool keepStructure = true,
    String? taskId,
    int speedLimit = 100,
    ArchiveProgress? onProgress,
  }) async {
    if (!await isAvailable()) {
      return const ArchiveResult(success: false, message: '未检测到 7-Zip 可执行文件');
    }

    final integrity = await test(archivePath, password: password);
    if (taskId != null && _cancelRequests.remove(taskId)) {
      return const ArchiveResult(success: false, message: '任务已取消');
    }
    if (integrity.success) {
      return const ArchiveResult(
        success: true,
        message: '归档结构完整，无需修复；原归档未做任何修改',
      );
    }

    Directory(outputDir).createSync(recursive: true);
    final args = <String>['x', '-y', '-aoa', '-bb1'];
    if (!keepStructure) args.add('-spf-');
    if (password != null && password.isNotEmpty) args.add('-p$password');
    args.addAll(['-o$outputDir', archivePath]);

    var totalBytes = 0;
    List<ArchiveEntry> expectedEntries = const [];
    try {
      expectedEntries = await listInsideWithPassword(
        archivePath,
        password: password,
      );
      totalBytes = expectedEntries
          .where((e) => !e.isDirectory)
          .fold<int>(0, (sum, e) => sum + e.size);
    } catch (_) {
      // 严重损坏时目录不可读，仍尝试流式提取并在结束后统计实际文件。
    }

    final run = await _run(
      args,
      onProgress: onProgress,
      totalBytes: totalBytes,
      phase: '正在恢复可读数据',
      taskId: taskId,
      speedLimit: speedLimit,
      searchDirs: [outputDir],
    );
    final validPaths = <String>[];
    for (final entry in expectedEntries.where((e) => !e.isDirectory)) {
      final relative = entry.path.replaceAll('\\', '/');
      if (relative.startsWith('/') || relative.contains('../')) continue;
      final file = File(
        '$outputDir/${relative.replaceAll('/', Platform.pathSeparator)}',
      );
      if (!await file.exists()) continue;
      if (entry.size > 0 && await file.length() != entry.size) continue;
      final crc = entry.crc?.trim().toUpperCase();
      if (crc != null && crc.isNotEmpty && crc != '—') {
        final actual = await _crc32File(file);
        if (actual != crc.padLeft(8, '0')) continue;
      }
      validPaths.add(relative);
    }

    if (validPaths.isNotEmpty) {
      final repairedPath =
          '$outputDir/${archiveStemOf(archivePath)}_repaired.7z';
      final rebuildArgs = <String>[
        'a',
        '-t7z',
        '-mx=6',
        '-rr5p',
        '-y',
        repairedPath,
        ...validPaths,
      ];
      final rebuilt = await _run(
        rebuildArgs,
        onProgress: onProgress,
        phase: '正在重建新归档',
        taskId: taskId,
        speedLimit: speedLimit,
        workingDirectory: outputDir,
        searchDirs: [outputDir],
      );
      if (!rebuilt.success) {
        return ArchiveResult(
          success: false,
          message: '可读文件已恢复，但重建新归档失败：${rebuilt.message}',
          exitCode: rebuilt.exitCode,
          recoveredFiles: validPaths.length,
          partial: true,
        );
      }
      final verify = await test(repairedPath, password: password);
      if (!verify.success) {
        return ArchiveResult(
          success: false,
          message: '新归档已生成，但二次校验失败：${verify.message}',
          exitCode: verify.exitCode,
          recoveredFiles: validPaths.length,
          partial: true,
          repairedArchivePath: repairedPath,
        );
      }
      final expectedCount = expectedEntries.where((e) => !e.isDirectory).length;
      final missing = expectedCount > validPaths.length
          ? expectedCount - validPaths.length
          : 0;
      return ArchiveResult(
        success: true,
        message: '已重建新归档：$repairedPath；恢复并校验 ${validPaths.length} 个条目，'
            '${expectedCount == 0 ? '原目录不可读，无法确认缺失数量' : (missing > 0 ? '缺失或损坏 $missing 个' : '目录中的条目已全部恢复')}'
            '（原归档未修改，重建归档含 5% 恢复记录）',
        exitCode: run.exitCode,
        output: run.output,
        elapsed: run.elapsed,
        recoveredFiles: validPaths.length,
        partial: true,
        repairedArchivePath: repairedPath,
      );
    }
    return ArchiveResult(
      success: false,
      message: run.message.isEmpty
          ? '未能从归档中恢复任何完整可验证文件'
          : '未能恢复可验证文件：${run.message}',
      exitCode: run.exitCode,
      output: run.output,
      elapsed: run.elapsed,
    );
  }

  static Future<String> _crc32File(File file) async {
    final crc = A7Crc32();
    await for (final chunk in file.openRead()) {
      crc.update(chunk);
    }
    return crc.finish();
  }

  @override
  Future<ArchiveResult> removeEntries({
    required String archivePath,
    required List<String> entryPaths,
    required String outputPath,
    String? password,
    ArchiveProgress? onProgress,
  }) async {
    if (entryPaths.isEmpty) {
      return const ArchiveResult(success: false, message: '没有指定要删除的条目');
    }
    Directory? temp;
    try {
      temp = await Directory.systemTemp.createTemp('a7_dedup_');
      final extracted = await extract(
        archivePath: archivePath,
        outputDir: temp.path,
        password: password,
        createSubFolder: false,
        overwrite: OverwritePolicy.overwriteAll,
        onProgress: onProgress,
      );
      if (!extracted.success) {
        return ArchiveResult(
          success: false,
          message: '无法读取归档以生成去重副本：${extracted.message}',
        );
      }

      var removed = 0;
      final root = temp.path.replaceAll('\\', '/');
      for (final entry in entryPaths) {
        final normalized = entry.replaceAll('\\', '/');
        if (normalized.startsWith('/') || normalized.contains('../')) continue;
        final target = File('$root/$normalized');
        if (await target.exists()) {
          await target.delete();
          removed++;
        }
      }
      if (removed == 0) {
        return const ArchiveResult(
          success: false,
          message: '未在解包内容中找到要删除的条目',
        );
      }

      final ext = outputPath.contains('.')
          ? outputPath.split('.').last.toLowerCase()
          : '7z';
      final format = switch (ext) {
        'gz' => 'gzip',
        'bz2' => 'bzip2',
        'zst' => 'zstd',
        _ => ext,
      };
      final children =
          await temp.list(followLinks: false).map((e) => e.path).toList();
      if (children.isEmpty) {
        return const ArchiveResult(
          success: false,
          message: '删除后没有剩余条目，未生成空归档',
        );
      }
      final created = await create(
        inputs: children,
        outputPath: outputPath,
        format: format,
        level: 6,
        onProgress: onProgress,
      );
      if (!created.success) {
        return ArchiveResult(
          success: false,
          message: '去重副本创建失败：${created.message}',
        );
      }
      return ArchiveResult(
        success: true,
        message: '已生成去重副本：$outputPath（删除 $removed 个条目；原归档未修改）',
        output: created.output,
        elapsed: created.elapsed,
      );
    } catch (e) {
      return ArchiveResult(success: false, message: '生成去重副本失败：$e');
    } finally {
      try {
        await temp?.delete(recursive: true);
      } catch (_) {
        // 清理失败不影响已创建的副本。
      }
    }
  }

  @override
  Future<ArchiveResult> editArchive(ArchiveEditRequest request) async {
    Directory? temp;
    try {
      final ext = request.archivePath.contains('.')
          ? request.archivePath.split('.').last.toLowerCase()
          : '';
      final baseCapabilities =
          ArchiveFormatCapabilities.forPath(request.archivePath);
      final toolAvailable = baseCapabilities.requiredTool == null ||
          BundledToolResolver.execute(baseCapabilities.requiredTool!) != null;
      final capabilities = baseCapabilities.withToolAvailability(toolAvailable);
      if (baseCapabilities.canReplacePayload) {
        return _replaceSingleStreamPayload(request, ext);
      }
      if (!capabilities.canEdit) {
        return ArchiveResult(
          success: false,
          message: '格式 ${capabilities.extension} 不支持归档内容编辑：'
              '${capabilities.editStrategy}',
        );
      }
      if (const {'tar.gz', 'tar.bz2', 'tar.xz', 'tar.zst'}
          .contains(capabilities.extension)) {
        return _editCompositeTar(request, capabilities.extension);
      }
      if (capabilities.extension == 'cpio') {
        return _editCpio(request);
      }
      if (capabilities.extension == 'deb') {
        return _editDeb(request);
      }
      if (capabilities.extension == 'arj') {
        return _editArj(request);
      }
      if (const {'cab', 'iso', 'wim', 'rar'}.contains(capabilities.extension)) {
        return _editExternalContainer(request, capabilities.extension);
      }
      if ((request.encryptContent || request.encryptNames) &&
          (request.password == null || request.password!.isEmpty)) {
        return const ArchiveResult(
          success: false,
          message: '请求写入加密归档但未提供密码',
        );
      }
      if (request.encryptNames && !capabilities.encryptNames) {
        return ArchiveResult(
          success: false,
          message: '.$ext 不支持加密归档内文件名',
        );
      }
      if (request.addPaths.isEmpty &&
          request.deleteEntries.isEmpty &&
          request.renames.isEmpty) {
        return const ArchiveResult(
          success: false,
          message: '没有添加、删除、重命名或移动任何条目，未生成新归档',
        );
      }
      if (!await File(request.archivePath).exists()) {
        return const ArchiveResult(
          success: false,
          message: '原归档不存在，未执行编辑',
        );
      }
      var preserveEncryptedNames = request.encryptNames;
      if (ext == '7z' &&
          request.password != null &&
          request.password!.isNotEmpty) {
        try {
          await listInside(request.archivePath);
        } catch (_) {
          // 不带密码无法列出 7z，说明原归档启用了文件名加密。
          // 重建时必须继续加密文件名，否则一次编辑会泄漏整个目录结构。
          preserveEncryptedNames = true;
        }
      }
      temp = await Directory.systemTemp.createTemp('a7_edit_');
      final working = '${temp.path}/working.$ext';
      await File(request.archivePath).copy(working);
      final entries = await listInsideWithPassword(
        working,
        password: request.password,
      );
      final existingPaths = entries.map((e) => e.path).toSet();
      var foundChanges = 0;
      for (final entry in request.deleteEntries) {
        final normalized = entry.replaceAll('\\', '/');
        if (!_safeArchivePath(normalized)) continue;
        if (existingPaths.any(
          (path) => path == normalized || path.startsWith('$normalized/'),
        )) {
          final removed = await _run([
            'd',
            '-y',
            '-bb1',
            if (request.password?.isNotEmpty ?? false) '-p${request.password}',
            working,
            normalized,
          ], phase: '正在删除归档条目');
          if (!removed.success) {
            return ArchiveResult(
              success: false,
              message: '删除归档条目失败：${removed.message}',
            );
          }
          existingPaths.removeWhere(
            (path) => path == normalized || path.startsWith('$normalized/'),
          );
          foundChanges++;
        }
      }

      for (final rename in request.renames.entries) {
        final from = rename.key.replaceAll('\\', '/');
        final to = rename.value.replaceAll('\\', '/');
        if (!_safeArchivePath(from) || !_safeArchivePath(to)) {
          return const ArchiveResult(
            success: false,
            message: '归档内部路径无效，未修改原归档',
          );
        }
        if (!existingPaths.contains(from)) {
          continue;
        }
        if (existingPaths.contains(to)) {
          return ArchiveResult(
            success: false,
            message: '目标路径已存在，未修改原归档：$to',
          );
        }
        final renamed = await _run([
          'rn',
          if (request.password?.isNotEmpty ?? false) '-p${request.password}',
          working,
          from,
          to,
        ], phase: '正在重命名归档条目');
        if (!renamed.success) {
          return ArchiveResult(
            success: false,
            message: '重命名归档条目失败：${renamed.message}',
          );
        }
        existingPaths
          ..remove(from)
          ..add(to);
        foundChanges++;
      }

      for (final add in request.addPaths) {
        final source =
            FileSystemEntity.typeSync(add) == FileSystemEntityType.directory
                ? Directory(add)
                : File(add);
        if (!await source.exists()) continue;
        final parent = source.parent.path;
        final name = path_util.basename(source.path);
        if (existingPaths.contains(name)) {
          return ArchiveResult(
            success: false,
            message: '归档根目录已存在同名项目：$name',
          );
        }
        final added = await _run([
          'a',
          '-y',
          '-bb1',
          if (request.password?.isNotEmpty ?? false) '-p${request.password}',
          if (preserveEncryptedNames && ext == '7z') '-mhe=on',
          working,
          name,
        ], phase: '正在添加归档条目', workingDirectory: parent);
        if (!added.success) {
          return ArchiveResult(
            success: false,
            message: '添加归档条目失败 ${source.path}：${added.message}',
          );
        }
        existingPaths.add(name);
        foundChanges++;
      }
      if (foundChanges == 0) {
        return const ArchiveResult(
          success: false,
          message: '没有找到要修改的归档条目，未生成新归档',
        );
      }

      final verified = await test(working, password: request.password);
      if (!verified.success) {
        return ArchiveResult(
          success: false,
          message: '编辑后的归档校验失败：${verified.message}',
        );
      }

      final destination =
          request.updateOriginal ? request.archivePath : request.outputPath;
      if (destination.isEmpty) {
        return const ArchiveResult(
          success: false,
          message: '编辑副本输出路径为空，未保存',
        );
      }
      final backup = await _replaceArchiveFile(
        source: working,
        destination: destination,
        createBackup: true,
      );
      if (request.updateOriginal) {
        return ArchiveResult(
          success: true,
          message: '归档已更新；原文件备份为 $backup',
          editedArchivePath: request.archivePath,
        );
      }
      return ArchiveResult(
        success: true,
        message: '编辑副本已保存：$destination'
            '${backup == null ? '' : '；原副本备份为 $backup'}'
            '；未修改条目按原位更新保留元数据',
        editedArchivePath: destination,
      );
    } catch (e) {
      return ArchiveResult(success: false, message: '编辑归档失败：$e');
    } finally {
      try {
        await temp?.delete(recursive: true);
      } catch (_) {}
    }
  }

  static bool _safeArchivePath(String path) =>
      path.isNotEmpty && !path.startsWith('/') && !path.contains('../');

  /// 用已经校验过的工作副本替换目标文件。
  ///
  /// 目标存在时先改为备份；替换失败则恢复，避免“编辑后原文件消失”。
  static Future<String?> _replaceArchiveFile({
    required String source,
    required String destination,
    required bool createBackup,
  }) async {
    final target = File(destination);
    await target.parent.create(recursive: true);
    String? backup;
    if (createBackup && await target.exists()) {
      // 集中版本仓库：备份不再散落在用户目录。
      backup = await ArchiveVersionService.backup(
        destination,
        note: '编辑自动备份',
        operation: 'edit',
      );
    }
    try {
      await File(source).copy(destination);
      return backup;
    } catch (_) {
      try {
        if (await target.exists()) await target.delete();
        if (backup != null && await File(backup).exists()) {
          await File(backup).copy(destination);
        }
      } catch (_) {}
      rethrow;
    }
  }

  @override
  Future<Map<String, String>> hash(String path, List<String> algorithms) async {
    final result = <String, String>{};
    if (!await isAvailable()) return result;
    for (final algo in algorithms) {
      // 每个算法单独调用 7-Zip 的 -scrc<ALGO>，绝不能用同一个摘要冒充多种算法。
      final flag = hashFlagFor(algo);
      if (flag == null) continue;
      final r = await _run(['h', '-$flag', '-ba', path]);
      if (r.success && r.output.isNotEmpty) {
        result[algo] = r.output.first.trim().split(RegExp(r'\s+')).first;
      }
    }
    return result;
  }

  /// 把 UI 的算法名映射到 7-Zip 的 `-scrc` 参数名。
  ///
  /// 实测支持：CRC32/CRC64/SHA256/SHA1/MD5/SHA512/XXH64/BLAKE2SP。
  static String? hashFlagFor(String algo) {
    final a = algo.trim().toUpperCase().replaceAll('-', '');
    return switch (a) {
      'CRC32' || 'CRC' => 'scrcCRC32',
      'CRC64' => 'scrcCRC64',
      'MD5' => 'scrcMD5',
      'SHA1' => 'scrcSHA1',
      'SHA256' => 'scrcSHA256',
      'SHA512' => 'scrcSHA512',
      'XXH64' => 'scrcXXH64',
      'BLAKE2SP' || 'BLAKE2' => 'scrcBLAKE2SP',
      _ => null,
    };
  }

  /// 输入路径所在目录，用于解析 7-Zip 进度中的相对文件名。
  static String _searchDirectory(String path) {
    final norm = path.replaceAll('\\', '/');
    final slash = norm.lastIndexOf('/');
    return slash > 0 ? norm.substring(0, slash) : '.';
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
    if (showProgress) parts.add('-bsp1');
    return switch (operation) {
      'a' => () {
          if (recursive) parts.insert(0, '-r');
          if (overwrite) parts.insert(0, '-y');
          if (format == '7z') parts.insert(0, '-mx=$level');
          parts.add('-t$format');
          return '7zz a ${parts.join(' ')} "$output" "$source"';
        }(),
      'x' => () {
          if (overwrite) parts.add('-y');
          return '7zz x ${parts.join(' ')} -o"$output" "$source"';
        }(),
      'l' || 't' => parts.isEmpty
          ? '7zz $operation "$source"'
          : '7zz $operation ${parts.join(' ')} "$source"',
      _ => '7zz $operation ${parts.join(' ')} "$source"',
    };
  }

  /// 执行 7-Zip 子进程，并把 `-bsp1` 的进度流实时回传。
  ///
  /// 7-Zip 的进度输出格式（stdout）：
  /// ```
  ///   0%\b\b\b\b    \b...\b 11% + f1.bin\b\b...\b 37% 1 + f2.bin
  /// ```
  /// 百分比与文件名用退格符（\b）覆盖刷新，因此**不能按行切分**，
  /// 必须对增量字节流做正则扫描，取最后一次匹配的百分比与文件名。
  Future<ArchiveResult> _run(
    List<String> args, {
    ArchiveProgress? onProgress,
    int totalBytes = 0,
    String phase = '',
    String? taskId,
    int speedLimit = 100,
    List<String> searchDirs = const [],
    String? workingDirectory,
    String? executablePath,
    Map<String, String>? environment,
    String failureLabel = '归档工具',
  }) async {
    final sw = Stopwatch()..start();
    _ActiveProcessControl? control;
    final executable = executablePath ?? _resolvedPath;
    if (executable == null || executable.isEmpty) {
      return ArchiveResult(
        success: false,
        message: '$failureLabel 路径不可用',
      );
    }
    try {
      final proc = await Process.start(
        executable,
        args,
        mode: ProcessStartMode.normal,
        workingDirectory: workingDirectory,
        // 注意：environment 是「替换」而非「追加」，
        // 必须基于当前环境合并，否则会丢失 PATH 等关键变量。
        environment: environment ??
            {
              ...Platform.environment,
              'LC_ALL': 'C.UTF-8',
            },
      );
      await _closeStdin(proc);

      final cancelRequested = taskId != null && _cancelRequests.remove(taskId);
      if (cancelRequested) {
        proc.kill(ProcessSignal.sigterm);
      }

      if (taskId != null && supportsTaskControl && !cancelRequested) {
        control = _ActiveProcessControl(
          process: proc,
          initialSpeedLimit: speedLimit,
          controlSupported: true,
        );
        _activeTasks[taskId] = control;
        await control.start();
      }

      final out = <String>[];
      final err = <String>[];
      final outBytes = <int>[];
      final errBytes = <int>[];

      // ── 实时进度 ────────────────────────────────────────────
      // stdout 只能被消费一次，因此这里用**单消费者**：一次读取原始字节，
      // 同时完成「按行累积结果」与「扫描进度百分比」两件事。
      // 7-Zip 的进度行以 \b（退格）覆盖刷新，不含换行，
      // 所以行累积与进度扫描都必须基于同一份原始文本。
      final progress = _ProgressTracker(
        totalBytes: totalBytes,
        phase: phase,
        searchDirs: searchDirs,
        onBytes: (bytes) => control?.recordFeedback(bytes, DateTime.now()),
      );
      final outFuture = _consumeStdout(
        proc.stdout,
        out: out,
        rawBytes: outBytes,
        tracker: progress,
        onProgress: onProgress,
      );

      final errFuture = _consumeStdout(
        proc.stderr,
        out: err,
        rawBytes: errBytes,
        tracker: progress,
        onProgress: onProgress,
      );

      final code = await proc.exitCode;
      await Future.wait([outFuture, errFuture]);
      sw.stop();

      final combined = [...out, ...err];
      return ArchiveResult(
        success: code == 0,
        message: code == 0
            ? '操作成功'
            : (err.where((e) => e.isNotEmpty).isEmpty
                ? out.join('\n')
                : err.where((e) => e.isNotEmpty).join('\n')),
        exitCode: code,
        output: combined,
        elapsed: sw.elapsed,
      );
    } catch (e) {
      sw.stop();
      return ArchiveResult(
        success: false,
        message: '$failureLabel 调用失败：$e',
        exitCode: -1,
        elapsed: sw.elapsed,
      );
    } finally {
      if (taskId != null) _activeTasks.remove(taskId);
      if (taskId != null) _cancelRequests.remove(taskId);
      control?.dispose();
    }
  }

  static Future<void> _closeStdin(Process process) async {
    await process.stdin.close();
  }

  /// 消费 7-Zip 的 stdout：**一次读取**，同时累积结果行并扫描实时进度。
  ///
  /// 7-Zip 的输出混合了两种格式：
  /// - 普通行（`Scanning the drive:`、`Everything is Ok` 等），以 `\n` 结尾；
  /// - 进度行（` 37% 1 + f2.bin`），以 `\b` 覆盖刷新、无换行。
  ///
  /// 因此这里维护一个字符缓冲区，遇到 `\n` 切出完整行；
  /// 而进度扫描按 **`\b`（退格符）分隔的「刷新片段」** 进行——
  /// 每个片段代表一次进度刷新，取片段中的百分比即为最新值。
  static Future<void> _consumeStdout(
    Stream<List<int>> stdout, {
    required List<String> out,
    required List<int> rawBytes,
    required _ProgressTracker tracker,
    ArchiveProgress? onProgress,
  }) async {
    final buffer = StringBuffer();
    await for (final chunk in stdout) {
      rawBytes.addAll(chunk);
      final text = utf8.decode(chunk, allowMalformed: true);
      buffer.write(text);

      // 切出所有完整行
      final raw = buffer.toString();
      final parts = raw.split('\n');
      buffer
        ..clear()
        ..write(parts.removeLast());
      for (final line in parts) {
        // **保留空行**：`7z l -slt` 用空行分隔每个条目，
        // 丢弃空行会导致条目边界丢失、解析结果不完整。
        out.add(line.replaceAll('\r', ''));
      }

      // 进度扫描：按 \b 分隔的刷新片段逐个解析
      tracker.scan(raw, onProgress);

      // 限制缓冲区长度，避免进度行无限增长
      if (buffer.length > 8192) {
        final s = buffer.toString();
        buffer
          ..clear()
          ..write(s.substring(s.length - 4096));
      }
    }

    // 收尾：残留的最后一行
    final tail = buffer.toString().replaceAll('\r', '');
    out.add(tail);
    tracker.scan(buffer.toString(), onProgress);

    final decoded = _decodeProcessText(rawBytes);
    out
      ..clear()
      ..addAll(decoded.split('\n').map((line) => line.replaceAll('\r', '')));
  }
}

/// 7-Zip 进度解析器。
///
/// 引擎使用 `-bb1`（报告级别 1）获取进度，输出形如：
/// ```
///   Add new data to archive: 2 files, 60000000 bytes (58 MiB)
///   + a.bin
///   + b.bin
/// ```
/// 每一行 `+ 文件名` 表示「一个文件已处理完成」。
///
/// 进度算法（真实、非模拟）：
/// - 总字节数由 `Add new data to archive: N files, X bytes` 给出；
/// - 每处理完一个文件，累加该文件在磁盘上的实际大小；
/// - 总体百分比 = 已累加字节 / 总字节。
///
/// 这样即使 7-Zip 把输出缓冲在末尾一次性刷出，
/// 也能得到**按文件粒度**的真实进度（而非写死的假百分比）。
class _ProgressTracker {
  _ProgressTracker({
    required this.totalBytes,
    required this.phase,
    this.searchDirs = const [],
    this.onBytes,
  });

  /// 输入总字节数（用于换算处理量）。
  final int totalBytes;

  /// 阶段文案。
  final String phase;

  /// 累计处理字节反馈（限速闭环）。
  final void Function(int bytes)? onBytes;

  /// 解析相对文件名时尝试的目录。
  final List<String> searchDirs;

  /// 归档内总文件数（从 `Add new data to archive: N files` 解析）。
  int? totalFiles;

  /// 已完成文件数。
  int doneFiles = 0;

  /// 最近一次解析出的文件名。
  String currentFile = '';

  /// 已处理字节数。
  int processedBytes = 0;

  /// 最近一次回调的总体百分比，用于去重（避免重复通知）。
  int _lastReported = -1;

  /// 外部工具直接报告的百分比（例如 wimlib 的 `... (42%) done`）。
  int? _reportedPercent;

  /// 总字节数（由 7z 报告，比本地预估更准确）。
  int? _reportedTotalBytes;

  /// 进度匹配：`NN%`（部分版本仍会输出百分比）。
  static final RegExp _pctRe = RegExp(r'(\d{1,3})\s*%');

  /// 文件名匹配：
  /// - 压缩输出：`+ 文件名`
  /// - 解压输出：`- 文件名`
  /// - bsdtar 冗长输出：`a 文件名`
  /// - bsdtar 解包输出：`x 文件名`
  static final RegExp _entryFileRe = RegExp(r'^(?:[+\-]|[ax])\s+(.+?)\s*$');

  /// 总文件数与总字节数匹配。
  static final RegExp _totalRe =
      RegExp(r'Add new data to archive:\s*(\d+)\s*files?,\s*(\d+)\s*bytes');

  /// 已处理文件名的集合（避免同一文件重复计数）。
  final Set<String> _doneNames = <String>{};

  /// 扫描文本并回调进度。
  void scan(String text, ArchiveProgress? onProgress) {
    if (text.isEmpty) return;

    // ── 解析总量 ────────────────────────────────────────────
    if (totalFiles == null || _reportedTotalBytes == null) {
      final tm = _totalRe.firstMatch(text);
      if (tm != null) {
        totalFiles = int.tryParse(tm.group(1) ?? '');
        _reportedTotalBytes = int.tryParse(tm.group(2) ?? '');
      }
    }

    // ── 逐行处理「+ 文件名」进度行 ───────────────────────────
    var changed = false;
    for (final line in const LineSplitter().convert(text)) {
      final t = line.trim();
      if (t.isEmpty) continue;

      // 百分比形式（部分输出路径仍带百分比）
      final percentMatches = _pctRe.allMatches(t);
      final pm = percentMatches.isEmpty ? null : percentMatches.last;
      if (pm != null) {
        _reportedPercent =
            int.tryParse(pm.group(1) ?? '')?.clamp(0, 100).toInt();
        changed = true;
      }

      final fm = _entryFileRe.firstMatch(t);
      if (fm != null) {
        final name = fm.group(1) ?? '';
        if (name.isNotEmpty && _doneNames.add(name)) {
          doneFiles++;
          currentFile = name;
          // 累加该文件的实际大小
          processedBytes += _sizeOf(name);
          changed = true;
        }
      }
    }

    if (!changed) return;

    // ── 计算总体百分比 ──────────────────────────────────────
    final effectiveTotal = _reportedTotalBytes ?? totalBytes;
    int overall;
    if (effectiveTotal > 0 &&
        (_reportedPercent != null || processedBytes > 0)) {
      final percentBytes = _reportedPercent == null
          ? 0
          : (effectiveTotal * _reportedPercent! / 100).round();
      final effectiveProcessed =
          math.max(processedBytes, percentBytes).clamp(0, effectiveTotal);
      overall =
          (effectiveProcessed * 100 / effectiveTotal).round().clamp(0, 100);
      if (percentBytes > processedBytes) processedBytes = effectiveProcessed;
    } else if (totalFiles != null && totalFiles! > 0) {
      overall = (doneFiles * 100 / totalFiles!).round().clamp(0, 100);
    } else if (_reportedPercent != null) {
      overall = _reportedPercent!;
    } else {
      overall = 0;
    }

    onBytes?.call(processedBytes);
    if (onProgress == null) return;
    if (overall == _lastReported) return; // 去重
    _lastReported = overall;

    onProgress(ArchiveProgressInfo(
      percent: overall,
      currentFile: currentFile,
      processedBytes: processedBytes,
      totalBytes: effectiveTotal,
      phase: phase,
    ));
  }

  /// 读取文件大小（字节）；不可读时返回 0。
  int _sizeOf(String name) {
    try {
      final f = File(name);
      if (f.existsSync()) return f.lengthSync();
      // 7z 可能输出相对路径（相对于工作目录），再尝试按输入目录拼接
      for (final dir in searchDirs) {
        final g = File('$dir/$name');
        if (g.existsSync()) return g.lengthSync();
      }
    } catch (_) {
      // 忽略
    }
    return 0;
  }
}
