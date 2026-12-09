import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'seafile/seafile_backend.dart' show seafileCredentialTarget;
import 'sync_backend.dart';
import 'sync_center_state.dart';
import 'sync_credential_store.dart';

typedef SyncBackendFactory = SyncBackend Function(
  SyncCenterState config,
  SecureSyncCredentialStore credentials,
);

class SyncManager {
  SyncManager({
    required SyncCenterState initial,
    required SyncBackendFactory backendFactory,
    SecureSyncCredentialStore? credentials,
    this.refreshInterval = const Duration(seconds: 2),
  })  : _state = initial,
        _backendFactory = backendFactory,
        _credentials = credentials ?? SecureSyncCredentialStore();

  SyncCenterState _state;
  final SyncBackendFactory _backendFactory;
  final SecureSyncCredentialStore _credentials;
  final Duration refreshInterval;
  final _changes = StreamController<SyncCenterState>.broadcast(sync: true);
  SyncBackend? _backend;
  Timer? _pollTimer;
  Future<void>? _connectFlight;
  Future<void>? _refreshFlight;
  Future<void>? _conflictFlight;
  final Set<String> _autoConflictAttempts = {};
  int _generation = 0;
  bool _disposed = false;

  SyncCenterState get state => _state;
  Stream<SyncCenterState> get changes => _changes.stream;
  bool get isSupported =>
      !kIsWeb && (Platform.isLinux || Platform.isMacOS || Platform.isWindows);
  bool get connected => _backend != null && _state.connected;

  void restoreConfig(SyncCenterState config) {
    _generation++;
    _pollTimer?.cancel();
    _pollTimer = null;
    final previous = _backend;
    _backend = null;
    if (previous != null) unawaited(previous.disconnect());
    _state = config.copyWith(connection: SyncConnectionState.disconnected);
    _emit();
  }

  Future<void> configure(
    SyncMode mode, {
    String deviceName = '本机',
    String serverUrl = '',
    String username = '',
  }) async {
    final previous = _state;
    await disconnect();
    final nextGeneration = ++_generation;
    final preserveFolders = mode == previous.mode &&
        (mode != SyncMode.seafile ||
            (previous.serverUrl == serverUrl && previous.username == username));
    _state = SyncCenterState(
      mode: mode,
      deviceName: deviceName,
      serverUrl: serverUrl,
      username: username,
      folders: preserveFolders ? _state.folders : const [],
      autoConflictPolicy: _state.autoConflictPolicy,
    );
    _emit();
    if (mode == SyncMode.unconfigured || nextGeneration != _generation) return;
    if (mode == SyncMode.seafile &&
        (previous.mode != mode ||
            previous.serverUrl != serverUrl ||
            previous.username != username)) {
      await _credentials.remove(seafileCredentialTarget(serverUrl, username));
    }
  }

  Future<void> connect({String? secret}) async {
    if (_disposed || !_state.configured) return;
    if (connected) {
      await refresh();
      return;
    }
    final existing = _connectFlight;
    if (existing != null) return existing;
    final generation = _generation;
    final flight = _connect(generation, secret);
    _connectFlight = flight;
    try {
      await flight;
    } finally {
      if (identical(_connectFlight, flight)) _connectFlight = null;
    }
  }

  Future<void> _connect(int generation, String? secret) async {
    final config = _state;
    _publish(_state.copyWith(
      connection: SyncConnectionState.connecting,
      lastError: '',
      clearLastError: true,
      transfers: const [],
      conflicts: const [],
    ));
    try {
      final backend = _backendFactory(config, _credentials);
      _backend = backend;
      final connected = await backend.connect(secret: secret);
      if (_disposed || generation != _generation) {
        await backend.disconnect();
        return;
      }
      _state = connected.copyWith(
        connection: SyncConnectionState.connected,
        lastError: '',
        clearLastError: true,
        autoConflictPolicy: config.autoConflictPolicy,
      );
      _emit();
      _startPolling(generation);
    } catch (error) {
      if (_disposed || generation != _generation) return;
      await _backend?.disconnect();
      _backend = null;
      _publish(_state.copyWith(
        connection: SyncConnectionState.error,
        lastError: describeSyncError(error),
        transfers: const [],
      ));
    }
  }

  void _startPolling(int generation) {
    _pollTimer?.cancel();
    if (_state.mode != SyncMode.peerToPeer) return;
    _pollTimer = Timer.periodic(refreshInterval, (_) {
      if (_disposed || generation != _generation || !connected) return;
      unawaited(refresh());
    });
  }

  void acceptBackendState(SyncCenterState state) {
    if (_disposed || _backend == null) return;
    _publish(state);
  }

  Future<void> refresh() async {
    if (_disposed || _backend == null || !connected) return;
    final existing = _refreshFlight;
    if (existing != null) return existing;
    final generation = _generation;
    final flight = _refresh(generation);
    _refreshFlight = flight;
    try {
      await flight;
    } finally {
      if (identical(_refreshFlight, flight)) _refreshFlight = null;
    }
  }

  Future<void> _refresh(int generation) async {
    try {
      final snapshot = await _backend!.refresh();
      if (_disposed || generation != _generation) return;
      _publish(snapshot.copyWith(connection: SyncConnectionState.connected));
    } catch (error) {
      if (_disposed || generation != _generation) return;
      _publish(_state.copyWith(lastError: describeSyncError(error)));
    }
  }

