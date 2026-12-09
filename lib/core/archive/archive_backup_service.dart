import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

/// A local, portable backup. Paths in [files] always use POSIX separators.
class ArchiveBackupFile {
  const ArchiveBackupFile({
    required this.path,
    required this.size,
    required this.sha256,
  });

  final String path;
  final int size;
  final String sha256;

  Map<String, Object?> toJson() => {
        'path': path,
        'size': size,
        'sha256': sha256,
      };
}

/// Immutable contents of a bundle's manifest.json.
class ArchiveBackupManifest {
  ArchiveBackupManifest({
    required this.schemaVersion,
    required this.dbVersion,
    required this.createdAt,
    required this.sourceRoot,
    required List<ArchiveBackupFile> files,
  }) : files = List<ArchiveBackupFile>.unmodifiable(files);

  final int schemaVersion;
  final int dbVersion;
  final DateTime createdAt;
  final String sourceRoot;
  final List<ArchiveBackupFile> files;

  int get totalBytes => files.fold(0, (total, file) => total + file.size);

  Map<String, Object?> toJson() => {
        'schemaVersion': schemaVersion,
        'dbVersion': dbVersion,
        'createdAt': createdAt.toUtc().toIso8601String(),
        'sourceRoot': sourceRoot,
        'files': files.map((file) => file.toJson()).toList(),
      };
}

class ArchiveBackupResult {
  const ArchiveBackupResult({
    required this.bundlePath,
    required this.manifest,
  });

  final String bundlePath;
  final ArchiveBackupManifest manifest;

  Directory get bundle => Directory(bundlePath);
  int get fileCount => manifest.files.length;
  int get totalBytes => manifest.totalBytes;
}

class ArchiveRestoreResult {
  const ArchiveRestoreResult({
    required this.rootPath,
    required this.manifest,
  });

  final String rootPath;
  final ArchiveBackupManifest manifest;

  Directory get root => Directory(rootPath);
  int get fileCount => manifest.files.length;
  int get totalBytes => manifest.totalBytes;
}

class ArchiveBackupProgress {
  const ArchiveBackupProgress({
    required this.phase,
    required this.completedFiles,
    required this.totalFiles,
    required this.completedBytes,
    required this.totalBytes,
    this.currentPath,
  });

  final String phase;
  final int completedFiles;
  final int totalFiles;
  final int completedBytes;
  final int totalBytes;
  final String? currentPath;
}

typedef ArchiveBackupProgressCallback = void Function(
  ArchiveBackupProgress progress,
);

class _DigestCollector implements Sink<Digest> {
  late final Digest _value;

  Digest get value => _value;

  @override
  void add(Digest data) => _value = data;

  @override
  void close() {}
}

/// Thrown when [shouldCancel] requests cancellation. No staging tree is kept.
class ArchiveBackupCancelledException implements Exception {
  const ArchiveBackupCancelledException();

  @override
  String toString() => 'Archive backup operation cancelled';
}

/// Standalone local backup/restore. It deliberately does not open the live
/// database or import application services, avoiding integration cycles.
///
/// The caller must serialize all live-root writers for the duration of
/// [createBackup]. [snapshotDatabase] must write a self-contained SQLite
/// snapshot to its argument (including a WAL checkpoint when applicable).
/// During restore, [relocateDatabase] must write paths for [newRoot], not for
/// the database file's temporary parent. [verifyAuditChain] receives the staged
/// database file and must return false on any defect.
class ArchiveBackupService {
  ArchiveBackupService({
    required Directory liveRoot,
    required Future<File> Function(File target) snapshotDatabase,
    required Future<void> Function(
      File database,
      String oldRoot,
      String newRoot,
    ) relocateDatabase,
    required bool Function(File database) verifyAuditChain,
  })  : _liveRoot = liveRoot,
        _snapshotDatabase = snapshotDatabase,
        _relocateDatabase = relocateDatabase,
        _verifyAuditChain = verifyAuditChain;

  static const manifestName = 'manifest.json';
  static const databaseName = 'archive.sqlite3';
  static const _dataDirectories = [
    'objects',
    'packages',
    'quarantine',
    'governance',
  ];
  static const _maxManifestBytes = 16 * 1024 * 1024;
  static const _sha256Pattern = r'^[0-9a-f]{64}$';
  static final _random = Random.secure();

