import 'dart:io';

import 'package:path/path.dart' as p;

import '../sync_backend.dart';

/// Validates an existing folder before giving its path to Syncthing.
///
/// This class never creates, removes, renames, or writes user files. Symlinked
/// paths are rejected, which is deliberately stricter than canonicalizing and
/// accepting them: a user can replace a component between validation and the
/// sidecar opening it, and canonicalization alone cannot prevent that race.
class SyncthingFolderPathGuard {
  SyncthingFolderPathGuard({
    required this.dataDirectory,
    required this.userHome,
  });

  final String dataDirectory;
  final String userHome;

  String validate(String rawPath) {
    if (rawPath.isEmpty || rawPath.contains('\u0000')) {
      throw const SyncException(
        SyncFailureCode.invalidPath,
        'Sync folder path is empty or contains a NUL byte.',
      );
    }
    if (!p.isAbsolute(rawPath)) {
      throw const SyncException(
        SyncFailureCode.invalidPath,
        'Sync folder path must be absolute.',
      );
    }
    final normalized = p.normalize(rawPath);
    final directory = Directory(normalized);
    if (!directory.existsSync()) {
      throw const SyncException(
        SyncFailureCode.notFound,
        'Sync folder directory does not exist.',
      );
    }
    final type = FileSystemEntity.typeSync(normalized, followLinks: false);
    if (type != FileSystemEntityType.directory) {
      throw const SyncException(
        SyncFailureCode.invalidPath,
        'Sync folder path must be a directory, not a file or symbolic link.',
      );
    }
    _rejectSymlinkComponents(normalized);
    final resolved = directory.resolveSymbolicLinksSync();
    _rejectProtected(resolved, p.normalize(p.absolute(dataDirectory)));
    if (p.equals(resolved, p.normalize(p.absolute(userHome)))) {
      throw const SyncException(
        SyncFailureCode.invalidPath,
        'The user home root cannot be a sync folder.',
      );
    }
    return resolved;
  }

  void _rejectSymlinkComponents(String path) {
    final parts = p.split(path);
    var current = Directory(p.rootPrefix(path)).path;
    for (final part in parts.skip(1)) {
      current = p.join(current, part);
      if (FileSystemEntity.typeSync(current, followLinks: false) ==
          FileSystemEntityType.link) {
        throw const SyncException(
          SyncFailureCode.invalidPath,
          'Sync folder paths must not contain symbolic links.',
        );
      }
    }
  }

  void _rejectProtected(String path, String protectedRoot) {
    if (p.equals(path, p.rootPrefix(path)) || p.equals(path, protectedRoot)) {
      throw const SyncException(
        SyncFailureCode.invalidPath,
        'Filesystem root, home root, and application data cannot be sync folders.',
      );
    }
    if (p.isWithin(protectedRoot, path) || p.isWithin(path, protectedRoot)) {
      throw const SyncException(
        SyncFailureCode.invalidPath,
        'Sync folders must not overlap the home root or application data directory.',
      );
    }
  }

  /// Revalidate a previously configured path for read-only conflict scans.
  String validateExistingFolderPath(String rawPath) {
    try {
      return validate(rawPath);
    } on SyncException catch (error) {
      throw SyncException(
        error.code,
        'Configured Syncthing folder is unsafe: ${error.message}',
        retryable: error.retryable,
      );
    }
  }
}
