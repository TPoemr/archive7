import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:path/path.dart' as p;

import '../sync_backend.dart';
import '../sync_center_state.dart';
import 'seafile_client.dart';
import 'seafile_models.dart';

class SeafileTransferHandle {
  SeafileTransferHandle(this.control);

  final SeafileRequestControl control;
  final Set<File> temporaryFiles = {};
  IOSink? sink;

  void register(File file) => temporaryFiles.add(file);

  Future<void> cancel() async {
    control.cancel();
    try {
      await sink?.close();
    } catch (_) {
      // The sync round performs final cleanup and reports cancellation.
    }
    sink = null;
    await _cleanup();
  }

  Future<void> cleanup() async {
    try {
      await sink?.close();
    } catch (_) {}
    sink = null;
    await _cleanup();
  }

  Future<void> _cleanup() async {
    for (final file in temporaryFiles.toList()) {
      try {
        if (await file.exists()) await file.delete();
      } catch (_) {}
    }
    temporaryFiles.clear();
  }
}

class SeafileFolderSyncResult {
  const SeafileFolderSyncResult({
    required this.snapshot,
    required this.localBytes,
    required this.remoteBytes,
    required this.conflicts,
    required this.syncedAt,
  });

  final SeafileSnapshot snapshot;
  final int localBytes;
  final int remoteBytes;
  final List<SyncConflict> conflicts;
  final DateTime syncedAt;
}

class SeafileSyncEngine {
  const SeafileSyncEngine();

  static const chunkSize = 64 * 1024;

  Future<String> validateAndCreateLocalRoot(String rawPath) async {
    if (rawPath.trim().isEmpty) {
      throw const SyncException(SyncFailureCode.invalidPath, '请选择本地同步目录');
    }
    final root = p.normalize(p.absolute(rawPath.trim()));
    final home =
        Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'];
    if (p.equals(root, p.rootPrefix(root)) ||
        (home != null && p.equals(p.normalize(home), root)) ||
        p.equals(p.normalize(Directory.systemTemp.path), root)) {
      throw const SyncException(
          SyncFailureCode.invalidPath, '不能使用文件系统、用户或临时目录根作为同步目录');
    }
    await _assertNoLinks(root);
    if (await FileSystemEntity.type(root, followLinks: false) ==
        FileSystemEntityType.notFound) {
      await Directory(root).create(recursive: true);
    }
    await _assertNoLinks(root);
    if (await FileSystemEntity.type(root, followLinks: false) !=
        FileSystemEntityType.directory) {
      throw const SyncException(SyncFailureCode.invalidPath, '本地同步路径不是目录');
    }
    return root;
  }

  Future<SeafileManifest> scanLocal(
    String root,
    SeafileRequestControl control, {
    SeafileManifest? previous,
  }) async {
    await _assertRoot(root);
    final manifest = <String, SeafileEntry>{};
    final pending = <Directory>[Directory(root)];
    while (pending.isNotEmpty) {
      control.checkCancelled();
      final directory = pending.removeLast();
      await for (final entity in directory.list(followLinks: false)) {
        control.checkCancelled();
        final relative = p
            .relative(entity.path, from: root)
            .replaceAll(Platform.pathSeparator, '/');
        if (!isSafeRelativeSyncPath(relative) ||
            isInternalSyncName(p.basename(entity.path))) {
          continue;
        }
        final type =
            await FileSystemEntity.type(entity.path, followLinks: false);
        if (type == FileSystemEntityType.link) {
          throw const SyncException(SyncFailureCode.invalidPath, '同步目录内禁止符号链接');
        }
        if (type == FileSystemEntityType.directory) {
          manifest[relative] =
              SeafileEntry(path: relative, kind: SeafileEntryKind.directory);
          pending.add(Directory(entity.path));
        } else if (type == FileSystemEntityType.file) {
          final file = File(entity.path);
          final before = await file.stat();
          final old = previous?[relative];
          String? digest;
          if (old?.hash != null &&
              old?.size == before.size &&
              old?.modified == before.modified.microsecondsSinceEpoch) {
            digest = old!.hash;
          } else {
            final hasher = _Sha256Digest();
            await for (final chunk in file.openRead()) {
              control.checkCancelled();
              hasher.add(chunk);
            }
            digest = hasher.finish();
          }
          final after = await file.stat();
          if (before.size != after.size || before.modified != after.modified) {
            throw const SyncException(
              SyncFailureCode.conflict,
              '文件在扫描期间发生变化，请等待下一轮同步',
              retryable: true,
            );
          }
          manifest[relative] = SeafileEntry(
            path: relative,
            kind: SeafileEntryKind.file,
            size: after.size,
            hash: digest,
            modified: after.modified.microsecondsSinceEpoch,
          );
        } else {
          throw const SyncException(
              SyncFailureCode.unsupported, '同步目录包含不支持的文件类型');
        }
      }
    }
    return manifest;
  }