  final Directory _liveRoot;
  final Future<File> Function(File target) _snapshotDatabase;
  final Future<void> Function(File, String, String) _relocateDatabase;
  final bool Function(File) _verifyAuditChain;

  /// Captures a checkpointed database and the three data trees. The caller's
  /// write lock makes the resulting set a consistent point-in-time snapshot.
  Future<ArchiveBackupResult> createBackup(
    Directory destinationParent, {
    ArchiveBackupProgressCallback? progress,
    bool Function()? shouldCancel,
  }) async {
    _checkCancelled(shouldCancel);
    final source = await _existingDirectory(_liveRoot.path);
    final parent = await _existingDirectory(destinationParent.path);
    _checkCancelled(shouldCancel);
    if (_isWithin(source, parent)) {
      throw const FormatException(
          'Backup destination must be outside live root');
    }

    // Validate all included paths before invoking the checkpoint callback.
    _requireRegularFile(p.join(source, databaseName));
    final sourceFiles = <ArchiveBackupFile>[];
    for (final name in _dataDirectories) {
      final directory = Directory(p.join(source, name));
      if (FileSystemEntity.typeSync(directory.path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        sourceFiles.addAll(await _collectTree(directory));
      }
    }
    sourceFiles.sort((a, b) => a.path.compareTo(b.path));

    final createdAt = DateTime.now().toUtc();
    final destination = _unusedBundlePath(parent, createdAt);
    Directory? staging = Directory(
      '$destination.${_random.nextInt(1 << 32).toRadixString(16)}.staging',
    );
    try {
      _checkCancelled(shouldCancel);
      await staging.create();
      progress?.call(ArchiveBackupProgress(
        phase: 'snapshot',
        completedFiles: 0,
        totalFiles: sourceFiles.length + 1,
        completedBytes: 0,
        totalBytes: 0,
        currentPath: databaseName,
      ));
      final snapshot = await _snapshotDatabase(
        File(p.join(staging.path, databaseName)),
      );
      _checkCancelled(shouldCancel);
      _requireRegularFile(snapshot.path);
      if (p.normalize(p.absolute(snapshot.path)) !=
          p.normalize(p.absolute(p.join(staging.path, databaseName)))) {
        throw const FormatException('Snapshot callback returned another file');
      }
      final dbVersion = await _validateDatabase(snapshot, requireV2: false);
      final dbHash = await _hashFile(snapshot, shouldCancel: shouldCancel);
      final files = <ArchiveBackupFile>[
        ArchiveBackupFile(
          path: databaseName,
          size: await snapshot.length(),
          sha256: dbHash,
        ),
        ...sourceFiles,
      ];
      final totalBytes = files.fold(0, (total, file) => total + file.size);
      var completedBytes = 0;
      for (var index = 0; index < files.length; index++) {
        _checkCancelled(shouldCancel);
        final entry = files[index];
        if (entry.path == databaseName) {
          // The checkpoint callback already wrote this file. Copying the live
          // database here would discard the consistent snapshot.
          completedBytes += entry.size;
          continue;
        }
        final target = File(_pathWithin(staging.path, entry.path));
        final sourceFile = File(_pathWithin(source, entry.path));
        final hash = await _copyFile(
          sourceFile,
          target,
          expectedSize: entry.size,
          shouldCancel: shouldCancel,
          onBytes: (done, total) => progress?.call(ArchiveBackupProgress(
            phase: 'copying',
            completedFiles: index,
            totalFiles: files.length,
            completedBytes: completedBytes + done,
            totalBytes: totalBytes,
            currentPath: entry.path,
          )),
        );
        if (hash != entry.sha256) {
          throw const FormatException('Source changed while creating backup');
        }
        completedBytes += entry.size;
      }

      final manifest = ArchiveBackupManifest(
        schemaVersion: 1,
        dbVersion: dbVersion,
        createdAt: createdAt,
        sourceRoot: source,
        files: files,
      );
      await _writeManifest(staging, manifest);
      progress?.call(ArchiveBackupProgress(
        phase: 'verifying',
        completedFiles: files.length,
        totalFiles: files.length,
        completedBytes: totalBytes,
        totalBytes: totalBytes,
      ));
      final verified = await _readAndValidateBundle(
        staging,
        shouldCancel: shouldCancel,
        progress: progress,
      );
      if (await _validateDatabase(
            File(p.join(staging.path, databaseName)),
            requireV2: false,
          ) !=
          verified.dbVersion) {
        throw const FormatException('Snapshot database version changed');
      }
      _checkCancelled(shouldCancel);
      if (FileSystemEntity.typeSync(destination, followLinks: false) !=
          FileSystemEntityType.notFound) {
        throw const FormatException('Backup destination already exists');
      }
      await staging.rename(destination);
      staging = null;
      return ArchiveBackupResult(
        bundlePath: destination,
        manifest: verified,
      );
    } catch (_) {
      await _removeStaging(staging);
      rethrow;
    }
  }

  /// Restores only into a nonexistent directory on the destination volume.
  /// The bundle is fully validated before any bytes are copied.
  Future<ArchiveRestoreResult> restoreBackup(
    Directory bundle,
    Directory targetRoot, {
    ArchiveBackupProgressCallback? progress,
    bool Function()? shouldCancel,
  }) async {
    _checkCancelled(shouldCancel);
    final live = await _existingDirectory(_liveRoot.path);
    final bundlePath = await _existingDirectory(bundle.path);
    final target = await _freshTarget(targetRoot.path);
    _checkCancelled(shouldCancel);
    if (_isWithin(live, target)) {
      throw const FormatException('Cannot restore inside the live root');
    }

    final manifest = await _readAndValidateBundle(
      Directory(bundlePath),
      shouldCancel: shouldCancel,
      progress: progress,
    );
    await _validateDatabase(
      File(_pathWithin(bundlePath, databaseName)),
      requireV2: true,
      sourceRoot: manifest.sourceRoot,
      shouldCancel: shouldCancel,
    );
    _checkCancelled(shouldCancel);
    Directory? staging = Directory(
      '$target.${_random.nextInt(1 << 32).toRadixString(16)}.staging',
    );
    try {
      await staging.create();
      final totalBytes = manifest.totalBytes;
      var completedBytes = 0;
      for (var index = 0; index < manifest.files.length; index++) {
        _checkCancelled(shouldCancel);
        final entry = manifest.files[index];
        final hash = await _copyFile(
          File(_pathWithin(bundlePath, entry.path)),
          File(_pathWithin(staging.path, entry.path)),
          expectedSize: entry.size,
          expectedHash: entry.sha256,
          shouldCancel: shouldCancel,
          onBytes: (done, total) => progress?.call(ArchiveBackupProgress(
            phase: 'copying',
            completedFiles: index,
            totalFiles: manifest.files.length,
            completedBytes: completedBytes + done,
            totalBytes: totalBytes,
            currentPath: entry.path,
          )),
        );
        if (hash != entry.sha256) {
          throw const FormatException('Bundle changed while restoring');
        }
        completedBytes += entry.size;
      }
      await _copyFile(
        File(p.join(bundlePath, manifestName)),
        File(p.join(staging.path, manifestName)),
        shouldCancel: shouldCancel,
      );

      progress?.call(ArchiveBackupProgress(
        phase: 'relocating',
        completedFiles: manifest.files.length,
        totalFiles: manifest.files.length,
        completedBytes: totalBytes,
        totalBytes: totalBytes,
      ));
      _checkCancelled(shouldCancel);
      await _relocateDatabase(
        File(p.join(staging.path, databaseName)),
        manifest.sourceRoot,
        target,
      );
      _checkCancelled(shouldCancel);
      if (await _validateDatabase(
            File(p.join(staging.path, databaseName)),
            requireV2: true,
            sourceRoot: target,
            shouldCancel: shouldCancel,
          ) !=
          manifest.dbVersion) {
        throw const FormatException('Relocation changed the database version');
      }
      _checkCancelled(shouldCancel);
      if (!_verifyAuditChain(File(p.join(staging.path, databaseName)))) {
        throw const FormatException('Archive audit chain verification failed');
      }

      // Relocation may edit package files, but must not add unlisted files or
      // modify the CAS payloads. The relocated database is checked above.
      final stagedFiles = await _collectTree(staging, relativeTo: staging.path);
      final expected = {
        for (final file in manifest.files)
          if (file.path != databaseName) file.path: file,
      };
      final actual = {
        for (final file in stagedFiles)
          if (file.path != databaseName && file.path != manifestName) file.path,
      };
      if (actual.length != expected.length ||
          actual.any((path) => !expected.containsKey(path))) {
        throw const FormatException(
            'Relocation produced missing or extra files');
      }
      for (final entry in expected.values) {
        _checkCancelled(shouldCancel);
        if (await _hashFile(File(_pathWithin(staging.path, entry.path)),
                shouldCancel: shouldCancel) !=
            entry.sha256) {
          throw const FormatException('Relocation modified archived content');
        }
      }
      _checkCancelled(shouldCancel);
      if (FileSystemEntity.typeSync(target, followLinks: false) !=
          FileSystemEntityType.notFound) {
        throw const FormatException('Restore target already exists');
      }
      await staging.rename(target);
      staging = null;
      return ArchiveRestoreResult(rootPath: target, manifest: manifest);
    } catch (_) {
      await _removeStaging(staging);
      rethrow;
    }
  }

  Future<ArchiveBackupManifest> _readAndValidateBundle(
    Directory bundle, {
    required bool Function()? shouldCancel,
    ArchiveBackupProgressCallback? progress,
  }) async {
    final manifestFile = File(p.join(bundle.path, manifestName));
    _requireRegularFile(manifestFile.path);
    final builder = BytesBuilder(copy: false);
    await for (final chunk in manifestFile.openRead(0, _maxManifestBytes + 1)) {
      builder.add(chunk);
      if (builder.length > _maxManifestBytes) {
        throw const FormatException('Backup manifest is too large');
      }
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(builder.takeBytes()));
    } on FormatException {
      throw const FormatException('Invalid backup manifest JSON');
    }
    final manifest = _parseManifest(decoded);
    final entries = {for (final file in manifest.files) file.path: file};
    final expectedDirectories = <String>{};
    for (final path in entries.keys) {
      final parts = p.posix.split(path);
      for (var index = 1; index < parts.length; index++) {
        expectedDirectories.add(p.posix.joinAll(parts.take(index)));
      }
    }
    final files = await _collectTree(bundle, relativeTo: bundle.path);
    final actualFiles = {
      for (final file in files)
        if (file.path != manifestName) file.path,
    };
    if (actualFiles.length != entries.length ||
        actualFiles.any((path) => !entries.containsKey(path))) {
      throw const FormatException('Backup has missing or extra files');
    }
    final actualDirectories = <String>{};
    await for (final entity
        in bundle.list(recursive: true, followLinks: false)) {
      _checkCancelled(shouldCancel);
      if (await FileSystemEntity.type(entity.path, followLinks: false) ==
          FileSystemEntityType.directory) {
        actualDirectories.add(_relativePath(bundle.path, entity.path));
      }
    }
    if (actualDirectories.length != expectedDirectories.length ||
        actualDirectories.any((path) => !expectedDirectories.contains(path))) {
      throw const FormatException('Backup has missing or extra directories');
    }
    var done = 0;
    for (final entry in manifest.files) {
      _checkCancelled(shouldCancel);
      final file = File(_pathWithin(bundle.path, entry.path));
      if (await file.length() != entry.size ||
          await _hashFile(file, shouldCancel: shouldCancel) != entry.sha256) {
        throw FormatException('Backup hash or size mismatch: ${entry.path}');
      }
      done++;
      progress?.call(ArchiveBackupProgress(
        phase: 'verifying',
        completedFiles: done,
        totalFiles: manifest.files.length,
        completedBytes: manifest.files
            .take(done)
            .fold(0, (total, file) => total + file.size),
        totalBytes: manifest.totalBytes,
        currentPath: entry.path,
      ));
    }
    return manifest;
  }

