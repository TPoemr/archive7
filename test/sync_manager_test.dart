import 'dart:async';

import 'package:archive7/core/sync/sync_backend.dart';
import 'package:archive7/core/sync/sync_center_state.dart';
import 'package:archive7/core/sync/sync_credential_store.dart';
import 'package:archive7/core/sync/sync_manager.dart';
import 'package:archive7/core/sync/seafile/seafile_backend.dart'
    show seafileCredentialTarget;
import 'package:flutter_test/flutter_test.dart';

class _Vault implements SyncVaultGateway {
  _Vault({this.available = true, this.failWrite = false});
  @override
  final bool available;
  final bool failWrite;
  final values = <String, String>{};

  @override
  Future<bool> save(String target, String secret, {String? note}) async {
    if (failWrite) return false;
    values[target] = secret;
    return true;
  }

  @override
  Future<String?> lookup(String target) async => values[target];

  @override
  Future<bool> remove(String target) async => values.remove(target) != null;
}

class _Backend implements SyncBackend {
  _Backend(this.config, this.credentials);
  final SyncCenterState config;
  final SecureSyncCredentialStore credentials;
  int connectCalls = 0;
  int disconnectCalls = 0;
  int resolveCalls = 0;
  List<SyncConflict> conflicts = const [];
  Completer<SyncCenterState>? gate;

  @override
  SyncCapabilities get capabilities => const SyncCapabilities(
        folderSync: true,
        conflictResolution: true,
      );

  @override
  Future<SyncCenterState> connect({String? secret}) async {
    connectCalls++;
    if (gate != null) return gate!.future;
    return config.copyWith(
      connection: SyncConnectionState.connected,
      capabilities: capabilities,
      conflicts: conflicts,
    );
  }

  @override
  Future<SyncCenterState> refresh() async => config.copyWith(
        connection: SyncConnectionState.connected,
        capabilities: capabilities,
        conflicts: conflicts,
      );

  @override
  Future<void> disconnect() async => disconnectCalls++;

  @override
  Future<SyncCenterState> addDevice(String deviceId, {String? name}) async =>
      config;
  @override
  Future<SyncCenterState> acceptPendingDevice(String deviceId) async => config;
  @override
  Future<SyncCenterState> addFolder(SyncFolderInput input) async => config;
  @override
  Future<SyncCenterState> setFolderPaused(String folderId, bool paused) async =>
      config;
  @override
  Future<void> cancelTransfer(String transferId) async {}
  @override
  Future<SyncCenterState> resolveConflict(
    SyncConflict conflict,
    ConflictResolutionPolicy policy,
  ) async {
    resolveCalls++;
    conflicts = conflicts.where((item) => item.id != conflict.id).toList();
    return config.copyWith(conflicts: conflicts);
  }

  @override
  Future<List<SyncRepository>> listRepositories() async => const [];
}

void main() {
  test('凭据保存后回读验证，失败时明确降级为会话', () async {
    final good = SecureSyncCredentialStore(vault: _Vault());
    expect(await good.save('sync:test', 'secret'),
        SyncCredentialPersistence.persistent);
    expect(await good.read('sync:test'), 'secret');

    final bad = SecureSyncCredentialStore(vault: _Vault(failWrite: true));
    expect(await bad.save('sync:test', 'secret'),
        SyncCredentialPersistence.sessionOnly);
    expect(await bad.read('sync:test'), 'secret');
  });

  test('无安全存储时不假装持久化', () async {
    final store = SecureSyncCredentialStore(vault: _Vault(available: false));
    expect(await store.save('sync:test', 'secret'),
        SyncCredentialPersistence.sessionOnly);
    await store.remove('sync:test');
    expect(await store.read('sync:test'), isNull);
  });

  test('重复连接复用单飞，断开阻止过期回调', () async {
    const config = SyncCenterState(mode: SyncMode.peerToPeer);
    final credentials = SecureSyncCredentialStore(persistent: false);
    final backend = _Backend(config, credentials);
    backend.gate = Completer<SyncCenterState>();
    final manager = SyncManager(
      initial: config,
      backendFactory: (state, store) => backend,
      credentials: credentials,
    );
    addTearDown(manager.dispose);
    await manager.configure(SyncMode.peerToPeer);
    final first = manager.connect();
    final second = manager.connect();
    expect(backend.connectCalls, 1);
    await manager.disconnect();
    backend.gate!
        .complete(config.copyWith(connection: SyncConnectionState.connected));
    await Future.wait([first, second]);
    expect(manager.state.connection, SyncConnectionState.disconnected);
    expect(backend.disconnectCalls, greaterThanOrEqualTo(1));
  });

  test('同一模式重新配置保留文件夹，切换模式清空', () async {
    const folder = SyncFolder(
      id: 'f1',
      name: 'Docs',
      localPath: '/tmp/docs',
      remotePath: '',
    );
    final manager = SyncManager(
      initial: const SyncCenterState(
        mode: SyncMode.peerToPeer,
        folders: [folder],
      ),
      backendFactory: (state, store) => _Backend(state, store),
      credentials: SecureSyncCredentialStore(persistent: false),
    );
    addTearDown(manager.dispose);
    await manager.configure(SyncMode.peerToPeer, deviceName: 'Renamed');
    expect(manager.state.folders.single.id, 'f1');
    expect(manager.state.deviceName, 'Renamed');
    await manager.configure(SyncMode.seafile,
        serverUrl: 'https://cloud.example.com', username: 'alice');
    expect(manager.state.folders, isEmpty);
  });

  test('自动冲突策略在新冲突出现时调用后端裁决', () async {
    final conflict = SyncConflict(
      id: 'c1',
      folderId: 'f1',
      path: 'note.txt',
      detectedAt: DateTime(2026, 1, 2),
    );
    const config = SyncCenterState(
      mode: SyncMode.peerToPeer,
      autoConflictPolicy: ConflictResolutionPolicy.newest,
    );
    final credentials = SecureSyncCredentialStore(persistent: false);
    final backend = _Backend(config, credentials)..conflicts = [conflict];
    final manager = SyncManager(
      initial: config,
      backendFactory: (state, store) => backend,
      credentials: credentials,
    );
    addTearDown(manager.dispose);
    await manager.connect();
    await manager.refresh();
    await Future<void>.delayed(Duration.zero);

    expect(backend.resolveCalls, 1);
    expect(manager.state.conflicts, isEmpty);
    expect(manager.state.autoConflictPolicy, ConflictResolutionPolicy.newest);
  });

  test('连接异常进入错误状态并保留可读信息', () async {
    final manager = SyncManager(
      initial: const SyncCenterState(mode: SyncMode.peerToPeer),
      backendFactory: (state, store) => _FailingBackend(state, store),
      credentials: SecureSyncCredentialStore(persistent: false),
    );
    addTearDown(manager.dispose);
    await manager.connect();
    expect(manager.state.connection, SyncConnectionState.error);
    expect(manager.state.lastError, contains('内核不存在'));
  });

  test('凭据 target 不含明文服务器地址或用户名', () {
    final target =
        seafileCredentialTarget('https://cloud.example.com', 'alice');
    expect(target, startsWith('sync:seafile:'));
    expect(target, isNot(contains('example')));
    expect(target, isNot(contains('alice')));
  });
}

class _FailingBackend extends _Backend {
  _FailingBackend(super.config, super.credentials);

  @override
  Future<SyncCenterState> connect({String? secret}) async {
    throw const SyncException(SyncFailureCode.sidecarMissing, '内核不存在');
  }
}
