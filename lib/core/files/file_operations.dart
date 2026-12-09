import 'dart:io';

import 'package:path/path.dart' as path;

import '../state/app_paths.dart';
import '../trash/trash_service.dart';

enum FileConflictPolicy { fail, overwrite, merge, skip, keepBoth }

class FileOperationResult {
  final List<String> targets;
  final List<String> warnings;

  const FileOperationResult({
    this.targets = const [],
    this.warnings = const [],
  });
}

/// 操作前快照：用于在应用会话内可靠撤销覆盖、合并和移动。
class FileSnapshotSet {
  final Directory root;
  final Map<String, String?> backups;

  FileSnapshotSet._(this.root, this.backups);

  static Future<FileSnapshotSet> capture(
    List<String> paths, {
    String? rootPath,
  }) async {
    final base = Directory(
      rootPath ?? '${AppPaths.ensureDataDir()}/file-undo',
    );
    await base.create(recursive: true);
    final root = Directory(
      '${base.path}/${DateTime.now().microsecondsSinceEpoch}-${paths.length}',
    );
    await root.create(recursive: true);
    final backups = <String, String?>{};
    try {
      var index = 0;
      for (final path in paths.toSet()) {
        final type = FileSystemEntity.typeSync(path, followLinks: false);
        if (type == FileSystemEntityType.notFound) {
          backups[path] = null;
          continue;
        }
        final backup = '${root.path}/${index++}';
        await FileOperations._copySingle(path, backup);
        backups[path] = backup;
      }
      return FileSnapshotSet._(root, backups);
    } catch (_) {
      await root.delete(recursive: true);
      rethrow;
    }
  }

  static FileSnapshotSet fromPersisted(
    String rootPath,
    Map<String, String?> backups,
  ) =>
      FileSnapshotSet._(Directory(rootPath), Map.of(backups));

  Future<void> restore() async {
    for (final entry in backups.entries) {
      final currentType =
          FileSystemEntity.typeSync(entry.key, followLinks: false);
      if (currentType != FileSystemEntityType.notFound) {
        await FileOperations._deletePath(entry.key);
      }
      final backup = entry.value;
      if (backup != null) {
        await FileOperations._copySingle(backup, entry.key);
      }
    }
  }

  Future<void> dispose() async {
    try {
      await root.delete(recursive: true);
    } catch (_) {}
  }
}

class BatchRenameConfig {
  final String find;
  final String replace;
  final String prefix;
  final bool sequential;
  final int start;
  final int padding;

  const BatchRenameConfig({
    this.find = '',
    this.replace = '',
    this.prefix = '',
    this.sequential = false,
    this.start = 1,
    this.padding = 3,
  });

  String targetFor(String path, int index) {
    final name = FileOperations._baseName(path);
    final dot = name.lastIndexOf('.');
    final stem = dot > 0 ? name.substring(0, dot) : name;
    final ext = dot > 0 ? name.substring(dot) : '';
    if (sequential) {
      return '$prefix${(start + index).toString().padLeft(padding, '0')}$ext';
    }
    final replaced = find.isEmpty ? stem : stem.replaceAll(find, replace);
    return '$prefix$replaced$ext';
  }
}

/// 本地文件系统操作（Linux/Windows/macOS）。
class FileOperations {
  const FileOperations._();

  static Future<void> createDirectory(String parent, String name) async {
    _validateName(name);
    final target = Directory(_join(parent, name));
    if (await target.exists()) {
      throw FileSystemException('目录已存在', target.path);
    }
    await target.create(recursive: false);
  }

  static Future<String> rename(String source, String newName) async {
    _validateName(newName);
    final parent = _parentOf(source);
    final target = _join(parent, newName);
    if (FileSystemEntity.typeSync(target, followLinks: false) !=
        FileSystemEntityType.notFound) {
      throw FileSystemException('同名项目已存在', target);
    }
    final entity = await _entity(source);
    await _renameEntity(entity, target);
    return target;
  }

  static Future<List<String>> conflicts(
    List<String> sources,
    String destinationDir,
  ) async {
    final out = <String>[];
    for (final source in sources) {
      final target = _join(destinationDir, _baseName(source));
      if (FileSystemEntity.typeSync(target, followLinks: false) !=
          FileSystemEntityType.notFound) {
        out.add(_baseName(source));
      }
    }
    return out;
  }

  static String destinationFor(String source, String destinationDir) =>
      _join(destinationDir, _baseName(source));