  ArchiveBackupManifest _parseManifest(Object? value) {
    if (value is! Map<String, dynamic>) {
      throw const FormatException('Backup manifest must be an object');
    }
    const keys = {
      'schemaVersion',
      'dbVersion',
      'createdAt',
      'sourceRoot',
      'files',
    };
    if (value.length != keys.length || !keys.containsAll(value.keys)) {
      throw const FormatException('Invalid backup manifest fields');
    }
    if (value['schemaVersion'] is! int || value['schemaVersion'] != 1) {
      throw const FormatException('Unsupported backup schema version');
    }
    final dbVersion = value['dbVersion'];
    if (dbVersion is! int || dbVersion < 0) {
      throw const FormatException('Invalid backup database version');
    }
    final createdAt = DateTime.tryParse(value['createdAt'] as String? ?? '');
    if (createdAt == null || !createdAt.isUtc) {
      throw const FormatException('Invalid backup creation time');
    }
    final sourceRoot = value['sourceRoot'];
    if (sourceRoot is! String ||
        sourceRoot.isEmpty ||
        sourceRoot.contains('\u0000') ||
        !p.isAbsolute(sourceRoot) ||
        p.normalize(sourceRoot) != sourceRoot) {
      throw const FormatException('Invalid backup source root');
    }
    if (value['files'] is! List) {
      throw const FormatException('Invalid backup file list');
    }
    final files = <ArchiveBackupFile>[];
    final paths = <String>{};
    var hasDatabase = false;
    for (final item in value['files'] as List) {
      if (item is! Map<String, dynamic> ||
          item.length != 3 ||
          !item.containsKey('path') ||
          !item.containsKey('size') ||
          !item.containsKey('sha256')) {
        throw const FormatException('Invalid backup file entry');
      }
      final path = _safeRelativePath(item['path'] as String? ?? '');
      final size = item['size'];
      final hash = item['sha256'];
      if (size is! int || size < 0) {
        throw const FormatException('Invalid backup file size');
      }
      if (hash is! String || !RegExp(_sha256Pattern).hasMatch(hash)) {
        throw const FormatException('Invalid backup file hash');
      }
      if (path != databaseName &&
          !_dataDirectories.any((name) => path.startsWith('$name/'))) {
        throw const FormatException('Backup contains an unrelated path');
      }
      if (!paths.add(path)) {
        throw const FormatException('Duplicate backup file path');
      }
      if (path == databaseName) {
        hasDatabase = true;
      }
      files.add(ArchiveBackupFile(path: path, size: size, sha256: hash));
    }
    if (!hasDatabase) {
      throw const FormatException('Backup database is missing from manifest');
    }
    files.sort((a, b) => a.path.compareTo(b.path));
    return ArchiveBackupManifest(
      schemaVersion: 1,
      dbVersion: dbVersion,
      createdAt: createdAt,
      sourceRoot: sourceRoot,
      files: files,
    );
  }

