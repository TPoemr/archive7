import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

import '../../files/file_conflict_service.dart';
import '../sync_backend.dart';
import '../sync_center_state.dart';
import '../sync_conflict_resolver.dart';
import '../sync_credential_store.dart';
import 'seafile_client.dart';
import 'seafile_models.dart';
import 'seafile_sync_engine.dart';

String seafileCredentialTarget(String serverOrigin, String username) {
  final digest = crypto.sha256.convert(utf8.encode('$serverOrigin$username'));
  return 'sync:seafile:$digest';
}

SyncException mapSeafileError(Object error) {
  if (error is SyncException) return error;
  if (error is TimeoutException) {
    return const SyncException(SyncFailureCode.timeout, 'Seafile 请求超时',
        retryable: true);
  }
  if (error is HandshakeException) {
    return const SyncException(SyncFailureCode.tls, 'Seafile TLS 握手失败',
        retryable: true);
  }
  if (error is SocketException) {
    return const SyncException(SyncFailureCode.network, '无法连接 Seafile 服务器',
        retryable: true);
  }
  if (error is http.ClientException) {
    return const SyncException(SyncFailureCode.network, 'Seafile 网络请求失败',
        retryable: true);
  }
  if (error is FileSystemException) {
    if (error.osError?.errorCode == 28) {
      return const SyncException(SyncFailureCode.diskSpace, '本地磁盘空间不足');
    }
    return const SyncException(SyncFailureCode.unknown, '本地文件读写失败');
  }
  if (error is FormatException) {
    return const SyncException(SyncFailureCode.protocol, 'Seafile 数据格式无效');
  }
  // Never surface arbitrary exception text: it can contain request URLs,
  // Authorization headers, form passwords, or signed transfer links.
  return const SyncException(SyncFailureCode.unknown, 'Seafile 同步失败');
}

SyncFolder _copyFolder(
  SyncFolder folder, {
  SyncItemStatus? status,
  bool? paused,
  int? localBytes,
  int? remoteBytes,
  DateTime? lastSyncedAt,
  int? conflictCount,
  String? error,
}) =>
    SyncFolder(
      id: folder.id,
      name: folder.name,
      localPath: folder.localPath,
      remotePath: folder.remotePath,
      status: status ?? folder.status,
      paused: paused ?? folder.paused,
      localBytes: localBytes ?? folder.localBytes,
      remoteBytes: remoteBytes ?? folder.remoteBytes,
      lastSyncedAt: lastSyncedAt ?? folder.lastSyncedAt,
      conflictCount: conflictCount ?? folder.conflictCount,
      remoteRepoId: folder.remoteRepoId,
      deviceIds: folder.deviceIds,
      error: error ?? folder.error,
    );

SyncTransfer _copyTransfer(
  SyncTransfer transfer, {
  int? transferredBytes,
  int? bytesPerSecond,
}) =>
    SyncTransfer(
      id: transfer.id,
      folderId: transfer.folderId,
      fileName: transfer.fileName,
      direction: transfer.direction,
      status: transfer.status,
      totalBytes: transfer.totalBytes,
      transferredBytes: transferredBytes ?? transfer.transferredBytes,
      bytesPerSecond: bytesPerSecond ?? transfer.bytesPerSecond,
      aggregate: transfer.aggregate,
    );

class _FolderRuntime {
  _FolderRuntime(this.folder, this.store);

  SyncFolder folder;
  final SeafileSnapshotStore store;
}