  Future<SeafileManifest> scanRemote(
    SeafileClient client,
    String repoId,
    String remoteRoot,
    SeafileRequestControl control, {
    SeafileManifest? previous,
  }) async {
    final manifest = <String, SeafileEntry>{};
    final pending = <String>[''];
    final visited = <String>{};
    while (pending.isNotEmpty) {
      control.checkCancelled();
      final relativeDirectory = pending.removeLast();
      if (!visited.add(relativeDirectory)) continue;
      final remoteDirectory = _remoteJoin(remoteRoot, relativeDirectory);
      final children = await client.listDirectory(repoId, remoteDirectory);
      for (final child in children) {
        if (isInternalSyncName(child.name)) continue;
        final relative = _relativeJoin(relativeDirectory, child.name);
        manifest[relative] = SeafileEntry(
          path: relative,
          kind: child.kind,
          size: child.size,
          hash: child.hash,
          version: child.version,
        );
        if (child.kind == SeafileEntryKind.directory) {
          pending.add(relative);
        } else if (child.hash == null) {
          final old = previous?[relative];
          if (old?.hash != null &&
              old?.version != null &&
              old?.size == child.size &&
              old?.version == child.version) {
            manifest[relative] = SeafileEntry(
              path: relative,
              kind: child.kind,
              size: child.size,
              hash: old!.hash,
              version: child.version,
            );
            continue;
          }
          // Not every Seafile version exposes a content hash in dir listings.
          // Stream the bytes to SHA256 rather than guessing from size/mtime.
          final hash = await client.hashRemoteFile(
              repoId, _remoteJoin(remoteRoot, relative));
          manifest[relative] = SeafileEntry(
            path: relative,
            kind: child.kind,
            size: child.size,
            hash: hash,
            version: child.version,
          );
        }
      }
    }
    return manifest;
  }

  Future<void> ensureRemoteDirectory(
    SeafileClient client,
    String repoId,
    String path,
    SeafileRequestControl control,
  ) async {
    var current = '';
    for (final part in _pathParts(path)) {
      control.checkCancelled();
      final children = await client.listDirectory(repoId, current);
      final existing = children.where((child) => child.name == part).toList();
      if (existing.isNotEmpty) {
        if (existing.first.kind != SeafileEntryKind.directory) {
          throw const SyncException(SyncFailureCode.invalidPath, '远端同步路径被文件占用');
        }
      } else {
        await client.mkdir(repoId, current, part);
      }
      current = current.isEmpty ? part : '$current/$part';
    }
  }

