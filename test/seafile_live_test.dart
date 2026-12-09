@Tags(['environment'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:archive7/core/sync/seafile/seafile_backend.dart';
import 'package:archive7/core/sync/seafile/seafile_client.dart';
import 'package:archive7/core/sync/sync_backend.dart';
import 'package:archive7/core/sync/sync_center_state.dart';
import 'package:archive7/core/sync/sync_credential_store.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

class _MemoryVault implements SyncVaultGateway {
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

void main() {
  final server = Platform.environment['SEAFILE_TEST_SERVER'];
  final username = Platform.environment['SEAFILE_TEST_USERNAME'];
  final password = Platform.environment['SEAFILE_TEST_PASSWORD'];

  test('real Seafile server authenticates and synchronizes a selected folder',
      () async {
    if (server == null || username == null || password == null) {
      markTestSkipped(
          'Set SEAFILE_TEST_SERVER, SEAFILE_TEST_USERNAME and SEAFILE_TEST_PASSWORD to run the real-server test.');
      return;
    }

    final origin = server.trim().replaceFirst(RegExp(r'/+$'), '');
    final client = http.Client();
    final control = SeafileRequestControl();
    final authClient = SeafileClient(
      serverOrigin: origin,
      control: control,
      clientFactory: http.Client.new,
    );
    final token = await authClient.authenticate(username, password);
    authClient.setToken(token);
    await authClient.ping();

    final repoName = 'A7-live-${DateTime.now().microsecondsSinceEpoch}';
    final createRequest = http.Request('POST', Uri.parse('$origin/api2/repos/'))
      ..headers['Authorization'] = 'Token $token'
      ..headers['content-type'] = 'application/x-www-form-urlencoded'
      ..bodyFields = {
        'name': repoName,
        'desc': 'ARCHIVE 7 live sync verification',
      };
    final createResponse =
        await http.Response.fromStream(await client.send(createRequest));
    if (createResponse.statusCode < 200 || createResponse.statusCode >= 300) {
      throw StateError(
          'Could not create test repository: HTTP ${createResponse.statusCode}');
    }
    final created = jsonDecode(utf8.decode(createResponse.bodyBytes)) as Map;
    final repoId = '${created['repo_id'] ?? created['id'] ?? ''}';
    if (repoId.isEmpty) {
      throw StateError('Seafile did not return a repository ID');
    }

    final root = await Directory.systemTemp.createTemp('a7-seafile-live-');
    final vault = _MemoryVault();
    final credentials = SecureSyncCredentialStore(
      vault: vault,
      persistent: false,
    );
    var backend = SeafileBackend(
      SyncCenterState(
        mode: SyncMode.seafile,
        serverUrl: origin,
        username: username,
      ),
      credentials,
      clientFactory: http.Client.new,
      pollInterval: const Duration(days: 1),
    );

    try {
      final connected = await backend.connect(secret: password);
      expect(connected.connection, SyncConnectionState.connected);
      expect(
        connected.storage.remoteQuotaBytes,
        anyOf(isNull, greaterThanOrEqualTo(0)),
      );

      final added = await backend.addFolder(SyncFolderInput(
        name: repoName,
        localPath: '${root.path}/selected',
        remoteRepoId: repoId,
        remotePath: '/A7Sync',
      ));
      final folder = added.folders.single;
      final nested = Directory('${folder.localPath}/nested');
      await nested.create(recursive: true);
      final bytes = List<int>.generate(256 * 1024 + 17, (i) => (i * 31) % 256);
      final local = File('${nested.path}/二进制.bin');
      await local.writeAsBytes(bytes, flush: true);

      final uploaded = await backend.refresh();
      expect(uploaded.lastError, isEmpty);
      expect(uploaded.folders.single.status, SyncItemStatus.idle);
      expect(await authClient.hashRemoteFile(repoId, '/A7Sync/nested/二进制.bin'),
          crypto.sha256.convert(bytes).toString());

      final replacement =
          List<int>.generate(128 * 1024 + 9, (i) => 255 - i % 256);
      await authClient.upload(
        repoId: repoId,
        remotePath: '/A7Sync/nested/二进制.bin',
        filePath: local.path,
        size: replacement.length,
        body: Stream.value(replacement),
        onProgress: (_, __) {},
      );
      final downloaded = await backend.refresh();
      expect(downloaded.lastError, isEmpty);
      expect(await local.readAsBytes(), replacement);

      await backend.setFolderPaused(folder.id, true);
      await local.writeAsString('local offline edit');
      await authClient.upload(
        repoId: repoId,
        remotePath: '/A7Sync/nested/二进制.bin',
        filePath: local.path,
        size: utf8.encode('remote offline edit').length,
        body: Stream.value(utf8.encode('remote offline edit')),
        onProgress: (_, __) {},
      );
      await backend.setFolderPaused(folder.id, false);
      final conflicted = await backend.refresh();
      expect(conflicted.lastError, isEmpty);
      expect(await local.readAsString(), 'local offline edit');
      expect(conflicted.conflicts, isNotEmpty);
      final conflictCopies = await nested
          .list()
          .where((entity) => entity.path.contains('.sync-conflict-'))
          .toList();
      expect(conflictCopies, isNotEmpty);

      await local.delete();
      final deleted = await backend.refresh();
      expect(deleted.lastError, isEmpty);
      expect(
          await authClient.listDirectory(repoId, '/A7Sync/nested').then(
              (entries) => entries.any((entry) => entry.name == '二进制.bin')),
          isFalse);

      await backend.disconnect();
      backend = SeafileBackend(
        SyncCenterState(
          mode: SyncMode.seafile,
          serverUrl: origin,
          username: username,
          folders: deleted.folders,
        ),
        credentials,
        clientFactory: http.Client.new,
        pollInterval: const Duration(days: 1),
      );
      final restarted = await backend.connect();
      expect(restarted.connection, SyncConnectionState.connected);
      final afterRestart = await backend.refresh();
      expect(afterRestart.lastError, isEmpty);
      expect(afterRestart.folders.single.localPath, folder.localPath);
    } finally {
      await backend.disconnect();
      await client.delete(
        Uri.parse('$origin/api2/repos/$repoId/'),
        headers: {'Authorization': 'Token $token'},
      );
      client.close();
      if (await root.exists()) await root.delete(recursive: true);
    }
  }, timeout: const Timeout(Duration(minutes: 4)));
}