  static Future<FileOperationResult> copy(
    String source,
    String destinationDir, {
    FileConflictPolicy conflictPolicy = FileConflictPolicy.fail,
  }) async {
    final name = _baseName(source);
    var target = _join(destinationDir, name);
    _refuseDestinationDirectory(target, destinationDir);
    if (_samePath(source, target)) {
      throw const FileSystemException('源和目标相同');
    }
    // Validate the source and its relationship to the target before an
    // overwrite policy is allowed to remove anything.
    final entity = await _entity(source);
    if (entity is Directory &&
        _isInside(_normalize(target), _normalize(source))) {
      throw const FileSystemException('不能把文件夹复制到它自身的子目录');
    }
    if (FileSystemEntity.typeSync(target, followLinks: false) !=
        FileSystemEntityType.notFound) {
      switch (conflictPolicy) {
        case FileConflictPolicy.fail:
          throw FileSystemException('目标位置已有同名项目', target);
        case FileConflictPolicy.skip:
          return const FileOperationResult();
        case FileConflictPolicy.keepBoth:
          target = await _uniqueTarget(destinationDir, name);
        case FileConflictPolicy.merge:
          break;
        case FileConflictPolicy.overwrite:
          await _replaceWithStagedCopy(entity, target);
          return FileOperationResult(targets: [target]);
      }
    }
    final sourceIsDir = entity is Directory;
    final targetIsDir = FileSystemEntity.typeSync(target, followLinks: false) ==
        FileSystemEntityType.directory;
    if (sourceIsDir &&
        targetIsDir &&
        conflictPolicy == FileConflictPolicy.merge) {
      await _mergeDirectory(entity, Directory(target));
    } else {
      await _copySingle(entity.path, target);
    }
    return FileOperationResult(targets: [target]);
  }

  static Future<FileOperationResult> move(
    String source,
    String destinationDir, {
    FileConflictPolicy conflictPolicy = FileConflictPolicy.fail,
  }) async {
    final name = _baseName(source);
    var target = _join(destinationDir, name);
    _refuseDestinationDirectory(target, destinationDir);
    if (_samePath(source, target)) {
      return const FileOperationResult();
    }
    // A missing/invalid source must never cause an existing destination to be
    // deleted, including when the requested policy is overwrite.
    final entity = await _entity(source);
    if (entity is Directory &&
        _isInside(_normalize(target), _normalize(source))) {
      throw const FileSystemException('不能把文件夹移动到它自身的子目录');
    }
    if (FileSystemEntity.typeSync(target, followLinks: false) !=
        FileSystemEntityType.notFound) {
      switch (conflictPolicy) {
        case FileConflictPolicy.fail:
          throw FileSystemException('目标位置已有同名项目', target);
        case FileConflictPolicy.skip:
          return const FileOperationResult();
        case FileConflictPolicy.keepBoth:
          target = await _uniqueTarget(destinationDir, name);
        case FileConflictPolicy.merge:
          break;
        case FileConflictPolicy.overwrite:
          await _moveOverwrite(entity, target);
          return FileOperationResult(targets: [target]);
      }
    }
    final sourceIsDir = entity is Directory;
    final targetIsDir = FileSystemEntity.typeSync(target, followLinks: false) ==
        FileSystemEntityType.directory;
    final merge = sourceIsDir &&
        targetIsDir &&
        conflictPolicy == FileConflictPolicy.merge;
    if (!merge) {
      try {
        await _renameEntity(entity, target);
        return FileOperationResult(targets: [target]);
      } on FileSystemException {
        // 跨文件系统时复制后删除。
      }
    }
    if (merge) {
      await _mergeDirectory(entity, Directory(target));
    } else {
      await _copySingle(entity.path, target);
    }
    await _deletePath(entity.path);
    return FileOperationResult(targets: [target]);
  }