  Future<int> _validateDatabase(
    File database, {
    required bool requireV2,
    String? sourceRoot,
    bool Function()? shouldCancel,
  }) async {
    _requireRegularFile(database.path);
    Database? db;
    try {
      db = sqlite3.open(database.path, mode: OpenMode.readOnly);
      final check = db.select('PRAGMA quick_check');
      if (check.length != 1 ||
          check.single.values.length != 1 ||
          check.single.values.single != 'ok') {
        throw const FormatException('SQLite quick_check failed');
      }
      if (db.select('PRAGMA foreign_key_check').isNotEmpty) {
        throw const FormatException('SQLite foreign_key_check failed');
      }
      final version =
          db.select('PRAGMA user_version').single.values.single as int;
      if (requireV2 && (version < 2 || version > 7)) {
        throw const FormatException(
            'Archive database user_version must be between 2 and 7');
      }
      if (sourceRoot != null) {
        final packages = db.select(
          'SELECT root_path, manifest_path FROM archive_packages',
        );
        for (final row in packages) {
          final root = row.values[0];
          final manifest = row.values[1];
          if (root is! String ||
              manifest is! String ||
              !p.isAbsolute(root) ||
              !p.isAbsolute(manifest) ||
              !_isWithin(sourceRoot, p.normalize(root)) ||
              !_isWithin(sourceRoot, p.normalize(manifest))) {
            throw const FormatException('Invalid stored package path');
          }
        }
        final bitstreams =
            db.select('SELECT object_key, sha256, size FROM bitstreams');
        final hashes = <String, Future<String>>{};
        for (final row in bitstreams) {
          final key = row.values[0];
          final hash = row.values[1];
          final size = row.values[2];
          if (key is! String ||
              hash is! String ||
              !RegExp(_sha256Pattern).hasMatch(hash) ||
              size is! int ||
              size < 0) {
            throw const FormatException('Invalid bitstream metadata');
          }
          final expected =
              'objects/${hash.substring(0, 2)}/${hash.substring(2, 4)}/$hash';
          if (key != expected) {
            throw FormatException('Invalid CAS object path: $key');
          }
          final actualHash = hashes.putIfAbsent(
            key,
            () => _hashFile(
              File(_pathWithin(database.parent.path, key)),
              shouldCancel: shouldCancel,
            ),
          );
          final object = File(_pathWithin(database.parent.path, key));
          if (await actualHash != hash || await object.length() != size) {
            throw const FormatException('CAS object does not match bitstream');
          }
        }
      }
      return version;
    } on SqliteException catch (error) {
      throw FormatException('SQLite validation failed: $error');
    } finally {
      db?.dispose();
    }
  }

