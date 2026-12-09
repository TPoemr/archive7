import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../../state/app_paths.dart';
import '../sync_backend.dart';
import '../sync_center_state.dart';
import '../sync_conflict_resolver.dart';
import 'syncthing_api.dart';
import 'syncthing_bootstrap.dart';
import 'syncthing_conflicts.dart';
import 'syncthing_discovery.dart';
import 'syncthing_path_guard.dart';
import 'syncthing_runtime.dart';
import 'syncthing_support.dart';

/// Real, process-owning Syncthing implementation of [SyncBackend].
///
/// Event delivery is pull-based: the external manager calls [refresh]. No
/// background timer or per-file progress fiction is created here.
class SyncthingBackend implements SyncBackend {
  SyncthingBackend({
    required SyncCredentialStore credentials,
    Directory? dataDirectory,
    Directory? homeDirectory,
    String? userHome,
    SyncthingDiscovery? discovery,
    SyncthingRuntime? runtime,
    SyncthingProcessRunner? processRunner,
    SyncthingHttpTransport? httpTransport,
    SyncthingLog? log,
    String localDeviceName = '本机',
  })  : _credentials = credentials,
        _dataDirectory = dataDirectory ?? Directory(AppPaths.dataDir()),
        _home = homeDirectory ??
            Directory(p.join(AppPaths.dataDir(), 'sync', 'syncthing', 'home')),
        _userHome = userHome ?? (Platform.environment['HOME'] ?? '/'),
        _localDeviceName = localDeviceName,
        _log = log ?? SyncthingLog(),
        _runner = processRunner ?? SyncthingProcessRunnerImpl(),
        _runtime = runtime ??
            SyncthingRuntime(
              runner: processRunner,
              http: httpTransport,
              log: log,
            ),
        _discovery = discovery ??
            SyncthingDiscovery(
              runner: processRunner,
              expectedVersion: SyncthingDiscovery.pinnedVersion,
              expectedBundledSha256: Platform.isWindows
                  ? SyncthingDiscovery.pinnedWindowsBundledSha256
                  : SyncthingDiscovery.pinnedBundledSha256,
            ) {
    _pathGuard = SyncthingFolderPathGuard(
      dataDirectory: _dataDirectory.path,
      userHome: _userHome,
    );
    _conflictScanner = SyncthingConflictScanner(
      pathGuard: _pathGuard,
      onError: (path, error) => _log.write(
        'conflict scan skipped $path: ${mapSyncthingError(error)}',
      ),
    );
  }

  static const syncthingCapabilities = SyncCapabilities(
    devicePairing: true,
    folderSync: true,
    backgroundSync: true,
    pauseFolder: true,
    cancelTransfer: false,
    remoteStorage: false,
    conflictResolution: true,
  );

  @override
  SyncCapabilities get capabilities => syncthingCapabilities;

  final SyncCredentialStore _credentials;
  final Directory _dataDirectory;
  final Directory _home;
  final String _userHome;
  final SyncthingDiscovery _discovery;
  final SyncthingRuntime _runtime;
  final SyncthingProcessRunner _runner;
  final SyncthingLog _log;
  late final SyncthingFolderPathGuard _pathGuard;
  late final SyncthingConflictScanner _conflictScanner;
  final String _localDeviceName;

  SyncthingBootstrap? _bootstrap;
  SyncthingOwnedProcess? _process;
  SyncthingApi? _api;
  String? _apiKey;
  SyncCredentialPersistence? _credentialPersistence;
  SyncCenterState _state = const SyncCenterState(
    mode: SyncMode.peerToPeer,
    deviceName: '本机',
    capabilities: syncthingCapabilities,
  );
  Future<void> _queue = Future<void>.value();
  int _since = 0;
  final Map<String, _FolderMetadata> _folderMetadata = {};

  int get eventCursor => _since;

  /// Allows an external manager/tests to reset a deliberately disconnected
  /// event subscription. It does not create a polling timer.
  void resetEventCursor([int since = 0]) {
    if (since < 0) {
      throw const SyncException(
        SyncFailureCode.invalidPath,
        'Syncthing event cursor cannot be negative.',
      );
    }
    _since = since;
  }