/// A polling, bidirectional Seafile backend. It owns its timer; SyncManager
/// must not start a second Seafile polling loop.
class SeafileBackend implements SyncBackend {
  SeafileBackend(
    SyncCenterState config,
    this._credentials, {
    http.Client Function()? clientFactory,
    this.pollInterval = const Duration(seconds: 10),
    void Function(SyncCenterState state)? onStateChanged,
    void Function(String event)? onLog,
  })  : _clientFactory = clientFactory ?? http.Client.new,
        _onStateChanged = onStateChanged,
        _onLog = onLog,
        _state = config.copyWith(
          mode: SyncMode.seafile,
          connection: SyncConnectionState.disconnected,
          serverUrl: normalizeSeafileOrigin(config.serverUrl),
          username: config.username.trim(),
          devices: const [],
          transfers: const [],
          conflicts: const [],
          pendingDevices: const [],
          pendingFolders: const [],
          storage: const SyncStorageSummary(),
          clearLastSyncedAt: config.lastSyncedAt == null,
          lastError: '',
          clearLastError: true,
          capabilities: const SyncCapabilities(
            folderSync: true,
            backgroundSync: true,
            pauseFolder: true,
            cancelTransfer: true,
            remoteStorage: true,
          ),
        ) {
    _serverOrigin = normalizeSeafileOrigin(config.serverUrl);
    _username = config.username.trim();
    if (_username.isEmpty) {
      throw const SyncException(
          SyncFailureCode.credentialUnavailable, '请先配置 Seafile 用户名');
    }
    _target = seafileCredentialTarget(_serverOrigin, _username);
    for (final folder in _state.folders) {
      _folders[folder.id] = _FolderRuntime(
        _copyFolder(folder, status: SyncItemStatus.offline),
        SeafileSnapshotStore(
          root: folder.localPath,
          repoId: folder.remoteRepoId,
          remotePath: normalizeRemotePath(folder.remotePath),
        ),
      );
    }
  }

  @override
  SyncCapabilities get capabilities => const SyncCapabilities(
        folderSync: true,
        backgroundSync: true,
        pauseFolder: true,
        cancelTransfer: true,
        remoteStorage: true,
        conflictResolution: true,
      );

  final SecureSyncCredentialStore _credentials;
  final http.Client Function() _clientFactory;
  final Duration pollInterval;
  final void Function(SyncCenterState)? _onStateChanged;
  final void Function(String)? _onLog;
  final Map<String, _FolderRuntime> _folders = {};
  final Map<String, SeafileTransferHandle> _activeTransfers = {};
  final List<SeafileRequestControl> _roundControls = [];
  final SeafileSyncEngine _engine = const SeafileSyncEngine();

  SyncCenterState _state;
  late final String _serverOrigin;
  late final String _username;
  late final String _target;
  String? _token;
  String _localDeviceId = '';
  SeafileAccountInfo _account = const SeafileAccountInfo();
  Map<String, SeafileRepositoryInfo> _repositories = {};
  Timer? _timer;
  SeafileRequestControl? _connectControl;
  Future<SyncCenterState>? _connectFlight;
  Future<SyncCenterState>? _syncFlight;
  String? _currentTransferId;
  int _generation = 0;
  bool _connected = false;

  SyncCenterState get state => _state;

  @override
  Future<SyncCenterState> connect({String? secret}) {
    final existing = _connectFlight;
    if (existing != null) return existing;
    final generation = _generation;
    final flight = _connect(generation, secret);
    _connectFlight = flight;
    return flight.whenComplete(() {
      if (identical(_connectFlight, flight)) _connectFlight = null;
    });
  }

  Future<SyncCenterState> _connect(int generation, String? secret) async {
    _publish(_state.copyWith(
      connection: SyncConnectionState.connecting,
      lastError: '',
      clearLastError: true,
      transfers: const [],
    ));
    final control = SeafileRequestControl();
    _connectControl = control;
    try {
      final stored = await _readCredential();
      control.checkCancelled();
      _checkGeneration(generation);
      String? token = stored;
      if (token != null) {
        try {
          await _verifyToken(token, control);
        } on SyncException catch (error) {
          if (error.code != SyncFailureCode.authRequired) rethrow;
          await _credentials.remove(_target);
          token = null;
        }
      }
      if (token == null) {
        if (secret == null || secret.isEmpty) {
          throw const SyncException(
            SyncFailureCode.credentialUnavailable,
            '没有已保存的 Seafile token，请提供密码',
          );
        }
        final client = _client(control)..setToken('');
        token = await client.authenticate(_username, secret);
        control.checkCancelled();
        _checkGeneration(generation);
        await _verifyToken(token, control);
      }
      _checkGeneration(generation);
      final persistence = await _credentials.save(_target, token);
      if (persistence == SyncCredentialPersistence.failed) {
        throw const SyncException(
            SyncFailureCode.credentialUnavailable, '无法保存 Seafile token');
      }
      _checkGeneration(generation);
      _token = token;
      _connected = true;
      _localDeviceId = _deviceId();
      _publish(_state.copyWith(
        connection: SyncConnectionState.connected,
        devices: _devices(),
        storage: SyncStorageSummary(
          remoteQuotaBytes: _account.quotaBytes,
          remoteUsedBytes: _account.usedBytes,
        ),
        lastError: '',
        clearLastError: true,
        credentialPersistence: persistence,
      ));
      _startTimer(generation);
      _safeLog('seafile.connected');
      return _state;
    } catch (error) {
      _checkGeneration(generation);
      _connected = false;
      final failure = error is SyncException ? error : mapSeafileError(error);
      _publish(_state.copyWith(
        connection: SyncConnectionState.error,
        devices: const [],
        transfers: const [],
        lastError: failure.message,
      ));
      _safeLog('seafile.connect_failed:${failure.code.name}');
      if (error is SyncException) rethrow;
      throw failure;
    } finally {
      if (identical(_connectControl, control)) _connectControl = null;
    }
  }