  static Future<void> batchRename(
    List<String> paths,
    String Function(String path) transform,
  ) async {
    final planned = <String, String>{};
    final targets = <String>{};
    final sourceSet = paths.map(_normalize).toSet();
    for (final source in paths) {
      final target = transform(source);
      _validateName(_baseName(target));
      if (target == source) continue;
      if (FileSystemEntity.typeSync(target, followLinks: false) !=
              FileSystemEntityType.notFound &&
          !sourceSet.contains(_normalize(target))) {
        throw FileSystemException('目标名称已存在', target);
      }
      if (!targets.add(target)) {
        throw FileSystemException('批量重命名产生重复名称', target);
      }
      planned[source] = target;
    }
    if (planned.isEmpty) return;

    final staged = <String, String>{};
    try {
      var sequence = 0;
      for (final source in planned.keys) {
        final stage = _join(
          _parentOf(source),
          '.a7rename-${DateTime.now().microsecondsSinceEpoch}-${sequence++}',
        );
        await _entity(source).then((e) => _renameEntity(e, stage));
        staged[source] = stage;
      }
      for (final entry in planned.entries) {
        await _renameEntity(await _entity(staged[entry.key]!), entry.value);
      }
    } catch (_) {
      for (final entry in staged.entries) {
        try {
          final current = FileSystemEntity.typeSync(entry.value) !=
                  FileSystemEntityType.notFound
              ? await _entity(entry.value)
              : await _entity(planned[entry.key]!);
          await _renameEntity(current, entry.key);
        } catch (_) {}
      }
      rethrow;
    }
  }

  static Future<void> batchRenameWithConfig(
    List<String> paths,
    BatchRenameConfig config,
  ) =>
      batchRename(
        paths,
        (path) => _join(
          _parentOf(path),
          config.targetFor(path, paths.indexOf(path)),
        ),
      );

  static Future<void> _renameEntity(
    FileSystemEntity entity,
    String target,
  ) async {
    if (entity is Link) {
      await entity.rename(target);
    } else if (entity is File) {
      await entity.rename(target);
    } else {
      await (entity as Directory).rename(target);
    }
  }

  static void _refuseDestinationDirectory(
      String target, String destinationDir) {
    if (_samePath(target, destinationDir)) {
      throw FileSystemException('目标不能是目标目录本身', target);
    }
  }

  static bool _samePath(String first, String second) {
    final context = _contextFor(first);
    return context.equals(_normalize(first), _normalize(second));
  }

  /// Copies completely before moving the old destination aside. If copying
  /// fails, the destination remains untouched; replacement failures roll back.
  static Future<void> _replaceWithStagedCopy(
    FileSystemEntity source,
    String target,
  ) async {
    final stage = _unusedSibling(target, 'copy');
    final backup = _unusedSibling(target, 'backup');
    var backedUp = false;
    try {
      await _copySingle(source.path, stage);
      await _renameEntity(await _entity(target), backup);
      backedUp = true;
      try {
        await _renameEntity(await _entity(stage), target);
      } catch (_) {
        await _renameEntity(await _entity(backup), target);
        backedUp = false;
        rethrow;
      }
      await _deletePath(backup);
      backedUp = false;
    } finally {
      try {
        if (FileSystemEntity.typeSync(stage, followLinks: false) !=
            FileSystemEntityType.notFound) {
          await _deletePath(stage);
        }
      } catch (_) {}
      if (backedUp) {
        try {
          if (FileSystemEntity.typeSync(target, followLinks: false) ==
              FileSystemEntityType.notFound) {
            await _renameEntity(await _entity(backup), target);
          }
        } catch (_) {}
      }
    }
  }

  static Future<void> _moveOverwrite(
    FileSystemEntity source,
    String target,
  ) async {
    final backup = _unusedSibling(target, 'backup');
    var backedUp = false;
    try {
      await _renameEntity(await _entity(target), backup);
      backedUp = true;
      try {
        await _renameEntity(source, target);
      } on FileSystemException {
        // Restore before using the copy-and-replace fallback across volumes.
        await _renameEntity(await _entity(backup), target);
        backedUp = false;
        await _replaceWithStagedCopy(source, target);
        await _deletePath(source.path);
        return;
      }
      await _deletePath(backup);
      backedUp = false;
    } finally {
      if (backedUp) {
        try {
          if (FileSystemEntity.typeSync(target, followLinks: false) ==
              FileSystemEntityType.notFound) {
            await _renameEntity(await _entity(backup), target);
          }
        } catch (_) {}
      }
    }
  }

  static String _unusedSibling(String target, String purpose) {
    final parent = _parentOf(target);
    final timestamp = DateTime.now().microsecondsSinceEpoch;
    for (var i = 0; i < 10000; i++) {
      final candidate = _join(
        parent,
        '.a7-$purpose-$timestamp-$i',
      );
      if (FileSystemEntity.typeSync(candidate, followLinks: false) ==
          FileSystemEntityType.notFound) {
        return candidate;
      }
    }
    throw FileSystemException('无法创建暂存路径', target);
  }