  @override
  Future<SyncCenterState> connect({String? secret}) => _execute(() async {
        if (_process != null) return _snapshot();
        if (_runtime.owned != null) {
          throw const SyncException(
            SyncFailureCode.alreadyRunning,
            'The injected Syncthing runtime already owns another process.',
          );
        }
        final executable = await _discovery.discover();
        _bootstrap = SyncthingBootstrap(
          home: _home,
          dataDirectory: _dataDirectory,
          credentials: _credentials,
          runner: _runner,
          log: _log,
        );
        final bootstrapped = await _bootstrap!.ensure(
          executable,
          localDeviceName: _localDeviceName,
        );
        _apiKey = bootstrapped.apiKey;
        _credentialPersistence = bootstrapped.persistence;
        final process = await _runtime.start(
          executable,
          home: _home,
          apiKey: bootstrapped.apiKey,
        );
        _process = process;
        _api = SyncthingApi(_runtime, process);
        _since = 0;
        _log.write(
            'connected owned child pid ${process.child.pid}, '
            'Syncthing ${executable.version}',
            secrets: {process.apiKey});
        return _snapshot();
      });

  @override
  Future<SyncCenterState> refresh() => _execute(() async {
        final process = _requireProcess();
        if (await _runtime.childExited(process.child)) {
          throw const SyncException(
            SyncFailureCode.sidecarCrashed,
            'The owned Syncthing process exited unexpectedly.',
          );
        }
        return _snapshot();
      });

  @override
  Future<void> disconnect() => _execute<void>(() async {
        final process = _process;
        _process = null;
        _api = null;
        if (process != null) {
          await _runtime.stop(process, apiKey: _apiKey);
          _log.write('stopped owned child pid ${process.child.pid}',
              secrets: {_apiKey ?? process.apiKey});
        }
        _apiKey = null;
        _state = _state.copyWith(
          connection: SyncConnectionState.disconnected,
          devices: const [],
          transfers: const [],
          conflicts: const [],
          pendingDevices: const [],
          pendingFolders: const [],
          clearLastError: true,
          clearLastSyncedAt: true,
        );
      });

  @override
  Future<SyncCenterState> addDevice(String deviceId, {String? name}) =>
      _execute(() async {
        final api = _requireApi();
        final id = _validateDeviceId(deviceId);
        final displayName = _validateDeviceName(name, fallback: id);
        final pending =
            await api.getKeyedObjects('/rest/cluster/pending/devices');
        await _upsertDevice(api, id, displayName, pending);
        _log.write('added/paired device $id');
        return _snapshot();
      });

  @override
  Future<SyncCenterState> acceptPendingDevice(String deviceId) =>
      _execute(() async {
        final api = _requireApi();
        final id = _validateDeviceId(deviceId);
        final pending =
            await api.getKeyedObjects('/rest/cluster/pending/devices');
        if (!pending.any((entry) => entry.keys.contains(id))) {
          final devices = await api.getList('/rest/config/devices');
          if (devices.any((device) => device['deviceID'] == id)) {
            return _snapshot(); // Acceptance is intentionally idempotent.
          }
          throw const SyncException(
            SyncFailureCode.notFound,
            'The requested pending Syncthing device does not exist.',
          );
        }
        await _upsertDevice(api, id, id, pending);
        _log.write('accepted pending device $id');
        return _snapshot();
      });

