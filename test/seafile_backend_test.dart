import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive7/core/sync/seafile/seafile_backend.dart';
import 'package:archive7/core/sync/seafile/seafile_client.dart';
import 'package:archive7/core/sync/seafile/seafile_models.dart';
import 'package:archive7/core/sync/sync_backend.dart';
import 'package:archive7/core/sync/sync_center_state.dart';
import 'package:archive7/core/sync/sync_credential_store.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter_test/flutter_test.dart';

import 'seafile_test_server.dart';

class MemoryVault implements SyncVaultGateway {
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

class Harness {
  Harness(this.server, this.root, this.vault, this.backend);

  final SeafileTestServer server;
  final Directory root;
  final MemoryVault vault;
  final SeafileBackend backend;

  static Future<Harness> create({
    List<SeafileRepositoryInfo>? repositories,
    String? serverOrigin,
    void Function(SyncCenterState)? onState,
    List<String>? logs,
    List<SyncFolder> folders = const [],
    bool persistent = false,
  }) async {
    final temp = await Directory.systemTemp.createTemp('qzip-seafile-test-');
    final server =
        SeafileTestServer(origin: serverOrigin ?? 'http://127.0.0.1:8000');
    server.repositories.addAll(repositories ??
        [
          const SeafileRepositoryInfo(
              id: 'repo-1', name: 'Docs', permission: 'rw', encrypted: false)
        ]);
    final vault = MemoryVault();
    final credentials = SecureSyncCredentialStore(
      vault: vault,
      persistent: persistent,
    );
    final backend = SeafileBackend(
      SyncCenterState(
        mode: SyncMode.seafile,
        serverUrl: server.origin,
        username: 'alice',
        folders: folders,
      ),
      credentials,
      clientFactory: server.client,
      pollInterval: const Duration(days: 1),
      onStateChanged: onState,
      onLog: logs?.add,
    );
    return Harness(server, temp, vault, backend);
  }

  Future<SyncFolder> addFolder(
      {String remotePath = '', String? localPath}) async {
    final state = await backend.addFolder(SyncFolderInput(
      name: 'Selected folder',
      localPath: localPath ?? '${root.path}/sync',
      remotePath: remotePath,
      remoteRepoId: 'repo-1',
    ));
    return state.folders.single;
  }