  Future<List<ArchiveBackupFile>> _collectTree(
    Directory root, {
    String? relativeTo,
  }) async {
    _requireDirectoryWithoutLinks(root.path);
    final base = relativeTo ?? root.parent.path;
    final files = <ArchiveBackupFile>[];
    await for (final entity in root.list(followLinks: false)) {
      final type = await FileSystemEntity.type(entity.path, followLinks: false);
      if (type == FileSystemEntityType.link) {
        throw const FormatException('Symbolic links are not allowed');
      }
      if (type == FileSystemEntityType.directory) {
        files.addAll(await _collectTree(
          Directory(entity.path),
          relativeTo: base,
        ));
      } else if (type == FileSystemEntityType.file) {
        final file = File(entity.path);
        files.add(ArchiveBackupFile(
          path: _relativePath(base, file.path),
          size: await file.length(),
          sha256: await _hashFile(file),
        ));
      } else {
        throw const FormatException('Unsupported filesystem entity');
      }
    }
    return files;
  }

  Future<String> _copyFile(
    File source,
    File target, {
    int? expectedSize,
    String? expectedHash,
    required bool Function()? shouldCancel,
    void Function(int done, int total)? onBytes,
  }) async {
    _requireRegularFile(source.path);
    final before = await source.stat();
    if (expectedSize != null && before.size != expectedSize) {
      throw const FormatException('File size changed before copy');
    }
    await target.parent.create(recursive: true);
    final digest = _DigestCollector();
    final hashSink = sha256.startChunkedConversion(digest);
    var bytes = 0;
    final output = target.openWrite();
    try {
      await for (final chunk in source.openRead()) {
        _checkCancelled(shouldCancel);
        hashSink.add(chunk);
        output.add(chunk);
        bytes += chunk.length;
        onBytes?.call(bytes, before.size);
      }
      await output.flush();
    } finally {
      await output.close();
    }
    final after = await source.stat();
    hashSink.close();
    final hash = digest.value.toString();
    if (bytes != before.size ||
        bytes != after.size ||
        before.modified != after.modified ||
        (expectedSize != null && bytes != expectedSize) ||
        (expectedHash != null && hash != expectedHash)) {
      throw const FormatException('File changed while copying');
    }
    return hash;
  }