  @override
  Future<SyncCenterState> addFolder(SyncFolderInput input) =>
      _execute(() async {
        final api = _requireApi();
        if (input.name.trim().isEmpty) {
          throw const SyncException(
            SyncFailureCode.invalidPath,
            'Sync folder name cannot be empty.',
          );
        }
        final localPath = _pathGuard.validate(input.localPath);
        final devices = await api.getList('/rest/config/devices');
        final known =
            devices.map((device) => '${device['deviceID'] ?? ''}').toSet();
        final selected = <String>{};
        for (final raw in input.deviceIds) {
          final id = _validateDeviceId(raw);
          if (!known.contains(id)) {
            throw const SyncException(
              SyncFailureCode.notFound,
              'A selected Syncthing device is not configured.',
            );
          }
          selected.add(id);
        }
        if (selected.isEmpty) {
          throw const SyncException(
            SyncFailureCode.unsupported,
            'Select at least one peer device for the Syncthing folder.',
          );
        }
        final status = await api.getObject('/rest/system/status');
        final localId = '${status['myID'] ?? ''}';
        if (localId.isEmpty) {
          throw const SyncException(
            SyncFailureCode.protocol,
            'Syncthing status is missing the local device ID.',
          );
        }
        final requestedId = input.remoteRepoId.trim();
        final folderId = requestedId.isNotEmpty
            ? requestedId
            : 'sync-${sha256.convert(utf8.encode(localPath)).toString().substring(0, 24)}';
        if (!RegExp(r'^[A-Za-z0-9._-]{1,128}$').hasMatch(folderId)) {
          throw const SyncException(
            SyncFailureCode.invalidPath,
            'Syncthing folder ID must contain only letters, digits, dot, dash, or underscore.',
          );
        }
        final defaults = await api.getObject('/rest/config/defaults/folder');
        defaults['id'] = folderId;
        defaults['label'] = input.name.trim();
        defaults['path'] = localPath;
        defaults['type'] = 'sendreceive';
        defaults['paused'] = false;
        defaults['rescanIntervalS'] = 1;
        defaults['fsWatcherEnabled'] = true;
        defaults['devices'] = [
          for (final id in {localId, ...selected})
            {'deviceID': id, 'introducedBy': '', 'encryptionPassword': ''},
        ];
        await api.sendObject(
          '/rest/config/folders',
          method: 'POST',
          body: defaults,
        );
        _folderMetadata[folderId] = _FolderMetadata(
          remotePath: input.remotePath.trim().isEmpty
              ? folderId
              : input.remotePath.trim(),
          remoteRepoId: requestedId.isEmpty ? folderId : requestedId,
        );
        _log.write(
            'added folder $folderId shared with ${selected.length} peer(s)');
        return _snapshot();
      });

  @override
  Future<SyncCenterState> setFolderPaused(String folderId, bool paused) =>
      _execute(() async {
        final api = _requireApi();
        final id = _validateFolderId(folderId);
        // GET first so a missing folder maps to 404 instead of creating one.
        await api.getObject('/rest/config/folders/$id');
        await api.patch('/rest/config/folders/$id', {'paused': paused});
        _log.write('folder $id ${paused ? 'paused' : 'resumed'}');
        return _snapshot();
      });

  @override
  Future<void> cancelTransfer(String transferId) async {
    throw const SyncException(
      SyncFailureCode.unsupported,
      'Syncthing exposes folder-level pause, not per-file transfer cancellation.',
    );
  }

  @override
  Future<SyncCenterState> resolveConflict(
    SyncConflict conflict,
    ConflictResolutionPolicy policy,
  ) async {
    final folder = _state.folders
        .where((item) => item.id == conflict.folderId)
        .firstOrNull;
    if (folder == null) {
      throw const SyncException(SyncFailureCode.notFound, '同步文件夹不存在');
    }
    final root = _pathGuard.validateExistingFolderPath(folder.localPath);
    await SyncConflictResolver.resolve(root, conflict, policy);
    return refresh();
  }

  @override
  Future<List<SyncRepository>> listRepositories() async {
    if (_process == null) {
      return _state.folders.map(_repository).toList(growable: false);
    }
    final state = await refresh();
    return state.folders.map(_repository).toList(growable: false);
  }

  SyncRepository _repository(SyncFolder folder) => SyncRepository(
        id: folder.id,
        name: folder.name,
        permission: 'rw',
      );

  SyncthingApi _requireApi() {
    final api = _api;
    if (api == null || _process == null) {
      throw const SyncException(
        SyncFailureCode.notFound,
        'Syncthing is not connected.',
      );
    }
    return api;
  }

  SyncthingOwnedProcess _requireProcess() {
    final process = _process;
    if (process == null) {
      throw const SyncException(
        SyncFailureCode.notFound,
        'Syncthing is not connected.',
      );
    }
    return process;
  }