  Future<SeafileFolderSyncResult> synchronize({
    required SyncFolder folder,
    required SeafileSnapshot snapshot,
    required SeafileClient client,
    required SeafileTransferHandle Function(SyncTransfer transfer)
        startTransfer,
    required void Function(String transferId) finishTransfer,
    required void Function(int transferred, int bytesPerSecond) onProgress,
    required void Function(SyncConflict conflict) onConflict,
  }) async {
    final control = client.control;
    final root = await validateAndCreateLocalRoot(folder.localPath);
    // Both manifests must finish before any delete can be planned. In
    // particular, a failed listing can never be interpreted as an empty repo.
    final local = await scanLocal(root, control, previous: snapshot.local);
    final remote = await scanRemote(
        client, folder.remoteRepoId, folder.remotePath, control,
        previous: snapshot.remote);
    final plan = _plan(snapshot, local, remote, folder.id, onConflict);

    for (final action in plan) {
      control.checkCancelled();
      switch (action.kind) {
        case _ActionKind.mkdirLocal:
          await _ensureLocalDirectory(root, action.path);
        case _ActionKind.mkdirRemote:
          await client.mkdir(
            folder.remoteRepoId,
            parentRemotePath(_remoteJoin(folder.remotePath, action.path)),
            baseRemotePath(action.path),
          );
        case _ActionKind.upload:
          await _upload(
              client, folder, root, action, local, startTransfer, onProgress);
        case _ActionKind.download:
          await _download(
              client, folder, root, action, local, startTransfer, onProgress);
        case _ActionKind.downloadConflict:
          await _download(
              client, folder, root, action, local, startTransfer, onProgress);
        case _ActionKind.downloadConflictDirectory:
          await _downloadConflictDirectory(
              client, folder, root, action, remote, startTransfer, onProgress);
        case _ActionKind.deleteLocalFile:
          await _deleteLocalFile(root, action.path);
        case _ActionKind.deleteRemoteFile:
          await client.delete(
              folder.remoteRepoId, _remoteJoin(folder.remotePath, action.path),
              directory: false);
        case _ActionKind.deleteLocalDirectory:
          try {
            await Directory(_localPath(root, action.path)).delete();
          } on FileSystemException catch (error) {
            if (error.osError?.errorCode != 39 &&
                !error.message.contains('not empty')) {
              rethrow;
            }
          }
        case _ActionKind.deleteRemoteDirectory:
          await client.delete(
              folder.remoteRepoId, _remoteJoin(folder.remotePath, action.path),
              directory: true);
      }
    }

    // Confirm what actually happened, including server-side rename/replace
    // behavior, before committing the next deletion baseline.
    final confirmedLocal = await scanLocal(root, control, previous: local);
    final confirmedRemote = await scanRemote(
        client, folder.remoteRepoId, folder.remotePath, control,
        previous: remote);
    snapshot
      ..local.clear()
      ..local.addAll(confirmedLocal)
      ..remote.clear()
      ..remote.addAll(confirmedRemote);
    return SeafileFolderSyncResult(
      snapshot: snapshot,
      localBytes: _fileBytes(confirmedLocal),
      remoteBytes: _fileBytes(confirmedRemote),
      conflicts: snapshot.conflicts.values
          .map((item) => SyncConflict(
                id: '${folder.id}:${item.path}',
                folderId: folder.id,
                path: item.path,
                detectedAt: item.detectedAt,
              ))
          .toList(growable: false),
      syncedAt: DateTime.now(),
    );
  }