  Future<void> _verifyToken(String token, SeafileRequestControl control) async {
    final client = _client(control)..setToken(token);
    await client.ping();
    _account = await client.accountInfo();
    _localDeviceId = _deviceId();
    final repositories = await client.repositories();
    _repositories = {
      for (final repository in repositories) repository.id: repository
    };
    _updateProjection();
  }

  Future<String?> _readCredential() async {
    try {
      return await _credentials.read(_target);
    } catch (_) {
      throw const SyncException(
          SyncFailureCode.credentialUnavailable, '无法读取 Seafile 凭据');
    }
  }

  @override
  Future<SyncCenterState> refresh() {
    final existing = _syncFlight;
    if (existing != null) return existing;
    if (!_connected) {
      throw const SyncException(SyncFailureCode.authRequired, 'Seafile 尚未连接');
    }
    final generation = _generation;
    final flight = _refresh(generation);
    _syncFlight = flight;
    return flight.whenComplete(() {
      if (identical(_syncFlight, flight)) _syncFlight = null;
    });
  }

  Future<SyncCenterState> _refresh(int generation) async {
    _checkGeneration(generation);
    final errors = <String>[];
    var latestSync = _state.lastSyncedAt;
    final conflicts = <String, SyncConflict>{
      for (final runtime in _folders.values)
        for (final record in _cachedConflicts(runtime))
          '${runtime.folder.id}:${record.path}': SyncConflict(
            id: '${runtime.folder.id}:${record.path}',
            folderId: runtime.folder.id,
            path: record.path,
            detectedAt: record.detectedAt,
          ),
    };
    void addConflict(SyncConflict conflict) =>
        conflicts[conflict.id] = conflict;
    for (final runtime in _folders.values.toList()) {
      _checkGeneration(generation);
      final folder = runtime.folder;
      if (folder.paused) {
        runtime.folder =
            _copyFolder(folder, status: SyncItemStatus.paused, error: '');
        continue;
      }
      final repository = _repositories[folder.remoteRepoId];
      if (repository?.encrypted == true) {
        const error =
            SyncException(SyncFailureCode.encryptedRepository, '加密资料库需要密码');
        runtime.folder = _copyFolder(folder,
            status: SyncItemStatus.error, error: error.message);
        errors.add(error.message);
        continue;
      }
      if (repository?.permission == 'r') {
        // Read-only repositories can still download. The engine simply skips
        // uploads/mkdir/deletes by refusing bidirectional selection here.
        const error =
            SyncException(SyncFailureCode.permissionDenied, '只读资料库禁止上传');
        runtime.folder = _copyFolder(folder,
            status: SyncItemStatus.error, error: error.message);
        errors.add(error.message);
        continue;
      }
      runtime.folder =
          _copyFolder(folder, status: SyncItemStatus.syncing, error: '');
      _publish(_state.copyWith(folders: _folderList()));
      final control = SeafileRequestControl();
      _roundControls.add(control);
      final client = _client(control)..setToken(_token ?? '');
      try {
        final snapshot = await runtime.store.read();
        _conflictCache[folder.id] =
            snapshot.conflicts.values.toList(growable: false);
        final result = await _engine.synchronize(
          folder: runtime.folder,
          snapshot: snapshot,
          client: client,
          startTransfer: _startTransfer,
          finishTransfer: _finishTransfer,
          onProgress: _updateProgress,
          onConflict: addConflict,
        );
        control.checkCancelled();
        _checkGeneration(generation);
        conflicts.removeWhere(
            (key, value) => value.folderId == runtime.folder.id);
        for (final conflict
            in await _enrichConflicts(runtime.folder, result.snapshot)) {
          addConflict(conflict);
        }
        await runtime.store.write(result.snapshot);
        _conflictCache[folder.id] =
            result.snapshot.conflicts.values.toList(growable: false);
        _checkGeneration(generation);
        runtime.folder = _copyFolder(
          runtime.folder,
          status: SyncItemStatus.idle,
          localBytes: result.localBytes,
          remoteBytes: result.remoteBytes,
          lastSyncedAt: result.syncedAt,
          conflictCount: result.conflicts.length,
          error: '',
        );
        latestSync = result.syncedAt;
      } catch (error) {
        if (control.cancelled ||
            (error is SyncException &&
                error.code == SyncFailureCode.cancelled)) {
          runtime.folder = _copyFolder(runtime.folder,
              status: SyncItemStatus.idle, error: '');
          break;
        }
        final failure = error is SyncException ? error : mapSeafileError(error);
        runtime.folder = _copyFolder(
          runtime.folder,
          status: SyncItemStatus.error,
          error: failure.message,
        );
        errors.add(failure.message);
        _safeLog('seafile.folder_failed:${failure.code.name}');
        if (failure.code == SyncFailureCode.authRequired ||
            failure.code == SyncFailureCode.encryptedRepository) {
          _state = _state.copyWith(connection: SyncConnectionState.error);
          break;
        }
      } finally {
        control.cancel();
        _roundControls.remove(control);
      }
    }
    _checkGeneration(generation);
    _activeTransfers.clear();
    _currentTransferId = null;
    final storage = await _storageSummary();
    _checkGeneration(generation);
    _publish(_state.copyWith(
      connection:
          errors.isEmpty ? SyncConnectionState.connected : _state.connection,
      devices: _devices(),
      folders: _folderList(),
      transfers: const [],
      conflicts: conflicts.values.toList(growable: false),
      storage: storage,
      lastSyncedAt: latestSync,
      lastError: errors.isEmpty ? '' : errors.toSet().join('；'),
    ));
    return _state;
  }