  static Future<void> _copySingle(String source, String target) async {
    await File(target).parent.create(recursive: true);
    if (Platform.isLinux) {
      final cp = await _which('cp');
      if (cp != null) {
        final result = await Process.run(
          cp,
          ['-a', '--reflink=auto', '--', source, target],
        );
        if (result.exitCode != 0) {
          throw FileSystemException(
            '保留元数据复制失败：${result.stderr}',
            source,
          );
        }
        return;
      }
    }
    if (Platform.isMacOS) {
      final ditto = File('/usr/bin/ditto');
      if (await ditto.exists()) {
        final result = await Process.run(
          ditto.path,
          ['--rsrc', '--extattr', '--acl', source, target],
        );
        if (result.exitCode != 0) {
          throw FileSystemException(
            '保留 macOS 元数据复制失败：${result.stderr}',
            source,
          );
        }
        return;
      }
    }
    if (Platform.isWindows) {
      await _copyWindows(source, target);
      return;
    }
    final type = FileSystemEntity.typeSync(source, followLinks: false);
    if (type == FileSystemEntityType.link) {
      final link = Link(source);
      await Link(target).create(await link.target());
    } else if (type == FileSystemEntityType.directory) {
      await Directory(target).create(recursive: true);
      await _copyDirectory(Directory(source), Directory(target));
      await _copyDirectoryMetadata(source, target);
    } else {
      await File(source).copy(target);
    }
  }

  static Future<void> _copyWindows(String source, String target) async {
    final sourcePath = source.replaceAll("'", "''");
    final targetPath = target.replaceAll("'", "''");
    final script = '''
\$ErrorActionPreference = 'Stop'
\$src = '$sourcePath'
\$dst = '$targetPath'
if (Test-Path -LiteralPath \$dst) { Remove-Item -LiteralPath \$dst -Recurse -Force }
Copy-Item -LiteralPath \$src -Destination \$dst -Recurse -Force
\$acl = Get-Acl -LiteralPath \$src
Set-Acl -LiteralPath \$dst -AclObject \$acl
''';
    final result = await Process.run(
      'powershell.exe',
      ['-NoProfile', '-NonInteractive', '-Command', script],
    );
    if (result.exitCode != 0) {
      throw FileSystemException(
        '保留 Windows ACL 复制失败：${result.stderr}',
        source,
      );
    }
  }

  static Future<void> _mergeDirectory(
    Directory source,
    Directory target,
  ) async {
    await target.create(recursive: true);
    if (Platform.isLinux) {
      final cp = await _which('cp');
      if (cp != null) {
        final result = await Process.run(
          cp,
          ['-a', '--reflink=auto', '--', '${source.path}/.', target.path],
        );
        if (result.exitCode != 0) {
          throw FileSystemException(
            '合并目录时复制元数据失败：${result.stderr}',
            target.path,
          );
        }
        return;
      }
    }
    await for (final entity in source.list(followLinks: false)) {
      final childTarget = _join(target.path, _baseName(entity.path));
      final targetType =
          FileSystemEntity.typeSync(childTarget, followLinks: false);
      if (entity is Directory && targetType == FileSystemEntityType.directory) {
        await _mergeDirectory(entity, Directory(childTarget));
      } else {
        if (targetType != FileSystemEntityType.notFound) {
          await _deletePath(childTarget);
        }
        await _copySingle(entity.path, childTarget);
      }
    }
  }

  static Future<String?> moveToTrash(String path) async {
    final entity = await _entity(path);
    if (entity is Link) {
      final root = Directory(
        '${Directory.systemTemp.path}/a7_symlink_trash_'
        '${DateTime.now().microsecondsSinceEpoch}',
      );
      await root.create(recursive: true);
      final target = '${root.path}/${_baseName(path)}';
      await entity.rename(target);
      return target;
    }
    final result = entity is File
        ? await TrashService.moveToTrash(path)
        : await TrashService.moveDirToTrash(path);
    if (result == null) {
      throw FileSystemException('移动到回收站失败', path);
    }
    return result;
  }

  static Future<void> restoreTrashed(
    String trashPath,
    String originalPath,
  ) async {
    final type = FileSystemEntity.typeSync(trashPath, followLinks: false);
    if (type == FileSystemEntityType.link) {
      final target = Link(trashPath);
      await Link(originalPath).create(await target.target());
      await target.delete();
      return;
    }
    final restored = await TrashService.restore(trashPath);
    if (restored == null) {
      throw FileSystemException('无法从回收站恢复', originalPath);
    }
  }