  List<_SyncAction> _plan(
    SeafileSnapshot snapshot,
    SeafileManifest local,
    SeafileManifest remote,
    String folderId,
    void Function(SyncConflict) onConflict,
  ) {
    final makeDirectories = <_SyncAction>[];
    final transfers = <_SyncAction>[];
    final deleteFiles = <_SyncAction>[];
    final deleteDirectories = <_SyncAction>[];
    final localFileDeletes = <String>{};
    final remoteFileDeletes = <String>{};
    final filePaths = <String>{
      ...snapshot.local.entries
          .where((entry) => entry.value.isFile)
          .map((entry) => entry.key),
      ...snapshot.remote.entries
          .where((entry) => entry.value.isFile)
          .map((entry) => entry.key),
      ...local.entries
          .where((entry) => entry.value.isFile)
          .map((entry) => entry.key),
      ...remote.entries
          .where((entry) => entry.value.isFile)
          .map((entry) => entry.key),
    }.toList()
      ..sort();

    for (final path in filePaths) {
      final beforeLocal = snapshot.local[path];
      final beforeRemote = snapshot.remote[path];
      final nowLocal = local[path];
      final nowRemote = remote[path];
      if (snapshot.blocked.contains(path)) continue;
      final localFile = nowLocal?.isFile == true ? nowLocal : null;
      final remoteFile = nowRemote?.isFile == true ? nowRemote : null;
      final beforeLocalFile = beforeLocal?.isFile == true ? beforeLocal : null;
      final beforeRemoteFile =
          beforeRemote?.isFile == true ? beforeRemote : null;
      _SyncAction? action;

      if (localFile != null && remoteFile != null) {
        if (sameSeafileFile(localFile, remoteFile)) {
          action = null;
        } else if (beforeLocalFile == null || beforeRemoteFile == null) {
          action = _conflict(
              path, localFile, remoteFile, snapshot, folderId, onConflict);
        } else {
          final localChanged = !sameSeafileFile(localFile, beforeLocalFile);
          final remoteChanged = !sameSeafileFile(remoteFile, beforeRemoteFile);
          if (localChanged && remoteChanged) {
            action = _conflict(
                path, localFile, remoteFile, snapshot, folderId, onConflict);
          } else if (localChanged) {
            action = _SyncAction(_ActionKind.upload, path, remote: remoteFile);
          } else if (remoteChanged) {
            action =
                _SyncAction(_ActionKind.download, path, remote: remoteFile);
          }
        }
      } else if (localFile != null) {
        if (beforeLocalFile == null && beforeRemoteFile == null) {
          action = _SyncAction(_ActionKind.upload, path, remote: remoteFile);
        } else if (beforeLocalFile != null &&
            beforeRemoteFile == null &&
            sameSeafileFile(localFile, beforeLocalFile)) {
          action = _SyncAction(_ActionKind.deleteLocalFile, path);
          localFileDeletes.add(path);
        } else if (beforeLocalFile != null &&
            beforeRemoteFile != null &&
            sameSeafileFile(localFile, beforeLocalFile)) {
          action = _SyncAction(_ActionKind.deleteLocalFile, path);
          localFileDeletes.add(path);
        } else {
          snapshot.blocked.add(path);
          _recordConflict(path, snapshot, folderId, onConflict);
        }
      } else if (remoteFile != null) {
        if (beforeLocalFile != null &&
            beforeRemoteFile != null &&
            sameSeafileFile(remoteFile, beforeRemoteFile)) {
          action = _SyncAction(_ActionKind.deleteRemoteFile, path);
          remoteFileDeletes.add(path);
        } else if (beforeLocalFile != null &&
            beforeRemoteFile == null &&
            snapshot.blocked.contains(path)) {
          action = null;
        } else if (beforeLocalFile != null && beforeRemoteFile == null) {
          // The user deleted locally, then recreated/changed the file remotely.
          action = _conflict(
              path, localFile, remoteFile, snapshot, folderId, onConflict);
          snapshot.blocked.add(path);
        } else {
          action = _SyncAction(_ActionKind.download, path, remote: remoteFile);
        }
      }

      if (action != null) {
        if (action.kind == _ActionKind.upload ||
            action.kind == _ActionKind.download ||
            action.kind == _ActionKind.downloadConflict) {
          transfers.add(action);
        } else {
          deleteFiles.add(action);
        }
      }
      _updateBaseline(snapshot, path, nowLocal, nowRemote);
    }

    final directoryPaths = <String>{
      ...snapshot.local.entries
          .where((entry) => !entry.value.isFile)
          .map((entry) => entry.key),
      ...snapshot.remote.entries
          .where((entry) => !entry.value.isFile)
          .map((entry) => entry.key),
      ...local.entries
          .where((entry) => !entry.value.isFile)
          .map((entry) => entry.key),
      ...remote.entries
          .where((entry) => !entry.value.isFile)
          .map((entry) => entry.key),
    }.where((path) => path.isNotEmpty).toList()
      ..sort((left, right) {
        final depth = pathDepth(left).compareTo(pathDepth(right));
        return depth != 0 ? depth : left.compareTo(right);
      });

    for (final path in directoryPaths) {
      if (snapshot.blocked.contains(path)) continue;
      final beforeLocal = snapshot.local[path];
      final beforeRemote = snapshot.remote[path];
      final nowLocal = local[path];
      final nowRemote = remote[path];
      final localDir = nowLocal?.kind == SeafileEntryKind.directory;
      final remoteDir = nowRemote?.kind == SeafileEntryKind.directory;
      if (localDir && remoteDir) {
        // Already represented by its children.
      } else if (localDir && !remoteDir) {
        if (beforeLocal?.kind == SeafileEntryKind.directory &&
            beforeRemote?.kind == SeafileEntryKind.directory) {
          if (_hasRemainingFiles(local, path, localFileDeletes)) {
            snapshot.blocked.add(path);
            _recordConflict(path, snapshot, folderId, onConflict);
          } else {
            deleteDirectories
                .add(_SyncAction(_ActionKind.deleteLocalDirectory, path));
          }
        } else if (beforeLocal?.kind != SeafileEntryKind.directory) {
          makeDirectories.add(_SyncAction(_ActionKind.mkdirRemote, path));
        } else {
          snapshot.blocked.add(path);
          _recordConflict(path, snapshot, folderId, onConflict);
        }
      } else if (!localDir && remoteDir) {
        if (beforeLocal?.kind == SeafileEntryKind.directory &&
            beforeRemote?.kind == SeafileEntryKind.directory) {
          if (_hasRemainingFiles(remote, path, remoteFileDeletes)) {
            snapshot.blocked.add(path);
            _recordConflict(path, snapshot, folderId, onConflict);
          } else {
            deleteDirectories
                .add(_SyncAction(_ActionKind.deleteLocalDirectory, path));
          }
        } else if (beforeRemote?.kind != SeafileEntryKind.directory) {
          makeDirectories.add(_SyncAction(_ActionKind.mkdirLocal, path));
        } else {
          snapshot.blocked.add(path);
          _recordConflict(path, snapshot, folderId, onConflict);
        }
      } else if (localDir && nowRemote?.isFile == true) {
        final conflictPath = _conflictName(path, p.extension(path));
        transfers.add(_SyncAction(
          _ActionKind.downloadConflict,
          conflictPath,
          sourcePath: path,
          remote: nowRemote,
        ));
        snapshot.blocked.add(path);
        _recordConflict(path, snapshot, folderId, onConflict);
      } else if (remoteDir && nowLocal?.isFile == true) {
        transfers.add(_SyncAction(
          _ActionKind.downloadConflictDirectory,
          _conflictName(path, ''),
          sourcePath: path,
        ));
        snapshot.blocked.add(path);
        _recordConflict(path, snapshot, folderId, onConflict);
      }
      _updateBaseline(snapshot, path, nowLocal, nowRemote);
    }

    deleteDirectories.sort(
        (left, right) => pathDepth(right.path).compareTo(pathDepth(left.path)));
    return [
      ...makeDirectories,
      ...transfers,
      ...deleteFiles,
      ...deleteDirectories
    ];
  }