  Future<void> _upsertDevice(
    SyncthingApi api,
    String id,
    String name,
    List<Map<String, dynamic>> pending,
  ) async {
    final existing = await api.getList('/rest/config/devices');
    final current =
        existing.where((device) => device['deviceID'] == id).firstOrNull;
    final Map<String, dynamic> configuration;
    if (current != null) {
      configuration = Map<String, dynamic>.from(current);
    } else {
      configuration = await api.getObject('/rest/config/defaults/device');
      configuration['deviceID'] = id;
      configuration['addresses'] = ['dynamic'];
    }
    configuration['name'] = name;
    configuration['autoAcceptFolders'] = false;
    final pendingRecord =
        pending.where((entry) => entry.keys.contains(id)).firstOrNull;
    final address = pendingRecord?[id] is Map
        ? (pendingRecord?[id] as Map)['address']
        : null;
    if (address is String && address.trim().isNotEmpty) {
      final dialAddress = address == 'dynamic' || address.contains('://')
          ? address
          : 'tcp://$address';
      final addresses = configuration['addresses'] is List
          ? List<String>.from(
              (configuration['addresses'] as List).map((value) => '$value'))
          : <String>['dynamic'];
      if (!addresses.contains(dialAddress)) addresses.insert(0, dialAddress);
      if (!addresses.contains('dynamic')) addresses.add('dynamic');
      configuration['addresses'] = addresses;
    }
    await api.sendObject(
      '/rest/config/devices',
      method: 'POST',
      body: configuration,
    );
  }

