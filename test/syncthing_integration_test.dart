@Tags(['environment'])
library;

import 'dart:io';

import 'package:archive7/core/sync/sync_backend.dart';
import 'package:archive7/core/sync/sync_center_state.dart';
import 'package:archive7/core/sync/sync_credential_store.dart';
import 'package:archive7/core/sync/syncthing/syncthing_backend.dart';
import 'package:archive7/core/sync/syncthing/syncthing_bootstrap.dart';
import 'package:archive7/core/sync/syncthing/syncthing_discovery.dart';
import 'package:archive7/core/sync/syncthing/syncthing_runtime.dart';
import 'package:archive7/core/sync/syncthing/syncthing_support.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'syncthing_test_support.dart';

/// Two genuine Syncthing daemons, each with a private home and an in-memory
/// credential store. No user keyring, browser, global discovery, or relay is
/// used. The test skips inside the test body when the pinned sidecar is absent.
void main() {
  final executable = findBundledSyncthing();

  test(
    'two real instances pair, accept devices, converge files, and retain identity',
    () async {
      if (executable == null) {
        markTestSkipped(
          'SKIP: pinned Syncthing sidecar not found at '
          'tool/syncthing/linux-amd64/syncthing; no real daemon test was attempted.',
        );
        return;
      }
      expect(
        (await sha256.bind(File(executable).openRead()).first).toString(),
        SyncthingDiscovery.pinnedBundledSha256,
        reason: 'The integration sidecar must match the production pin.',
      );
      final root = Directory.systemTemp.createTempSync('a7-syncthing-real-');
      final a = RealInstance(root, 'A', executable);
      final b = RealInstance(root, 'B', executable);
      try {
        final stateA = await a.backend.connect();
        final stateB = await b.backend.connect();
        final idA = stateA.localDeviceId;
        final idB = stateB.localDeviceId;
        expect(idA, isNotEmpty);
        expect(idB, isNotEmpty);
        expect(idA, isNot(idB));

        await a.backend.addDevice(idB, name: 'Instance B');
        await waitUntil(
          'pending device A on B',
          () async => (await b.backend.refresh())
              .pendingDevices
              .any((device) => device.id == idA),
        );
        await b.backend.acceptPendingDevice(idA);
        await waitUntil(
          'paired connection A',
          () async =>
              (await a.backend.refresh())
                  .devices
                  .singleWhere((device) => device.id == idB)
                  .status ==
              SyncItemStatus.idle,
        );
        await waitUntil(
          'paired connection B',
          () async =>
              (await b.backend.refresh())
                  .devices
                  .singleWhere((device) => device.id == idA)
                  .status ==
              SyncItemStatus.idle,
        );

        const folderId = 'real-shared-folder';
        await a.backend.addFolder(SyncFolderInput(
          name: 'Real shared',
          localPath: a.shared.path,
          remoteRepoId: folderId,
          deviceIds: [idB],
        ));
        await waitUntil(
          'pending folder B',
          () async => (await b.backend.refresh())
              .pendingFolders
              .any((folder) => folder.id == folderId),
        );
        final offer = (await b.backend.refresh())
            .pendingFolders
            .singleWhere((folder) => folder.id == folderId);
        await b.backend.addFolder(SyncFolderInput(
          name: offer.name,
          localPath: b.shared.path,
          remoteRepoId: offer.id,
          deviceIds: offer.deviceIds,
        ));

        final alphaA = File(p.join(a.shared.path, 'alpha.txt'));
        final alphaB = File(p.join(b.shared.path, 'alpha.txt'));
        alphaA.writeAsStringSync('created on A');
        await waitUntil('create A to B', () async => alphaB.existsSync());
        await waitForContent('create A to B content', alphaB, 'created on A');

        alphaA.writeAsStringSync('modified on A');
        await waitForContent('modify A to B', alphaB, 'modified on A');

        final betaB = File(p.join(b.shared.path, 'beta.txt'));
        final betaA = File(p.join(a.shared.path, 'beta.txt'));
        betaB.writeAsStringSync('created on B');
        await waitForContent('create B to A', betaA, 'created on B');

        betaB.deleteSync();
        await waitUntil('delete B to A', () async => !betaA.existsSync());
        alphaA.deleteSync();
        await waitUntil('delete A to B', () async => !alphaB.existsSync());

        final stateBeforeRestart = await a.backend.refresh();
        expect(stateBeforeRestart.folders.single.id, folderId);
        expect(stateBeforeRestart.folders.single.deviceIds, contains(idB));
        await a.backend.disconnect();
        await a.backend.disconnect();
        final restarted = await a.backend.connect();
        expect(restarted.localDeviceId, idA);
        expect(restarted.folders.single.id, folderId);
        expect(restarted.credentialPersistence,
            SyncCredentialPersistence.sessionOnly);

        alphaA.writeAsStringSync('after restart');
        await waitForContent(
            'folder survives restart', alphaB, 'after restart');
        final keyA =
            await a.credentials.read(SyncthingBootstrap.credentialTarget);
        final keyB =
            await b.credentials.read(SyncthingBootstrap.credentialTarget);
        expect(a.log.lines.join('\n'), isNot(contains(keyA)));
        expect(b.log.lines.join('\n'), isNot(contains(keyB)));
      } finally {
        await a.backend.disconnect();
        await b.backend.disconnect();
        a.runtime.close();
        b.runtime.close();
        if (root.existsSync()) root.deleteSync(recursive: true);
      }
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );
}

String? findBundledSyncthing() {
  if (!Platform.isLinux) return null;
  final candidate = p.join(
    Directory.current.path,
    'tool',
    'syncthing',
    'linux-amd64',
    'syncthing',
  );
  return File(candidate).existsSync() ? candidate : null;
}

class RealInstance {
  RealInstance(Directory root, String name, this.executable) {
    data = Directory(p.join(root.path, 'data-$name'))..createSync();
    home = Directory(p.join(data.path, 'sync', 'syncthing', 'home'));
    shared = Directory(p.join(root.path, 'shared-$name'))..createSync();
    log = SyncthingLog();
    runtime = SyncthingRuntime(log: log);
    credentials = SecureSyncCredentialStore(
      vault: FakeVault(),
      persistent: false,
    );
    backend = SyncthingBackend(
      credentials: credentials,
      dataDirectory: data,
      homeDirectory: home,
      userHome: root.path,
      localDeviceName: 'Integration $name',
      log: log,
      runtime: runtime,
      discovery: SyncthingDiscovery(
        environment: {'PATH': p.dirname(executable)},
        expectedVersion: SyncthingDiscovery.pinnedVersion,
      ),
    );
  }

  final String executable;
  late final Directory data;
  late final Directory home;
  late final Directory shared;
  late final SyncthingLog log;
  late final SyncthingRuntime runtime;
  late final SyncthingBackend backend;
  late final SecureSyncCredentialStore credentials;
}

Future<void> waitUntil(
    String description, Future<bool> Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 75));
  while (DateTime.now().isBefore(deadline)) {
    if (await condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 300));
  }
  fail('Timed out waiting for real Syncthing convergence: $description');
}

Future<void> waitForContent(
  String description,
  File file,
  String expected,
) async {
  final deadline = DateTime.now().add(const Duration(seconds: 75));
  while (DateTime.now().isBefore(deadline)) {
    if (file.existsSync()) {
      try {
        if (file.readAsStringSync() == expected) return;
      } on FileSystemException {
        // Syncthing may be atomically replacing the file during this read.
      }
    }
    await Future<void>.delayed(const Duration(milliseconds: 200));
  }
  fail('Timed out waiting for real Syncthing content: $description');
}