  void _updateBaseline(
    SeafileSnapshot snapshot,
    String path,
    SeafileEntry? local,
    SeafileEntry? remote,
  ) {
    if (local == null) {
      snapshot.local.remove(path);
    } else {
      snapshot.local[path] = local;
    }
    if (remote == null) {
      snapshot.remote.remove(path);
    } else {
      snapshot.remote[path] = remote;
    }
  }

  _SyncAction _conflict(
    String path,
    SeafileEntry? localFile,
    SeafileEntry remoteFile,
    SeafileSnapshot snapshot,
    String folderId,
    void Function(SyncConflict) onConflict,
  ) {
    final conflictPath = _conflictName(path, p.extension(path));
    _recordConflict(path, snapshot, folderId, onConflict);
    if (localFile == null) snapshot.blocked.add(path);
    return _SyncAction(
      _ActionKind.downloadConflict,
      conflictPath,
      sourcePath: path,
      remote: remoteFile,
    );
  }

  void _recordConflict(
    String path,
    SeafileSnapshot snapshot,
    String folderId,
    void Function(SyncConflict) onConflict,
  ) {
    final detectedAt = DateTime.now();
    snapshot.conflicts.putIfAbsent(
      path,
      () => SeafileConflictRecord(path: path, detectedAt: detectedAt),
    );
    onConflict(SyncConflict(
      id: '$folderId:$path',
      folderId: folderId,
      path: path,
      detectedAt: snapshot.conflicts[path]!.detectedAt,
    ));
  }

  Future<void> _upload(
    SeafileClient client,
    SyncFolder folder,
    String root,
    _SyncAction action,
    SeafileManifest local,
    SeafileTransferHandle Function(SyncTransfer) startTransfer,
    void Function(int, int) onProgress,
  ) async {
    final transfer = SyncTransfer(
      id: _transferId(),
      folderId: folder.id,
      fileName: action.path,
      direction: SyncDirection.upload,
      totalBytes: local[action.path]?.size ?? 0,
    );
    final handle = startTransfer(transfer);
    try {
      final file = File(_localPath(root, action.path));
      await _assertRegularFile(file, root);
      await client.upload(
        repoId: folder.remoteRepoId,
        remotePath: _remoteJoin(folder.remotePath, action.path),
        filePath: file.path,
        size: local[action.path]?.size ?? await file.length(),
        body: file.openRead(),
        onProgress: onProgress,
        replace: action.remote != null,
      );
    } finally {
      await handle.cleanup();
    }
  }