  Future<void> dispose() async {
    await backend.disconnect();
    if (await root.exists()) await root.delete(recursive: true);
  }
}

void main() {
  group('Seafile REST and credentials', () {
    test('connect requires a secret without token, then reuses secure token',
        () async {
      final harness = await Harness.create(persistent: true);
      addTearDown(harness.dispose);
      await expectLater(
        harness.backend.connect(),
        throwsA(isA<SyncException>().having(
          (error) => error.code,
          'code',
          SyncFailureCode.credentialUnavailable,
        )),
      );
      expect(
          harness.server.requests
              .where((request) => request.uri.path == '/api2/auth-token/'),
          isEmpty);

      final state =
          await harness.backend.connect(secret: SeafileTestServer.password);
      expect(state.connection, SyncConnectionState.connected);
      expect(state.credentialPersistence, SyncCredentialPersistence.persistent);
      expect(state.devices, hasLength(2));
      expect(state.devices.every((device) => device.id.isNotEmpty), isTrue);
      expect(state.devices.last.platform, 'Seafile');
      expect(state.storage.remoteUsedBytes, 321);
      expect(state.storage.remoteQuotaBytes, 10000);
      final auth = harness.server.requests
          .singleWhere((request) => request.uri.path == '/api2/auth-token/');
      final form = Uri.splitQueryString(utf8.decode(auth.body));
      expect(form['username'], 'alice');
      expect(form['password'], SeafileTestServer.password);
      expect(auth.authorization, isNull);
      final target =
          'sync:seafile:${crypto.sha256.convert(utf8.encode('${harness.server.origin}alice'))}';
      expect(harness.vault.values.keys, [target]);
      expect(harness.vault.values[target], SeafileTestServer.token);
      expect(harness.vault.values.values,
          everyElement(isNot(contains(SeafileTestServer.password))));
      expect(jsonEncode(state.toJson()),
          isNot(contains(SeafileTestServer.password)));
      expect(
          jsonEncode(state.toJson()), isNot(contains(SeafileTestServer.token)));

      await harness.backend.disconnect();
      harness.server.requests.clear();
      final restarted = await Harness.create(
        serverOrigin: harness.server.origin,
        repositories: harness.server.repositories,
        persistent: true,
      );
      addTearDown(restarted.dispose);
      restarted.vault.values.addAll(harness.vault.values);
      final restored =
          await restarted.backend.connect(secret: 'wrong-password');
      expect(restored.connected, isTrue);
      expect(
          restarted.server.requests
              .any((request) => request.uri.path == '/api2/auth-token/'),
          isFalse);
    });

    test('an expired saved token is replaced without exposing credentials',
        () async {
      final logs = <String>[];
      final harness = await Harness.create(
        persistent: true,
        logs: logs,
      );
      addTearDown(harness.dispose);
      const expiredToken = 'expired-token-DO-NOT-LOG';
      final target =
          'sync:seafile:${crypto.sha256.convert(utf8.encode('${harness.server.origin}alice'))}';
      harness.vault.values[target] = expiredToken;

      final state =
          await harness.backend.connect(secret: SeafileTestServer.password);
      expect(state.connection, SyncConnectionState.connected);
      expect(harness.vault.values[target], SeafileTestServer.token);
      expect(
        harness.server.requests
            .where((request) => request.uri.path == '/api2/auth-token/'),
        hasLength(1),
      );
      final output = '${jsonEncode(state.toJson())}\n${logs.join('\n')}';
      expect(output, isNot(contains(expiredToken)));
      expect(output, isNot(contains(SeafileTestServer.token)));
      expect(output, isNot(contains(SeafileTestServer.password)));
    });

    test('connect and sync are single-flight', () async {
      final harness = await Harness.create();
      addTearDown(harness.dispose);
      final first = harness.backend.connect(secret: SeafileTestServer.password);
      final second =
          harness.backend.connect(secret: SeafileTestServer.password);
      expect(identical(first, second),
          isFalse); // whenComplete wrappers are distinct
      await Future.wait([first, second]);
      expect(
          harness.server.requests
              .where((request) => request.uri.path == '/api2/auth-token/'),
          hasLength(1));
      await harness.addFolder();
      final refresh1 = harness.backend.refresh();
      final refresh2 = harness.backend.refresh();
      await Future.wait([refresh1, refresh2]);
      expect(
          harness.server.requests.where(
              (request) => request.uri.path == '/api2/repos/repo-1/dir/'),
          hasLength(2));
    });

    test('HTTP errors map without leaking response details', () {
      expect(
          mapSeafileError(const SyncException(SyncFailureCode.notFound, 'safe'))
              .code,
          SyncFailureCode.notFound);
      expect(
          mapSeafileError(TimeoutException('token=${SeafileTestServer.token}'))
              .message,
          isNot(contains(SeafileTestServer.token)));
      expect(mapSeafileError(const FormatException('sig=SECRET')).message,
          isNot(contains('SECRET')));
      expect(mapSeafileError(StateError('Authorization: Token secret')).message,
          isNot(contains('secret')));
    });
  });

  group('Seafile bidirectional synchronization', () {
    test('new upload never overwrites a file created during transfer',
        () async {
      final harness = await Harness.create();
      addTearDown(harness.dispose);
      harness.server
          .putFile('repo-1', '/race.txt', utf8.encode('server version'));
      final control = SeafileRequestControl();
      addTearDown(control.cancel);
      final client = SeafileClient(
        serverOrigin: harness.server.origin,
        control: control,
        clientFactory: harness.server.client,
      )..setToken(SeafileTestServer.token);
      await expectLater(
        client.upload(
          repoId: 'repo-1',
          remotePath: '/race.txt',
          filePath: '/tmp/race.txt',
          size: 6,
          body: Stream.value(utf8.encode('local')),
          onProgress: (_, __) {},
          replace: false,
        ),
        throwsA(isA<SyncException>()
            .having((error) => error.code, 'code', SyncFailureCode.conflict)),
      );
      expect(harness.server.file('repo-1', '/race.txt'),
          utf8.encode('server version'));
      expect(
          harness.server.file('repo-1', '/race(1).txt'), utf8.encode('local'));
    });

    test('streams binary upload/download with progress and nested paths',
        () async {
      final observed = <SyncTransfer>[];
      final logs = <String>[];
      final harness = await Harness.create(
        onState: (state) => observed.addAll(state.transfers),
        logs: logs,
      );
      addTearDown(harness.dispose);
      await harness.backend.connect(secret: SeafileTestServer.password);
      final folder = await harness.addFolder();
      final local = File('${folder.localPath}/nested/二进制 file.bin');
      await local.parent.create(recursive: true);
      final bytes = List<int>.generate(256 * 1024 + 17, (index) => index % 256);
      await local.writeAsBytes(bytes, flush: true);

      final uploaded = await harness.backend.refresh();
      expect(uploaded.lastError, isEmpty);
      expect(harness.server.file('repo-1', '/nested/二进制 file.bin'), bytes);
      expect(
          observed.any((transfer) =>
              transfer.direction == SyncDirection.upload &&
              transfer.transferredBytes == bytes.length),
          isTrue);
      expect(observed.any((transfer) => transfer.bytesPerSecond >= 0), isTrue);
      expect(harness.server.hasDirectory('repo-1', '/nested'), isTrue);
      final uploadRequest = harness.server.requests
          .singleWhere((request) => request.uri.path == '/transfer/upload');
      expect(uploadRequest.authorization, isNull);
      expect(uploadRequest.uri.queryParameters['ret-json'], '1');
      expect(uploadRequest.body.length, greaterThan(bytes.length));
      final multipart = latin1.decode(uploadRequest.body, allowInvalid: false);
      expect(multipart, contains('name="parent_dir"\r\n\r\n/nested/\r\n'));
      expect(multipart, isNot(contains('name="relative_path"')));

      final remoteBytes =
          utf8.encode('remote version with exact bytes\u0000\u0001');
      harness.server.putFile('repo-1', '/nested/二进制 file.bin', remoteBytes);
      observed.clear();
      final downloaded = await harness.backend.refresh();
      expect(downloaded.lastError, isEmpty);
      expect(await local.readAsBytes(), remoteBytes);
      expect(
          harness.server.file('repo-1', '/nested/二进制 file.bin'), remoteBytes);
      expect(
          observed.any((transfer) =>
              transfer.direction == SyncDirection.download &&
              transfer.transferredBytes == remoteBytes.length),
          isTrue);
      final downloadRequest = harness.server.requests
          .singleWhere((request) => request.uri.path == '/transfer/download');
      expect(downloadRequest.authorization, isNull);
      expect(downloaded.folders.single.localBytes,
          bytes.length + remoteBytes.length - bytes.length);
      expect(logs.join('\n'), isNot(contains(SeafileTestServer.token)));
      expect(logs.join('\n'), isNot(contains('SIGNED-DO-NOT-LOG')));
    });

    test('falls back to streamed SHA256 when listing has no hash', () async {
      final harness = await Harness.create();
      addTearDown(harness.dispose);
      harness.server.exposeHash = false;
      final bytes = utf8.encode('hash fallback');
      harness.server.putFile('repo-1', '/fallback.bin', bytes);
      await harness.backend.connect(secret: SeafileTestServer.password);
      await harness.addFolder();
      final result = await harness.backend.refresh();
      expect(result.lastError, isEmpty);
      expect(
          await File('${result.folders.single.localPath}/fallback.bin')
              .readAsBytes(),
          bytes);
      expect(
          harness.server.requests
              .where((request) => request.uri.path == '/transfer/download'),
          isNotEmpty);
      final downloadsAfterFirst = harness.server.requests
          .where((request) => request.uri.path == '/transfer/download')
          .length;
      await harness.backend.refresh();
      expect(
          harness.server.requests
              .where((request) => request.uri.path == '/transfer/download')
              .length,
          downloadsAfterFirst,
          reason: '未变化远端文件必须复用快照哈希，不能每轮重新下载');
    });

    test('simultaneous edits preserve local and download a conflict copy',
        () async {
      final harness = await Harness.create();
      addTearDown(harness.dispose);
      await harness.backend.connect(secret: SeafileTestServer.password);
      final folder = await harness.addFolder();
      final file = File('${folder.localPath}/both.txt');
      await file.writeAsString('base');
      await harness.backend.refresh();
      await file.writeAsString('local edit');
      harness.server.putFile('repo-1', '/both.txt', utf8.encode('remote edit'));

      final result = await harness.backend.refresh();
      expect(await file.readAsString(), 'local edit');
      expect(utf8.decode(harness.server.file('repo-1', '/both.txt')!),
          'remote edit');
      expect(result.conflicts, hasLength(1));
      expect(result.conflicts.single.path, 'both.txt');
      expect(result.folders.single.conflictCount, 1);
      final copies = await Directory(folder.localPath)
          .list()
          .where((entity) =>
              entity is File && entity.path.contains('.sync-conflict-'))
          .toList();
      expect(copies, hasLength(1));
      expect(await (copies.single as File).readAsString(), 'remote edit');
      final snapshot =
          await File('${folder.localPath}/${SeafileSnapshotStore.fileName}')
              .readAsString();
      expect(snapshot, isNot(contains(SeafileTestServer.password)));
      expect(snapshot, isNot(contains(SeafileTestServer.token)));

      final again = await harness.backend.refresh();
      expect(again.conflicts, hasLength(1));
      expect(again.transfers, isEmpty);
      expect(again.conflicts.single.conflictPath, isNotEmpty);

      final resolved = await harness.backend.resolveConflict(
        again.conflicts.single,
        ConflictResolutionPolicy.keepLocal,
      );
      expect(resolved.conflicts, isEmpty);
      expect(await file.readAsString(), 'local edit');
      expect(utf8.decode(harness.server.file('repo-1', '/both.txt')!),
          'local edit');
      expect(await copies.single.exists(), isFalse);
      expect(
          await Directory('${folder.localPath}/.a7-conflict-archive').exists(),
          isTrue);
    });

    test('deletes require a confirmed snapshot and remote failure is not empty',
        () async {
      final harness = await Harness.create();
      addTearDown(harness.dispose);
      await harness.backend.connect(secret: SeafileTestServer.password);
      final folder = await harness.addFolder();
      final file = File('${folder.localPath}/delete.txt');
      await file.writeAsString('confirmed');
      await harness.backend.refresh();
      expect(harness.server.file('repo-1', '/delete.txt'), isNotNull);

      await file.delete();
      harness.server.directoryStatus = 500;
      final failed = await harness.backend.refresh();
      expect(failed.folders.single.status, SyncItemStatus.error);
      expect(harness.server.file('repo-1', '/delete.txt'), isNotNull);

      harness.server.directoryStatus = null;
      final recovered = await harness.backend.refresh();
      expect(recovered.lastError, isEmpty);
      expect(harness.server.file('repo-1', '/delete.txt'), isNull);

      harness.server
          .putFile('repo-1', '/from-remote.txt', utf8.encode('remote'));
      await harness.backend.refresh();
      expect(await File('${folder.localPath}/from-remote.txt').readAsString(),
          'remote');
      harness.server.nodes['repo-1']!.remove('from-remote.txt');
      final afterRemoteDelete = await harness.backend.refresh();
      expect(afterRemoteDelete.lastError, isEmpty);
      expect(afterRemoteDelete.folders.single.status, SyncItemStatus.idle);
      expect(
          await File('${folder.localPath}/from-remote.txt').exists(), isFalse);
    });

    test('pause skips all polling requests until resumed', () async {
      final harness = await Harness.create();
      addTearDown(harness.dispose);
      await harness.backend.connect(secret: SeafileTestServer.password);
      final folder = await harness.addFolder();
      final paused = await harness.backend.setFolderPaused(folder.id, true);
      expect(paused.folders.single.paused, isTrue);
      harness.server.requests.clear();
      await harness.backend.refresh();
      expect(harness.server.requests, isEmpty);
      final resumed = await harness.backend.setFolderPaused(folder.id, false);
      expect(resumed.folders.single.paused, isFalse);
      await harness.backend.refresh();
      expect(harness.server.requests, isNotEmpty);
    });

    test(
        'disconnect prevents a delayed connection callback from polluting state',
        () async {
      final harness = await Harness.create();
      addTearDown(harness.dispose);
      final connecting =
          harness.backend.connect(secret: SeafileTestServer.password);
      final cancelled = expectLater(
          connecting,
          throwsA(isA<SyncException>().having(
              (error) => error.code, 'code', SyncFailureCode.cancelled)));
      await harness.backend.disconnect();
      await cancelled;
      expect(
          harness.backend.state.connection, SyncConnectionState.disconnected);
      expect(harness.vault.values, isEmpty);
    });
  });

  group('Seafile validation and failures', () {
    test(
        'addFolder rejects read-only, encrypted, missing, unsafe and symlink roots',
        () async {
      final harness = await Harness.create(repositories: [
        const SeafileRepositoryInfo(
            id: 'readonly',
            name: 'Read only',
            permission: 'r',
            encrypted: false),
        const SeafileRepositoryInfo(
            id: 'encrypted',
            name: 'Encrypted',
            permission: 'rw',
            encrypted: true),
        const SeafileRepositoryInfo(
            id: 'repo-1', name: 'Docs', permission: 'rw', encrypted: false),
      ]);
      addTearDown(harness.dispose);
      await harness.backend.connect(secret: SeafileTestServer.password);
      Future<SyncFolderInput> input(String repo, String path) =>
          Future.value(SyncFolderInput(
            name: 'folder',
            localPath: path,
            remoteRepoId: repo,
          ));
      await expectLater(
          harness.backend
              .addFolder(await input('readonly', '${harness.root.path}/ro')),
          throwsA(isA<SyncException>().having((error) => error.code, 'code',
              SyncFailureCode.permissionDenied)));
      await expectLater(
          harness.backend
              .addFolder(await input('encrypted', '${harness.root.path}/enc')),
          throwsA(isA<SyncException>().having((error) => error.code, 'code',
              SyncFailureCode.encryptedRepository)));
      await expectLater(
          harness.backend.addFolder(
              await input('missing', '${harness.root.path}/missing')),
          throwsA(isA<SyncException>().having(
              (error) => error.code, 'code', SyncFailureCode.notFound)));
      await expectLater(
          harness.backend.addFolder(SyncFolderInput(
            name: 'bad',
            localPath: pRoot,
            remoteRepoId: 'repo-1',
            remotePath: '../escape',
          )),
          throwsA(isA<SyncException>().having(
              (error) => error.code, 'code', SyncFailureCode.invalidPath)));
      if (!Platform.isWindows) {
        final outside =
            await Directory('${harness.root.path}/outside').create();
        final link = Link('${harness.root.path}/escape-link');
        await link.create(outside.path);
        await expectLater(
            harness.backend.addFolder(SyncFolderInput(
              name: 'link',
              localPath: link.path,
              remoteRepoId: 'repo-1',
            )),
            throwsA(isA<SyncException>().having(
                (error) => error.code, 'code', SyncFailureCode.invalidPath)));
        expect(await outside.exists(), isTrue);
      }
    });

    test('quota, auth and encrypted HTTP responses map to stable codes',
        () async {
      final harness = await Harness.create();
      addTearDown(harness.dispose);
      await harness.backend.connect(secret: SeafileTestServer.password);
      final folder = await harness.addFolder();
      await File('${folder.localPath}/quota.bin')
          .writeAsBytes(List<int>.filled(128, 7));
      harness.server.uploadStatus = 507;
      final quota = await harness.backend.refresh();
      expect(quota.folders.single.status, SyncItemStatus.error);
      expect(quota.folders.single.error, contains('配额'));
      expect(harness.server.file('repo-1', '/quota.bin'), isNull);
      expect(await File('${folder.localPath}/quota.bin').exists(), isTrue);
      await harness.backend.disconnect();

      final encrypted = await Harness.create();
      addTearDown(encrypted.dispose);
      encrypted.server.reposStatus = 440;
      await expectLater(
          encrypted.backend.connect(secret: SeafileTestServer.password),
          throwsA(isA<SyncException>().having((error) => error.code, 'code',
              SyncFailureCode.encryptedRepository)));
      await encrypted.backend.disconnect();

      final forbidden = await Harness.create();
      addTearDown(forbidden.dispose);
      forbidden.server.authStatus = 403;
      await expectLater(
          forbidden.backend.connect(secret: SeafileTestServer.password),
          throwsA(isA<SyncException>().having(
              (error) => error.code, 'code', SyncFailureCode.authRequired)));
    });

    test(
        'temporary cross-origin links reject schemes and never receive API token',
        () async {
      final harness = await Harness.create();
      addTearDown(harness.dispose);
      harness.server.transferOrigin = 'http://127.0.0.1:9999';
      harness.server
          .putFile('repo-1', '/cross.bin', utf8.encode('cross origin'));
      await harness.backend.connect(secret: SeafileTestServer.password);
      await harness.addFolder();
      final result = await harness.backend.refresh();
      expect(result.lastError, isEmpty);
      final transfer = harness.server.requests
          .singleWhere((request) => request.uri.path == '/transfer/download');
      expect(transfer.uri.host, '127.0.0.1');
      expect(transfer.uri.port, 9999);
      expect(transfer.authorization, isNull);

      harness.server.invalidDownloadLink = true;
      harness.server.putFile('repo-1', '/unsafe.bin', utf8.encode('unsafe'));
      final unsafe = await harness.backend.refresh();
      expect(unsafe.folders.single.status, SyncItemStatus.error);
      expect(unsafe.folders.single.error, contains('临时链接'));
    });
  });
}

String get pRoot => Directory('/').path;