  Future<String> _hashFile(
    File file, {
    bool Function()? shouldCancel,
  }) async {
    _requireRegularFile(file.path);
    final digest = _DigestCollector();
    final hashSink = sha256.startChunkedConversion(digest);
    await for (final chunk in file.openRead()) {
      _checkCancelled(shouldCancel);
      hashSink.add(chunk);
    }
    hashSink.close();
    return digest.value.toString();
  }

  Future<void> _writeManifest(
    Directory staging,
    ArchiveBackupManifest manifest,
  ) async {
    final file = File(p.join(staging.path, manifestName));
    final output = file.openWrite();
    try {
      output.write(
          '${const JsonEncoder.withIndent('  ').convert(manifest.toJson())}\n');
      await output.flush();
    } finally {
      await output.close();
    }
  }

  Future<String> _existingDirectory(String path) async {
    final absolute = p.normalize(p.absolute(path));
    _rejectSymlinkAncestors(absolute);
    if (await FileSystemEntity.type(absolute, followLinks: false) !=
        FileSystemEntityType.directory) {
      throw FileSystemException('Directory does not exist', absolute);
    }
    return Directory(absolute).resolveSymbolicLinks();
  }

  Future<String> _freshTarget(String path) async {
    final absolute = p.normalize(p.absolute(path));
    final parent = await _existingDirectory(p.dirname(absolute));
    final target = p.join(parent, p.basename(absolute));
    if (target == parent ||
        await FileSystemEntity.type(target, followLinks: false) !=
            FileSystemEntityType.notFound) {
      throw const FormatException('Restore target must not exist');
    }
    return target;
  }