  Future<void> _download(
    SeafileClient client,
    SyncFolder folder,
    String root,
    _SyncAction action,
    SeafileManifest local,
    SeafileTransferHandle Function(SyncTransfer) startTransfer,
    void Function(int, int) onProgress,
  ) async {
    final source = action.sourcePath ?? action.path;
    final target = _localPath(root, action.path);
    final isConflict = action.kind == _ActionKind.downloadConflict;
    final transfer = SyncTransfer(
      id: _transferId(),
      folderId: folder.id,
      fileName: action.path,
      direction: SyncDirection.download,
      totalBytes: action.remote?.size ?? 0,
    );
    final handle = startTransfer(transfer);
    try {
      await _downloadOne(
        client: client,
        repoId: folder.remoteRepoId,
        remotePath: _remoteJoin(folder.remotePath, source),
        root: root,
        target: target,
        expectedHash: action.remote?.hash,
        expectedSize: action.remote?.size ?? 0,
        expectedLocalHash: isConflict ? null : local[action.path]?.hash,
        conflictPath: isConflict
            ? null
            : _conflictName(action.path, p.extension(action.path)),
        handle: handle,
        onProgress: onProgress,
      );
    } finally {
      await handle.cleanup();
    }
  }

  Future<bool> _downloadOne({
    required SeafileClient client,
    required String repoId,
    required String remotePath,
    required String root,
    required String target,
    required String? expectedHash,
    required int expectedSize,
    required String? expectedLocalHash,
    required String? conflictPath,
    required SeafileTransferHandle handle,
    required void Function(int, int) onProgress,
  }) async {
    final destination = File(target);
    await _ensureLocalDirectory(root, parentRelativePath(target, root));
    if (await Link(target).exists()) {
      throw const SyncException(SyncFailureCode.invalidPath, '下载目标不能是符号链接');
    }
    if (await FileSystemEntity.type(target, followLinks: false) ==
        FileSystemEntityType.directory) {
      throw const SyncException(SyncFailureCode.conflict, '下载目标被目录占用',
          retryable: true);
    }
    final temporary = File('$target.${handle.control.hashCode}.part');
    if (await Link(temporary.path).exists()) {
      throw const SyncException(SyncFailureCode.invalidPath, '下载临时文件不能是符号链接');
    }
    handle.register(temporary);
    IOSink? sink;
    try {
      sink = temporary.openWrite(mode: FileMode.write);
      handle.sink = sink;
      final download = await client.openDownload(repoId, remotePath);
      final digest = _Sha256Digest();
      var transferred = 0;
      final stopwatch = Stopwatch()..start();
      try {
        await for (final chunk
            in download.response.stream.timeout(client.requestTimeout)) {
          handle.control.checkCancelled();
          sink.add(chunk);
          digest.add(chunk);
          transferred += chunk.length;
          final elapsed = stopwatch.elapsedMilliseconds;
          onProgress(
              transferred, elapsed <= 0 ? 0 : transferred * 1000 ~/ elapsed);
        }
        await sink.flush();
      } finally {
        await download.close();
        await sink.close();
        handle.sink = null;
        sink = null;
      }
      handle.control.checkCancelled();
      final actualHash = digest.finish();
      if (expectedHash != null && actualHash != expectedHash) {
        throw const SyncException(SyncFailureCode.protocol, '下载内容 SHA256 校验失败');
      }
      if (expectedSize > 0 && transferred != expectedSize) {
        throw const SyncException(SyncFailureCode.protocol, '下载字节数与服务器清单不一致');
      }
      if (expectedLocalHash != null && await destination.exists()) {
        final current = await _hashFile(destination, handle.control);
        if (current != expectedLocalHash && conflictPath != null) {
          final conflictTarget = _localPath(root, conflictPath);
          await _ensureLocalDirectory(
              root, parentRelativePath(conflictTarget, root));
          if (await Link(conflictTarget).exists()) {
            throw const SyncException(
                SyncFailureCode.invalidPath, '冲突副本目标不能是符号链接');
          }
          await temporary.rename(conflictTarget);
          handle.temporaryFiles.remove(temporary);
          return false;
        }
      }
      await temporary.rename(target);
      handle.temporaryFiles.remove(temporary);
      return true;
    } catch (_) {
      // The response stream and IOSink can both fail when cancellation closes
      // the HTTP connection. Keep the user-visible cancellation semantic.
      handle.control.checkCancelled();
      rethrow;
    } finally {
      if (sink != null) {
        try {
          await sink.close();
        } catch (_) {}
        handle.sink = null;
      }
    }
  }