  Iterable<SeafileConflictRecord> _cachedConflicts(_FolderRuntime runtime) {
    // The store is read at the beginning of each folder round. Keeping the
    // last in-memory projection avoids extra disk reads for paused folders.
    return _conflictCache[runtime.folder.id] ?? const [];
  }

  final Map<String, List<SeafileConflictRecord>> _conflictCache = {};

  SeafileTransferHandle _startTransfer(SyncTransfer transfer) {
    final control = _roundControls.last;
    final handle = SeafileTransferHandle(control);
    _activeTransfers[transfer.id] = handle;
    _currentTransferId = transfer.id;
    _publish(_state.copyWith(transfers: [..._state.transfers, transfer]));
    return handle;
  }

  void _finishTransfer(String transferId) {
    _activeTransfers.remove(transferId);
    if (_currentTransferId == transferId) _currentTransferId = null;
    _publish(_state.copyWith(
      transfers: _state.transfers
          .where((transfer) => transfer.id != transferId)
          .toList(),
    ));
  }

  void _updateProgress(int bytes, int speed) {
    final id = _currentTransferId;
    if (id == null) return;
    _publish(_state.copyWith(
      transfers: _state.transfers
          .map((transfer) => transfer.id == id
              ? _copyTransfer(
                  transfer,
                  transferredBytes: bytes,
                  bytesPerSecond: speed,
                )
              : transfer)
          .toList(),
    ));
  }

