import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive7/core/sync/seafile/seafile_backend.dart';
import 'package:archive7/core/sync/seafile/seafile_client.dart';
import 'package:archive7/core/sync/sync_backend.dart';
import 'package:archive7/core/sync/sync_center_state.dart';
import 'package:archive7/core/sync/sync_credential_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'seafile_test_server.dart';

class LoopbackVault implements SyncVaultGateway {
  final values = <String, String>{};

  @override
  bool get available => true;

  @override
  Future<String?> lookup(String target) async => values[target];

  @override
  Future<bool> remove(String target) async {
    values.remove(target);
    return true;
  }

  @override
  Future<bool> save(String target, String secret, {String? note}) async {
    values[target] = secret;
    return true;
  }
}

class CloseTrackingClient extends http.BaseClient {
  CloseTrackingClient(this._inner);

  final http.Client _inner;
  int closeCalls = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      _inner.send(request);

  @override
  void close() {
    closeCalls++;
    _inner.close();
  }
}

void main() {
  test('real loopback HTTP authenticates and preserves upload/download bytes',
      () async {
    final protocol = SeafileTestServer();
    protocol.repositories.add(const SeafileRepositoryInfo(
      id: 'repo-loopback',
      name: 'Loopback',
      permission: 'rw',
      encrypted: false,
    ));
    final server = await protocol.listen();
    addTearDown(() => server.close(force: true));
    protocol.origin = 'http://127.0.0.1:${server.port}';
    final root =
        await Directory.systemTemp.createTemp('qzip-seafile-loopback-');
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    final credentials = SecureSyncCredentialStore(
      vault: LoopbackVault(),
      persistent: false,
    );
    final backend = SeafileBackend(
      SyncCenterState(
        mode: SyncMode.seafile,
        serverUrl: protocol.origin,
        username: 'alice',
      ),
      credentials,
      clientFactory: http.Client.new,
      pollInterval: const Duration(days: 1),
    );
    addTearDown(backend.disconnect);

    await backend.connect(secret: SeafileTestServer.password);
    final added = await backend.addFolder(SyncFolderInput(
      name: 'Loopback folder',
      localPath: '${root.path}/selected',
      remoteRepoId: 'repo-loopback',
    ));
    final file = File('${added.folders.single.localPath}/bytes.bin');
    final bytes = List<int>.generate(300000, (index) => (index * 31) % 256);
    await file.writeAsBytes(bytes, flush: true);
    final uploaded = await backend.refresh();
    expect(uploaded.lastError, isEmpty);
    expect(protocol.file('repo-loopback', '/bytes.bin'), bytes);

    final replacement =
        List<int>.generate(180000, (index) => 255 - index % 256);
    protocol.putFile('repo-loopback', '/bytes.bin', replacement);
    final downloaded = await backend.refresh();
    expect(downloaded.lastError, isEmpty);
    expect(await file.readAsBytes(), replacement);
    expect(
        protocol.requests.any((request) =>
            request.uri.path.startsWith('/transfer/') &&
            request.authorization != null),
        isFalse);
  });

  test('cancel closes a stalled real HTTP download and removes its .part',
      () async {
    final protocol = SeafileTestServer();
    protocol.repositories.add(const SeafileRepositoryInfo(
      id: 'repo-cancel',
      name: 'Cancel',
      permission: 'rw',
      encrypted: false,
    ));
    protocol.stallDownload = true;
    protocol.downloadStarted = Completer<void>();
    protocol.downloadGate = Completer<void>();
    final bytes = List<int>.generate(2 * 1024 * 1024, (index) => index % 251);
    protocol.putFile('repo-cancel', '/large.bin', bytes);
    final server = await protocol.listen();
    addTearDown(() => server.close(force: true));
    protocol.origin = 'http://127.0.0.1:${server.port}';
    final root = await Directory.systemTemp.createTemp('qzip-seafile-cancel-');
    addTearDown(() async {
      if (!protocol.downloadGate!.isCompleted) {
        protocol.downloadGate!.complete();
      }
      if (await root.exists()) await root.delete(recursive: true);
    });
    final transfers = <SyncTransfer>[];
    final clients = <CloseTrackingClient>[];
    final logs = <String>[];
    final backend = SeafileBackend(
      SyncCenterState(
        mode: SyncMode.seafile,
        serverUrl: protocol.origin,
        username: 'alice',
      ),
      SecureSyncCredentialStore(
        vault: LoopbackVault(),
        persistent: false,
      ),
      clientFactory: () {
        final client = CloseTrackingClient(http.Client());
        clients.add(client);
        return client;
      },
      pollInterval: const Duration(days: 1),
      onStateChanged: (state) => transfers.addAll(state.transfers),
      onLog: logs.add,
    );
    addTearDown(backend.disconnect);
    await backend.connect(secret: SeafileTestServer.password);
    final added = await backend.addFolder(SyncFolderInput(
      name: 'Cancel folder',
      localPath: '${root.path}/selected',
      remoteRepoId: 'repo-cancel',
    ));

    final refreshing = backend.refresh();
    await protocol.downloadStarted!.future.timeout(const Duration(seconds: 5));
    final transfer =
        transfers.lastWhere((item) => item.direction == SyncDirection.download);
    final closeCallsBefore =
        clients.fold<int>(0, (sum, client) => sum + client.closeCalls);
    await backend
        .cancelTransfer(transfer.id)
        .timeout(const Duration(seconds: 5));
    final result = await refreshing.timeout(const Duration(seconds: 5));
    expect(result.transfers, isEmpty);
    expect(result.connection, SyncConnectionState.connected);
    expect(result.lastError, isEmpty);
    expect(result.folders.single.status, SyncItemStatus.idle);
    expect(result.folders.single.error, isEmpty);
    expect(
      clients.fold<int>(0, (sum, client) => sum + client.closeCalls),
      greaterThan(closeCallsBefore),
    );
    expect(await File('${added.folders.single.localPath}/large.bin').exists(),
        isFalse);
    final leftovers = await Directory(added.folders.single.localPath)
        .list()
        .where((entity) => entity.path.endsWith('.part'))
        .toList();
    expect(leftovers, isEmpty);
    expect(logs, contains('seafile.transfer_cancelled'));
    expect(logs.join('\n'), isNot(contains(SeafileTestServer.token)));
    expect(logs.join('\n'), isNot(contains(SeafileTestServer.password)));
    expect(logs.join('\n'), isNot(contains('SIGNED-DO-NOT-LOG')));
    protocol.downloadGate!.complete();
  });

  test('backend timer polls itself and disconnect stops it', () async {
    final protocol = SeafileTestServer();
    protocol.repositories.add(const SeafileRepositoryInfo(
      id: 'repo-timer',
      name: 'Timer',
      permission: 'rw',
      encrypted: false,
    ));
    final server = await protocol.listen();
    addTearDown(() => server.close(force: true));
    protocol.origin = 'http://127.0.0.1:${server.port}';
    final root = await Directory.systemTemp.createTemp('qzip-seafile-timer-');
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    final nextPoll = Completer<void>();
    SyncFolder? selected;
    final backend = SeafileBackend(
      SyncCenterState(
        mode: SyncMode.seafile,
        serverUrl: protocol.origin,
        username: 'alice',
      ),
      SecureSyncCredentialStore(
        vault: LoopbackVault(),
        persistent: false,
      ),
      clientFactory: http.Client.new,
      pollInterval: const Duration(milliseconds: 100),
      onStateChanged: (state) {
        final folder =
            state.folders.where((item) => item.id == selected?.id).firstOrNull;
        if (folder?.lastSyncedAt != null && !nextPoll.isCompleted) {
          nextPoll.complete();
        }
      },
    );
    addTearDown(backend.disconnect);
    await backend.connect(secret: SeafileTestServer.password);
    selected = (await backend.addFolder(SyncFolderInput(
      name: 'Timer folder',
      localPath: '${root.path}/selected',
      remoteRepoId: 'repo-timer',
    )))
        .folders
        .single;
    await nextPoll.future.timeout(const Duration(seconds: 5));
    await backend.disconnect();
    final count = protocol.requests.length;
    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect(protocol.requests.length, count);
  });

  test('HTTP timeout maps to retryable timeout', () async {
    final client = MockClient.streaming((request, body) async {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      return http.StreamedResponse(Stream.value(utf8.encode('"pong"')), 200);
    });
    final seafile = SeafileClient(
      serverOrigin: 'http://127.0.0.1:8000',
      control: SeafileRequestControl(),
      clientFactory: () => client,
      requestTimeout: const Duration(milliseconds: 10),
    )..setToken('test-token');
    await expectLater(
      seafile.ping(),
      throwsA(isA<SyncException>()
          .having((error) => error.code, 'code', SyncFailureCode.timeout)
          .having((error) => error.retryable, 'retryable', isTrue)),
    );
  });
}