  Future<void> _downloadConflictDirectory(
    SeafileClient client,
    SyncFolder folder,
    String root,
    _SyncAction action,
    SeafileManifest remote,
    SeafileTransferHandle Function(SyncTransfer) startTransfer,
    void Function(int, int) onProgress,
  ) async {
    final source = action.sourcePath!;
    await _ensureLocalDirectory(root, action.path);
    for (final entry in remote.values
        .where((entry) => entry.isFile && _isDescendant(entry.path, source))) {
      final suffix = entry.path.substring(source.length + 1);
      final transfer = SyncTransfer(
        id: _transferId(),
        folderId: folder.id,
        fileName: '${action.path}/$suffix',
        direction: SyncDirection.download,
        totalBytes: entry.size,
      );
      final handle = startTransfer(transfer);
      try {
        await _ensureLocalDirectory(
            root,
            parentRelativePath(
                _localPath(root, '${action.path}/$suffix'), root));
        await _downloadOne(
          client: client,
          repoId: folder.remoteRepoId,
          remotePath: _remoteJoin(folder.remotePath, entry.path),
          root: root,
          target: _localPath(root, '${action.path}/$suffix'),
          expectedHash: entry.hash,
          expectedSize: entry.size,
          expectedLocalHash: null,
          conflictPath: null,
          handle: handle,
          onProgress: onProgress,
        );
      } finally {
        await handle.cleanup();
      }
    }
  }

  Future<void> _deleteLocalFile(String root, String path) async {
    final file = File(_localPath(root, path));
    if (await Link(file.path).exists()) {
      throw const SyncException(SyncFailureCode.invalidPath, '删除目标不能是符号链接');
    }
    if (await file.exists()) await file.delete();
  }

  Future<void> _ensureLocalDirectory(String root, String relative) async {
    await _assertRoot(root);
    var current = root;
    for (final part in _pathParts(relative)) {
      current = p.join(current, part);
      if (await Link(current).exists()) {
        throw const SyncException(SyncFailureCode.invalidPath, '同步路径不能经过符号链接');
      }
      final type = await FileSystemEntity.type(current, followLinks: false);
      if (type == FileSystemEntityType.notFound) {
        await Directory(current).create();
      } else if (type != FileSystemEntityType.directory) {
        throw const SyncException(SyncFailureCode.invalidPath, '本地同步路径被文件占用');
      }
      if (!p.isWithin(p.normalize(root), p.normalize(current)) &&
          !p.equals(root, current)) {
        throw const SyncException(SyncFailureCode.invalidPath, '本地路径越界');
      }
    }
  }

  Future<void> _assertRoot(String root) async {
    if (!p.equals(p.normalize(p.absolute(root)), root)) {
      throw const SyncException(SyncFailureCode.invalidPath, '同步根路径未规范化');
    }
    await _assertNoLinks(root);
    if (!await Directory(root).exists()) {
      throw const SyncException(SyncFailureCode.invalidPath, '本地同步目录不存在');
    }
  }

  Future<void> _assertNoLinks(String path) async {
    final normalized = p.normalize(p.absolute(path));
    var current = p.rootPrefix(normalized);
    final parts = p
        .split(normalized)
        .where((part) => part.isNotEmpty && part != p.separator)
        .toList();
    for (final part in parts) {
      current = p.join(current, part);
      if (await Link(current).exists()) {
        throw const SyncException(SyncFailureCode.invalidPath, '同步路径不能包含符号链接');
      }
    }
  }