  @override
  Future<void> disconnect() async {
    _generation++;
    _connected = false;
    _timer?.cancel();
    _timer = null;
    _connectControl?.cancel();
    for (final control in _roundControls.toList()) {
      control.cancel();
    }
    for (final handle in _activeTransfers.values.toList()) {
      await handle.cancel();
    }
    _activeTransfers.clear();
    _roundControls.clear();
    _currentTransferId = null;
    final flight = _syncFlight;
    if (flight != null) {
      try {
        await flight;
      } on SyncException {
        // Expected when the generation guard observes disconnect.
      }
    }
    _checkGeneration(_generation);
    _publish(_state.copyWith(
      connection: SyncConnectionState.disconnected,
      devices: const [],
      transfers: const [],
      storage: const SyncStorageSummary(),
      folders: _folders.values
          .map((runtime) =>
              _copyFolder(runtime.folder, status: SyncItemStatus.offline))
          .toList(growable: false),
      lastError: '',
      clearLastError: true,
    ));
    _safeLog('seafile.disconnected');
  }

  void _startTimer(int generation) {
    _timer?.cancel();
    _timer = Timer.periodic(pollInterval, (_) {
      if (!_connected || generation != _generation) return;
      unawaited(refresh().catchError((Object error) {
        if (generation != _generation || !_connected) return _state;
        final failure =
            error is SyncException ? error : mapSeafileError(error);
        _publish(_state.copyWith(lastError: failure.message));
        _safeLog('seafile.poll_failed:${failure.code.name}');
        return _state;
      }));
    });
  }

  @override
  Future<SyncCenterState> addFolder(SyncFolderInput input) async {
    _requireConnected();
    if (_syncFlight != null) {
      throw const SyncException(
          SyncFailureCode.alreadyRunning, '同步正在进行，请稍后添加文件夹');
    }
    final name = input.name.trim();
    if (name.isEmpty) {
      throw const SyncException(SyncFailureCode.invalidPath, '请输入文件夹名称');
    }
    final repoId = input.remoteRepoId.trim();
    final repositories = await listRepositories();
    final repository =
        repositories.where((repo) => repo.id == repoId).firstOrNull;
    if (repository == null) {
      throw const SyncException(SyncFailureCode.notFound, 'Seafile 资料库不存在');
    }
    if (repository.encrypted) {
      throw const SyncException(
          SyncFailureCode.encryptedRepository, '加密资料库需要密码');
    }
    if (repository.readOnly) {
      throw const SyncException(SyncFailureCode.permissionDenied, '只读资料库禁止上传');
    }
    final remotePath = normalizeRemotePath(input.remotePath);
    final control = SeafileRequestControl();
    final client = _client(control)..setToken(_token ?? '');
    try {
      await _engine.ensureRemoteDirectory(client, repoId, remotePath, control);
    } finally {
      control.cancel();
    }
    final localPath = await _engine.validateAndCreateLocalRoot(input.localPath);
    final id =
        'seafile-${crypto.sha256.convert(utf8.encode('$repoId\u0000$localPath\u0000$remotePath')).toString().substring(0, 24)}';
    final existing = _folders[id];
    if (existing != null) {
      return _state.copyWith(
        folders: _folderList(),
        lastError: '该同步文件夹已存在',
      );
    }
    final folder = SyncFolder(
      id: id,
      name: name,
      localPath: localPath,
      remotePath: remotePath,
      remoteRepoId: repoId,
      status: SyncItemStatus.idle,
    );
    _folders[id] = _FolderRuntime(
      folder,
      SeafileSnapshotStore(
          root: localPath, repoId: repoId, remotePath: remotePath),
    );
    _publish(_state.copyWith(folders: _folderList(), clearLastError: true));
    _safeLog('seafile.folder_added');
    return _state;
  }

  @override
  Future<SyncCenterState> setFolderPaused(String folderId, bool paused) async {
    final runtime = _folders[folderId];
    if (runtime == null) {
      throw const SyncException(SyncFailureCode.notFound, '同步文件夹不存在');
    }
    runtime.folder = _copyFolder(
      runtime.folder,
      paused: paused,
      status: paused
          ? SyncItemStatus.paused
          : (_connected ? SyncItemStatus.idle : SyncItemStatus.offline),
      error: '',
    );
    if (paused) {
      for (final transfer
          in _state.transfers.where((item) => item.folderId == folderId)) {
        await cancelTransfer(transfer.id);
      }
    }
    _publish(_state.copyWith(folders: _folderList(), clearLastError: true));
    return _state;
  }