  void _rejectSymlinkAncestors(String path) {
    final parts = p.split(path);
    var current = p.rootPrefix(path);
    for (final part in parts.skip(1)) {
      current = p.join(current, part);
      if (FileSystemEntity.typeSync(current, followLinks: false) ==
          FileSystemEntityType.link) {
        throw const FormatException('Symbolic links are not allowed');
      }
    }
  }

  void _requireDirectoryWithoutLinks(String path) {
    final absolute = p.normalize(p.absolute(path));
    _rejectSymlinkAncestors(absolute);
    if (FileSystemEntity.typeSync(absolute, followLinks: false) !=
        FileSystemEntityType.directory) {
      throw FileSystemException('Directory does not exist', absolute);
    }
  }

  void _requireRegularFile(String path) {
    final absolute = p.normalize(p.absolute(path));
    _rejectSymlinkAncestors(absolute);
    if (FileSystemEntity.typeSync(absolute, followLinks: false) !=
        FileSystemEntityType.file) {
      throw FileSystemException('Regular file does not exist', absolute);
    }
  }

  String _safeRelativePath(String value) {
    if (value.isEmpty ||
        value.contains('\u0000') ||
        value.contains('\\') ||
        p.posix.isAbsolute(value) ||
        RegExp(r'^[A-Za-z]:').hasMatch(value)) {
      throw const FormatException('Invalid relative path');
    }
    final normalized = p.posix.normalize(value);
    if (normalized != value ||
        normalized == '.' ||
        normalized == '..' ||
        normalized.startsWith('../') ||
        p.posix.split(normalized).any((part) => part.isEmpty || part == '.')) {
      throw const FormatException('Path traversal is not allowed');
    }
    return normalized;
  }

  String _pathWithin(String root, String relative) {
    final safe = _safeRelativePath(relative);
    final target = p.normalize(p.joinAll([root, ...p.posix.split(safe)]));
    if (!p.isWithin(p.normalize(root), target)) {
      throw const FormatException('Path escapes root');
    }
    return target;
  }

  String _relativePath(String root, String path) {
    final relative = p.relative(path, from: root);
    return p.posix.joinAll(p.split(relative));
  }

  bool _isWithin(String root, String target) =>
      p.equals(root, target) || p.isWithin(root, target);

  String _unusedBundlePath(String parent, DateTime timestamp) {
    final prefix =
        'archive7-backup-${timestamp.toIso8601String().replaceAll(':', '-')}';
    var suffix = 0;
    while (true) {
      final name = suffix == 0 ? prefix : '$prefix-$suffix';
      final path = p.join(parent, name);
      if (FileSystemEntity.typeSync(path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        suffix++;
        continue;
      }
      return path;
    }
  }

  void _checkCancelled(bool Function()? shouldCancel) {
    if (shouldCancel?.call() ?? false) {
      throw const ArchiveBackupCancelledException();
    }
  }

  Future<void> _removeStaging(Directory? staging) async {
    if (staging == null || !await staging.exists()) return;
    try {
      await staging.delete(recursive: true);
    } on FileSystemException {
      // Preserve the operation's original error. The staging name is private
      // to this invocation and is never published as a completed backup.
    }
  }
}