  Future<void> _assertRegularFile(File file, String root) async {
    if (!p.isWithin(root, file.path)) {
      throw const SyncException(SyncFailureCode.invalidPath, '文件路径越界');
    }
    if (await Link(file.path).exists() ||
        await FileSystemEntity.type(file.path, followLinks: false) !=
            FileSystemEntityType.file) {
      throw const SyncException(SyncFailureCode.invalidPath, '上传目标不是普通文件');
    }
  }

  Future<String> _hashFile(File file, SeafileRequestControl control) async {
    final digest = _Sha256Digest();
    await for (final chunk in file.openRead()) {
      control.checkCancelled();
      digest.add(chunk);
    }
    return digest.finish();
  }

  static String _localPath(String root, String relative) {
    if (relative.isEmpty) return root;
    if (!isSafeRelativeSyncPath(relative)) {
      throw const SyncException(SyncFailureCode.invalidPath, '不安全的本地相对路径');
    }
    final result = p.joinAll([root, ...relative.split('/')]);
    if (!p.isWithin(root, result)) {
      throw const SyncException(SyncFailureCode.invalidPath, '本地路径越界');
    }
    return result;
  }

  static String _remoteJoin(String root, String relative) {
    final normalizedRoot = normalizeRemotePath(root);
    final normalizedRelative = normalizeRemotePath(relative);
    return [normalizedRoot, normalizedRelative]
        .where((part) => part.isNotEmpty)
        .join('/');
  }

  static String _relativeJoin(String parent, String child) =>
      parent.isEmpty ? child : '$parent/$child';

  static List<String> _pathParts(String path) =>
      normalizeRemotePath(path).isEmpty
          ? const []
          : normalizeRemotePath(path).split('/');

  static String parentRelativePath(String target, String root) {
    final relative = p
        .relative(p.dirname(target), from: root)
        .replaceAll(Platform.pathSeparator, '/');
    return relative == '.' ? '' : relative;
  }

  static bool _isDescendant(String path, String parent) =>
      path.startsWith('$parent/');

  static bool _hasRemainingFiles(
          SeafileManifest manifest, String directory, Set<String> deleting) =>
      manifest.values.any((entry) =>
          entry.isFile &&
          _isDescendant(entry.path, directory) &&
          !deleting.contains(entry.path));

  static int _fileBytes(SeafileManifest manifest) => manifest.values
      .where((entry) => entry.isFile)
      .fold(0, (sum, entry) => sum + entry.size);

  static int pathDepth(String path) =>
      path.isEmpty ? 0 : path.split('/').length;

  static String _transferId() =>
      '${DateTime.now().microsecondsSinceEpoch}-${_idCounter++}';
  static int _idCounter = 0;

  static String _conflictName(String path, String extension) {
    final stamp = DateTime.now()
        .toUtc()
        .toIso8601String()
        .replaceAll(':', '-')
        .replaceAll('.', '-');
    final parent = parentRemotePath(path);
    final name = baseRemotePath(path);
    final dot = name.lastIndexOf('.');
    final base = dot > 0 ? name.substring(0, dot) : name;
    return [parent, '$base.sync-conflict-$stamp$extension']
        .where((part) => part.isNotEmpty)
        .join('/');
  }
}

class _Sha256Digest {
  final _DigestCollector _collector = _DigestCollector();
  late final ByteConversionSink _sink;

  _Sha256Digest() {
    _sink = crypto.sha256.startChunkedConversion(_collector);
  }

  void add(List<int> data) => _sink.add(data);

  String finish() {
    _sink.close();
    return _collector.value.toString();
  }
}

class _DigestCollector implements Sink<crypto.Digest> {
  crypto.Digest? value;

  @override
  void add(crypto.Digest digest) => value = digest;

  @override
  void close() {}
}

enum _ActionKind {
  mkdirLocal,
  mkdirRemote,
  upload,
  download,
  downloadConflict,
  downloadConflictDirectory,
  deleteLocalFile,
  deleteRemoteFile,
  deleteLocalDirectory,
  deleteRemoteDirectory,
}

class _SyncAction {
  const _SyncAction(this.kind, this.path, {this.remote, this.sourcePath});

  final _ActionKind kind;
  final String path;
  final SeafileEntry? remote;
  final String? sourcePath;
}