  Future<void> addDevice(String deviceId, {String? name}) =>
      _run((backend) => backend.addDevice(deviceId, name: name));

  Future<void> acceptPendingDevice(String deviceId) =>
      _run((backend) => backend.acceptPendingDevice(deviceId));

  Future<void> addFolder(SyncFolderInput input) =>
      _run((backend) => backend.addFolder(input));

  Future<void> setFolderPaused(String folderId, bool paused) =>
      _run((backend) => backend.setFolderPaused(folderId, paused));

  Future<void> setConflictPolicy(ConflictResolutionPolicy policy) async {
    _autoConflictAttempts.clear();
    _publish(_state.copyWith(autoConflictPolicy: policy));
    if (connected) await resolveConflicts(policy);
  }

  Future<void> resolveConflict(
    SyncConflict conflict,
    ConflictResolutionPolicy policy,
  ) =>
      _run((backend) => backend.resolveConflict(conflict, policy));

  Future<void> resolveConflicts(ConflictResolutionPolicy policy) async {
    if (_disposed || _backend == null || !connected) return;
    final existing = _conflictFlight;
    if (existing != null) return existing;
    final backend = _backend!;
    final targets = _state.conflicts
        .where((conflict) =>
            !_autoConflictAttempts.contains('${conflict.id}:${policy.name}'))
        .toList(growable: false);
    if (targets.isEmpty) return;
    final flight = _resolveConflictBatch(backend, policy, targets);
    _conflictFlight = flight;
    try {
      await flight;
    } finally {
      if (identical(_conflictFlight, flight)) _conflictFlight = null;
    }
  }

  Future<void> _resolveConflictBatch(
    SyncBackend backend,
    ConflictResolutionPolicy policy,
    List<SyncConflict> targets,
  ) async {
    for (final conflict in targets) {
      if (_disposed ||
          !identical(backend, _backend) ||
          _state.autoConflictPolicy != policy) {
        return;
      }
      _autoConflictAttempts.add('${conflict.id}:${policy.name}');
      try {
        final next = await backend.resolveConflict(conflict, policy);
        if (_disposed || !identical(backend, _backend)) return;
        _publish(next.copyWith(connection: SyncConnectionState.connected));
      } catch (error) {
        if (_disposed || !identical(backend, _backend)) return;
        _publish(_state.copyWith(lastError: describeSyncError(error)));
        return;
      }
    }
  }

  void _maybeAutoResolve() {
    final policy = _state.autoConflictPolicy;
    if (_disposed ||
        _backend == null ||
        _conflictFlight != null ||
        policy == ConflictResolutionPolicy.manual ||
        policy == ConflictResolutionPolicy.keepBoth) {
      return;
    }
    final hasNew = _state.conflicts.any((conflict) =>
        !_autoConflictAttempts.contains('${conflict.id}:${policy.name}'));
    if (hasNew) unawaited(resolveConflicts(policy));
  }

  Future<void> cancelTransfer(String transferId) async {
    try {
      await _backend?.cancelTransfer(transferId);
    } catch (error) {
      _publish(_state.copyWith(lastError: describeSyncError(error)));
    }
  }

  Future<List<SyncRepository>> listRepositories() async {
    if (_backend == null || !connected) return const [];
    try {
      return await _backend!.listRepositories();
    } catch (error) {
      _publish(_state.copyWith(lastError: describeSyncError(error)));
      return const [];
    }
  }

  Future<void> _run(
      Future<SyncCenterState> Function(SyncBackend) operation) async {
    final backend = _backend;
    if (backend == null || !connected || _disposed) return;
    try {
      final next = await operation(backend);
      if (_disposed || !identical(backend, _backend)) return;
      _publish(next.copyWith(connection: SyncConnectionState.connected));
    } catch (error) {
      if (_disposed || !identical(backend, _backend)) return;
      _publish(_state.copyWith(lastError: describeSyncError(error)));
    }
  }

  Future<void> disconnect() async {
    _generation++;
    _pollTimer?.cancel();
    _pollTimer = null;
    final backend = _backend;
    _backend = null;
    if (backend != null) {
      try {
        await backend.disconnect();
      } catch (_) {}
    }
    if (_disposed) return;
    _publish(_state.copyWith(
      connection: SyncConnectionState.disconnected,
      devices: const [],
      transfers: const [],
      conflicts: const [],
      pendingDevices: const [],
      pendingFolders: const [],
      storage: const SyncStorageSummary(),
      clearLastSyncedAt: true,
    ));
  }

  Future<void> clearCredentials() async {
    if (_state.mode == SyncMode.seafile) {
      await _credentials
          .remove(seafileCredentialTarget(_state.serverUrl, _state.username));
    } else if (_state.mode == SyncMode.peerToPeer) {
      await _credentials.remove(syncthingApiKeyTarget);
    }
  }

  void _publish(SyncCenterState next) {
    if (_disposed) return;
    _state = next.copyWith(autoConflictPolicy: _state.autoConflictPolicy);
    _emit();
    _maybeAutoResolve();
  }

  void _emit() {
    if (!_disposed) _changes.add(_state);
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _pollTimer?.cancel();
    await _backend?.disconnect();
    _backend = null;
    await _changes.close();
  }
}

const syncthingApiKeyTarget = 'sync:syncthing:api-key';

String describeSyncError(Object error) => error is SyncException
    ? error.message
    : error.toString().replaceAll(RegExp(r'\s+'), ' ').trim();