  @override
  Future<void> cancelTransfer(String transferId) async {
    final handle = _activeTransfers[transferId];
    if (handle == null) {
      throw const SyncException(SyncFailureCode.notFound, '传输不存在或已结束');
    }
    await handle.cancel();
    _activeTransfers.remove(transferId);
    _finishTransfer(transferId);
    _safeLog('seafile.transfer_cancelled');
  }

  Future<List<SyncConflict>> _enrichConflicts(
    SyncFolder folder,
    SeafileSnapshot snapshot,
  ) async {
    final out = <SyncConflict>[];
    for (final record in snapshot.conflicts.values) {
      final original = p.join(folder.localPath, record.path);
      final copies = FileConflictService.copiesFor(original);
      final copy = copies.firstOrNull;
      DateTime? localModified;
      try {
        if (await File(original).exists()) {
          localModified = (await File(original).stat()).modified;
        }
      } catch (_) {}
      final remoteModified = snapshot.remote[record.path]?.modified;
      out.add(SyncConflict(
        id: '${folder.id}:${record.path}',
        folderId: folder.id,
        path: record.path,
        conflictPath:
            copy == null ? '' : p.relative(copy.path, from: folder.localPath),
        detectedAt: record.detectedAt,
        localModified: localModified,
        remoteModified: remoteModified == null
            ? copy?.modified
            : DateTime.fromMillisecondsSinceEpoch(remoteModified),
      ));
    }
    return out;
  }

  @override
  Future<SyncCenterState> resolveConflict(
    SyncConflict conflict,
    ConflictResolutionPolicy policy,
  ) async {
    _requireConnected();
    final runtime = _folders[conflict.folderId];
    if (runtime == null) {
      throw const SyncException(SyncFailureCode.notFound, '同步文件夹不存在');
    }
    final snapshot = await runtime.store.read();
    final enriched = (await _enrichConflicts(runtime.folder, snapshot))
        .where((item) => item.id == conflict.id)
        .firstOrNull;
    if (enriched == null) {
      throw const SyncException(SyncFailureCode.notFound, '冲突记录不存在');
    }
    await SyncConflictResolver.resolve(
      runtime.folder.localPath,
      enriched,
      policy,
    );
    if (policy != ConflictResolutionPolicy.keepBoth) {
      snapshot.blocked.remove(conflict.path);
      snapshot.conflicts.remove(conflict.path);
      final remote = snapshot.remote[conflict.path];
      if (remote != null) snapshot.local[conflict.path] = remote;
      await runtime.store.write(snapshot);
    }
    return refresh();
  }

  @override
  Future<List<SyncRepository>> listRepositories() async {
    _requireConnected();
    final control = SeafileRequestControl();
    final client = _client(control)..setToken(_token ?? '');
    try {
      final repositories = await client.repositories();
      _repositories = {
        for (final repository in repositories) repository.id: repository
      };
      _updateProjection();
      return repositories
          .map((repository) => repository.toSyncRepository())
          .toList(growable: false);
    } finally {
      control.cancel();
    }
  }

  @override
  Future<SyncCenterState> addDevice(String deviceId, {String? name}) async =>
      throw const SyncException(SyncFailureCode.unsupported, 'Seafile 不支持设备配对');

  @override
  Future<SyncCenterState> acceptPendingDevice(String deviceId) async =>
      throw const SyncException(SyncFailureCode.unsupported, 'Seafile 不支持设备配对');

  void _requireConnected() {
    if (!_connected) {
      throw const SyncException(SyncFailureCode.authRequired, 'Seafile 尚未连接');
    }
  }

  SeafileClient _client(SeafileRequestControl control) => SeafileClient(
        serverOrigin: _serverOrigin,
        control: control,
        clientFactory: _clientFactory,
      );

  void _updateProjection() {
    _publish(_state.copyWith(
      devices: _connected || _state.connection == SyncConnectionState.connecting
          ? _devices()
          : const [],
      storage: SyncStorageSummary(
        localTotalBytes: _state.storage.localTotalBytes,
        localUsedBytes: _state.storage.localUsedBytes,
        cacheBytes: _state.storage.cacheBytes,
        remoteQuotaBytes: _account.quotaBytes,
        remoteUsedBytes: _account.usedBytes,
      ),
    ));
  }