  static Future<void> deletePermanently(String path) async {
    await _deletePath(path);
  }

  static Future<FileSystemEntity> _entity(String path) async {
    final type = FileSystemEntity.typeSync(path, followLinks: false);
    switch (type) {
      case FileSystemEntityType.file:
        return File(path);
      case FileSystemEntityType.directory:
        return Directory(path);
      case FileSystemEntityType.link:
        return Link(path);
      default:
        throw FileSystemException('路径不存在', path);
    }
  }

  static Future<void> _copyDirectory(Directory source, Directory target) async {
    await target.create(recursive: true);
    await for (final entity
        in source.list(recursive: true, followLinks: false)) {
      final rel = entity.path.substring(source.path.length + 1);
      final dest = _join(target.path, rel.replaceAll('\\', '/'));
      if (entity is Directory) {
        await Directory(dest).create(recursive: true);
        await _copyDirectoryMetadata(entity.path, dest);
      } else if (entity is Link) {
        await Link(dest).create(await entity.target());
      } else if (entity is File) {
        await _copySingle(entity.path, dest);
      }
    }
  }

  static Future<void> _copyDirectoryMetadata(
    String source,
    String target,
  ) async {
    if (!Platform.isLinux) return;
    final cp = await _which('cp');
    if (cp == null) return;
    final result = await Process.run(
      cp,
      ['-a', '--attributes-only', '--', '$source/.', target],
    );
    if (result.exitCode != 0) {
      throw FileSystemException(
        '目录元数据复制失败：${result.stderr}',
        target,
      );
    }
  }

  static Future<void> _deletePath(String path) async {
    final entity = await _entity(path);
    if (entity is Link || entity is File) {
      await entity.delete();
    } else {
      await (entity as Directory).delete(recursive: true);
    }
  }

  static Future<String?> _which(String command) async {
    final result = await Process.run('which', [command]);
    final path = '${result.stdout}'.trim();
    return result.exitCode == 0 && path.isNotEmpty ? path : null;
  }

  static void _validateName(String name) {
    final trimmed = name.trim();
    if (trimmed.isEmpty ||
        trimmed == '.' ||
        trimmed == '..' ||
        RegExp(r'[\\/:*?"<>|]').hasMatch(trimmed)) {
      throw const FormatException('名称无效');
    }
  }

  static path.Context _contextFor(String value) {
    if (Platform.isWindows ||
        RegExp(r'^[A-Za-z]:').hasMatch(value) ||
        value.startsWith(r'\\') ||
        value.startsWith('//')) {
      return path.windows;
    }
    return path.posix;
  }

  static String _join(String parent, String child) {
    final context = _contextFor(parent);
    return context.join(
      _normalize(parent),
      child.replaceAll('\\', context.separator),
    );
  }

  static String _parentOf(String value) =>
      _contextFor(value).dirname(_normalize(value));

  static String _baseName(String value) {
    if (value.isEmpty) throw const FormatException('无法确定路径基名');
    // Parse both separator styles even on POSIX so Windows paths are safe to
    // pass to copy/move from cross-platform callers and tests.
    final context = path.windows;
    final normalized = context.normalize(value.replaceAll('/', r'\'));
    final name = context.basename(normalized);
    final root = context.rootPrefix(normalized);
    if (name.isEmpty ||
        name == '.' ||
        name == '..' ||
        context.equals(normalized, root) ||
        (name.contains(':') && _contextFor(value) == path.windows)) {
      throw const FormatException('无法确定路径基名');
    }
    return name;
  }

  static String _normalize(String value) {
    final context = _contextFor(value);
    final nativeSeparators =
        context == path.windows ? value.replaceAll('/', r'\') : value;
    return context.normalize(nativeSeparators);
  }

  static bool _isInside(String child, String parent) {
    final context = _contextFor(child);
    return context.isWithin(
      context.normalize(parent),
      context.normalize(child),
    );
  }

  static Future<String> _uniqueTarget(String directory, String name) async {
    final dot = name.lastIndexOf('.');
    final stem = dot > 0 ? name.substring(0, dot) : name;
    final ext = dot > 0 ? name.substring(dot) : '';
    for (var i = 1; i < 10000; i++) {
      final candidate = _join(directory, '$stem ($i)$ext');
      if (!await File(candidate).exists() &&
          !await Directory(candidate).exists()) {
        return candidate;
      }
    }
    return _join(
      directory,
      '$stem-${DateTime.now().microsecondsSinceEpoch}$ext',
    );
  }
}