  Future<SyncCenterState> _snapshot() async {
    final process = _requireProcess();
    final api = _requireApi();
    await _pollEvents(api);
    final results = await Future.wait<Object>([
      api.getObject('/rest/system/status'),
      api.getObject('/rest/system/connections'),
      api.getObject('/rest/config'),
      api.getList('/rest/config/devices'),
      api.getList('/rest/config/folders'),
      api.getKeyedObjects('/rest/cluster/pending/devices'),
      api.getKeyedObjects('/rest/cluster/pending/folders'),
    ]);
    final status = results[0] as Map<String, dynamic>;
    final connections = results[1] as Map<String, dynamic>;
    final configuration = results[2] as Map<String, dynamic>;
    final devices = results[3] as List<Map<String, dynamic>>;
    final folders = results[4] as List<Map<String, dynamic>>;
    final pendingDevices = results[5] as List<Map<String, dynamic>>;
    final pendingFolders = results[6] as List<Map<String, dynamic>>;
    final localId = '${status['myID'] ?? ''}';
    if (localId.isEmpty) {
      throw const SyncException(
        SyncFailureCode.protocol,
        'Syncthing returned an empty local device ID.',
      );
    }
    final localName = devices
            .where((device) => device['deviceID'] == localId)
            .map((device) => '${device['name'] ?? ''}')
            .where((name) => name.isNotEmpty)
            .firstOrNull ??
        configuration['deviceName']?.toString() ??
        _localDeviceName;
    final connectionMap = _mapAt(connections, 'connections');
    final mappedDevices = devices.map((device) {
      final id = '${device['deviceID'] ?? ''}';
      final local = id == localId;
      final connection = _mapAt(connectionMap, id);
      final paused = device['paused'] == true;
      final connected = local || connection['connected'] == true;
      return SyncDevice(
        id: id,
        name: '${device['name'] ?? id}',
        platform: local ? 'linux' : 'syncthing',
        status: paused
            ? SyncItemStatus.paused
            : connected
                ? SyncItemStatus.idle
                : SyncItemStatus.offline,
        lastSeenAt: _date(connection['at']),
      );
    }).toList(growable: false);

    final folderResults =
        await Future.wait<_FolderSnapshot>(folders.map((folder) async {
      final id = '${folder['id'] ?? ''}';
      final errors =
          await api.getObject('/rest/folder/errors', query: {'folder': id});
      final db = await api.getObject('/rest/db/status', query: {'folder': id});
      return _FolderSnapshot(folder, errors, db);
    }));
    final mappedFolders = <SyncFolder>[];
    final transfers = <SyncTransfer>[];
    final conflicts = <SyncConflict>[];
    final syncedTimes = <DateTime>[];
    var localBytes = 0;
    for (final result in folderResults) {
      final folder = result.config;
      final id = '${folder['id'] ?? ''}';
      final path = '${folder['path'] ?? ''}';
      final paused = folder['paused'] == true;
      final db = result.db;
      final errorEntries = _listAt(result.errors, 'errors');
      final pullErrors = _int(db['pullErrors']);
      final needItems = _int(db['needTotalItems']);
      final globalBytes = _int(db['globalBytes']);
      final inSyncBytes = _int(db['inSyncBytes']);
      final localFolderBytes = _int(db['localBytes']);
      localBytes += localFolderBytes;
      var pathError = '';
      final folderConflicts = <SyncConflict>[];
      if (path.isNotEmpty) {
        try {
          folderConflicts.addAll(_conflictScanner.scan(id, path));
        } on SyncException catch (error) {
          pathError = error.message;
        }
      }
      conflicts.addAll(folderConflicts);
      final state = '${db['state'] ?? ''}';
      final error = errorEntries.isNotEmpty
          ? errorEntries
              .map((entry) => '${entry['path'] ?? ''}: ${entry['error'] ?? ''}')
              .join('; ')
          : pathError;
      final statusForFolder = paused
          ? SyncItemStatus.paused
          : error.isNotEmpty || pullErrors > 0
              ? SyncItemStatus.error
              : folderConflicts.isNotEmpty
                  ? SyncItemStatus.conflict
                  : state == 'idle' && needItems == 0
                      ? SyncItemStatus.idle
                      : SyncItemStatus.syncing;
      if (state == 'idle' && needItems == 0 && error.isEmpty) {
        final changed = _date(db['stateChanged']);
        if (changed != null) syncedTimes.add(changed);
      }
      final metadata = _folderMetadata[id];
      mappedFolders.add(SyncFolder(
        id: id,
        name: '${folder['label'] ?? id}',
        localPath: path,
        remotePath: metadata?.remotePath ?? id,
        status: statusForFolder,
        paused: paused,
        localBytes: localFolderBytes,
        remoteBytes: globalBytes,
        lastSyncedAt: state == 'idle' && needItems == 0
            ? _date(db['stateChanged'])
            : null,
        conflictCount: folderConflicts.length,
        remoteRepoId: metadata?.remoteRepoId ?? id,
        deviceIds: _listAt(folder, 'devices')
            .map((device) => '${device['deviceID'] ?? ''}')
            .where((deviceId) => deviceId.isNotEmpty)
            .toList(growable: false),
        error: error,
      ));
      if (!paused && (state != 'idle' || needItems > 0)) {
        transfers.add(SyncTransfer(
          id: 'syncthing:$id:aggregate',
          folderId: id,
          fileName: '${folder['label'] ?? id} (folder aggregate)',
          direction:
              needItems > 0 ? SyncDirection.download : SyncDirection.upload,
          status: SyncItemStatus.syncing,
          totalBytes: globalBytes,
          transferredBytes:
              inSyncBytes.clamp(0, globalBytes <= 0 ? 0 : globalBytes),
          aggregate: true,
        ));
      }
    }
    _state = SyncCenterState(
      mode: SyncMode.peerToPeer,
      connection: SyncConnectionState.connected,
      deviceName: localName,
      serverUrl: process.apiBaseUrl,
      localDeviceId: localId,
      devices: List<SyncDevice>.unmodifiable(mappedDevices),
      folders: List<SyncFolder>.unmodifiable(mappedFolders),
      transfers: List<SyncTransfer>.unmodifiable(transfers),
      conflicts: List<SyncConflict>.unmodifiable(conflicts),
      pendingDevices:
          List<SyncDevice>.unmodifiable(_pendingDevices(pendingDevices)),
      pendingFolders: List<SyncFolder>.unmodifiable(
          _pendingFolders(pendingFolders, localId)),
      storage: SyncStorageSummary(localUsedBytes: localBytes),
      lastSyncedAt: syncedTimes.isEmpty
          ? null
          : syncedTimes.reduce((a, b) => a.isAfter(b) ? a : b),
      capabilities: syncthingCapabilities,
      credentialPersistence: _credentialPersistence,
    );
    return _state;
  }

  Future<void> _pollEvents(SyncthingApi api) async {
    final events = await api.getList('/rest/events', query: {
      'since': '$_since',
      'timeout': '0',
      'limit': _since == 0 ? '1' : '256',
    });
    for (final event in events) {
      final id = _int(event['id']);
      if (id > _since) _since = id;
    }
  }

  List<SyncDevice> _pendingDevices(List<Map<String, dynamic>> pending) =>
      pending.map((entry) {
        final id = entry.keys.first;
        final record = entry[id];
        final map = record is Map ? record : const {};
        return SyncDevice(
          id: id,
          name: id,
          platform: 'syncthing',
          lastSeenAt: _date(map['time']),
        );
      }).toList(growable: false);