  List<SyncDevice> _devices() {
    String hostname;
    try {
      hostname = Platform.localHostname;
    } catch (_) {
      hostname = '本机';
    }
    final server = Uri.parse(_serverOrigin);
    return [
      SyncDevice(
        id: _localDeviceId,
        name: hostname,
        platform: Platform.operatingSystem,
        status: _state.connection == SyncConnectionState.connected
            ? SyncItemStatus.idle
            : SyncItemStatus.offline,
        lastSeenAt: DateTime.now(),
      ),
      SyncDevice(
        id: 'seafile-server:${server.host}:${server.port}',
        name: server.host,
        platform: 'Seafile',
        status: _state.connection == SyncConnectionState.connected
            ? SyncItemStatus.idle
            : SyncItemStatus.offline,
        lastSeenAt: DateTime.now(),
        usedBytes: _account.usedBytes,
        totalBytes: _account.quotaBytes ?? 0,
      ),
    ];
  }

  String _deviceId() {
    String hostname;
    try {
      hostname = Platform.localHostname;
    } catch (_) {
      hostname = 'local';
    }
    return crypto.sha256
        .convert(utf8.encode('$_serverOrigin\u0000$_username\u0000$hostname'))
        .toString();
  }

  List<SyncFolder> _folderList() =>
      _folders.values.map((runtime) => runtime.folder).toList(growable: false);

  Future<SyncStorageSummary> _storageSummary() async {
    var localUsed = 0;
    var total = 0;
    final cacheBytes = await _cacheBytes();
    if (_folders.isNotEmpty) {
      final root = _folders.values.first.folder.localPath;
      if (Platform.isLinux || Platform.isMacOS) {
        try {
          final result = await Process.run('df', ['-Pk', root])
              .timeout(const Duration(seconds: 3));
          if (result.exitCode == 0) {
            final lines = const LineSplitter().convert('${result.stdout}');
            if (lines.length > 1) {
              final columns = lines[1].split(RegExp(r'\s+'));
              if (columns.length >= 3) {
                total = int.tryParse(columns[1]) ?? 0;
                localUsed = int.tryParse(columns[2]) ?? 0;
              }
            }
          }
        } catch (_) {
          // Capacity is not available on every platform/container mount.
        }
      }
      if (total > 0) {
        total *= 1024;
        localUsed *= 1024;
      }
    } else {
      localUsed = _folders.values
          .fold(0, (sum, runtime) => sum + runtime.folder.localBytes);
    }
    return SyncStorageSummary(
      localTotalBytes: total,
      localUsedBytes: localUsed,
      cacheBytes: cacheBytes,
      remoteQuotaBytes: _account.quotaBytes,
      remoteUsedBytes: _account.usedBytes,
    );
  }

  Future<int> _cacheBytes() async {
    var bytes = 0;
    for (final runtime in _folders.values) {
      try {
        await for (final entity in Directory(runtime.folder.localPath)
            .list(followLinks: false, recursive: true)) {
          if (entity is File && entity.path.endsWith('.part')) {
            bytes += await entity.length();
          }
        }
      } catch (_) {}
    }
    return bytes;
  }

  void _checkGeneration(int generation) {
    if (generation != _generation) {
      throw const SyncException(SyncFailureCode.cancelled, '连接已断开');
    }
  }

  void _publish(SyncCenterState next) {
    if (next.connection == SyncConnectionState.disconnected && _connected) {
      return;
    }
    _state = next;
    _onStateChanged?.call(next);
  }

  void _safeLog(String event) => _onLog?.call(event);
}

String normalizeSeafileOrigin(String raw) {
  final value = raw.trim();
  final uri = Uri.tryParse(value);
  if (uri == null ||
      (uri.scheme != 'http' && uri.scheme != 'https') ||
      !uri.hasAuthority ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      uri.hasQuery ||
      uri.hasFragment) {
    throw const SyncException(
        SyncFailureCode.invalidPath, '请输入完整的 HTTP 或 HTTPS Seafile 地址');
  }
  return value.replaceAll(RegExp(r'/+$'), '');
}