  List<SyncFolder> _pendingFolders(
          List<Map<String, dynamic>> pending, String localId) =>
      pending.map((entry) {
        final id = entry.keys.first;
        final record = entry[id];
        final map = record is Map ? record : const {};
        final offeredBy = map['offeredBy'] is Map
            ? Map<String, dynamic>.from(map['offeredBy'] as Map)
            : const <String, dynamic>{};
        final offer = offeredBy.values.whereType<Map>().firstOrNull;
        final label = '${map['label'] ?? offer?['label'] ?? id}';
        final devices = <String>{
          ..._stringListAt(map, 'deviceIDs'),
          ...offeredBy.keys,
        }.where((device) => device.isNotEmpty && device != localId).toList();
        return SyncFolder(
          id: id,
          name: label,
          localPath: '${map['path'] ?? ''}',
          remotePath: id,
          remoteRepoId: id,
          status: SyncItemStatus.offline,
          deviceIds: devices,
        );
      }).toList(growable: false);

  Future<T> _execute<T>(Future<T> Function() operation) async {
    final previous = _queue;
    final completer = Completer<void>();
    _queue = completer.future;
    await previous;
    try {
      return await operation();
    } catch (error) {
      final mapped = mapSyncthingError(error, secrets: _secrets);
      _log.write(mapped.toString(), secrets: _secrets);
      _state = _state.copyWith(
        connection: SyncConnectionState.error,
        lastError: SyncthingRedactor.redact(mapped.message, _secrets),
      );
      throw mapped;
    } finally {
      completer.complete();
    }
  }

  Set<String> get _secrets => {
        if (_apiKey != null && _apiKey!.isNotEmpty) _apiKey!,
      };

  String _validateDeviceId(String raw) {
    final id = raw.trim();
    if (!RegExp(r'^[A-Z2-7]{7}(?:-[A-Z2-7]{7}){7}$').hasMatch(id)) {
      throw const SyncException(
        SyncFailureCode.invalidPath,
        'Invalid Syncthing device ID.',
      );
    }
    return id;
  }

  String _validateFolderId(String raw) {
    final id = raw.trim();
    if (!RegExp(r'^[A-Za-z0-9._-]{1,128}$').hasMatch(id)) {
      throw const SyncException(
        SyncFailureCode.invalidPath,
        'Invalid Syncthing folder ID.',
      );
    }
    return id;
  }

  String _validateDeviceName(String? raw, {required String fallback}) {
    final name = raw?.trim() ?? '';
    if (name.isEmpty) return fallback;
    if (name.length > 128 || RegExp(r'[\u0000-\u001f\u007f]').hasMatch(name)) {
      throw const SyncException(
        SyncFailureCode.invalidPath,
        'Syncthing device name is too long or contains control characters.',
      );
    }
    return name;
  }
}

class _FolderMetadata {
  const _FolderMetadata({required this.remotePath, required this.remoteRepoId});

  final String remotePath;
  final String remoteRepoId;
}

class _FolderSnapshot {
  const _FolderSnapshot(this.config, this.errors, this.db);

  final Map<String, dynamic> config;
  final Map<String, dynamic> errors;
  final Map<String, dynamic> db;
}

Map<String, dynamic> _mapAt(Object? value, String key) {
  if (value is Map && value[key] is Map) {
    return Map<String, dynamic>.from(value[key] as Map);
  }
  return const {};
}

List<Map<String, dynamic>> _listAt(Object? value, String key) {
  if (value is Map && value[key] is List) {
    return (value[key] as List)
        .whereType<Map>()
        .map((entry) => Map<String, dynamic>.from(entry))
        .toList(growable: false);
  }
  return const [];
}

List<String> _stringListAt(Object? value, String key) {
  if (value is Map && value[key] is List) {
    return (value[key] as List)
        .map((entry) => '$entry')
        .toList(growable: false);
  }
  return const [];
}

int _int(Object? value) =>
    value is int ? value : int.tryParse('${value ?? ''}') ?? 0;

DateTime? _date(Object? value) =>
    value == null ? null : DateTime.tryParse('$value');
