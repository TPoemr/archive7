import 'dart:async';
import 'dart:io';

import 'package:archive7/core/sync/sync_backend.dart';
import 'package:archive7/core/sync/sync_center_state.dart';
import 'package:archive7/core/sync/sync_credential_store.dart';
import 'package:archive7/core/sync/syncthing/syncthing_backend.dart';
import 'package:archive7/core/sync/syncthing/syncthing_bootstrap.dart';
import 'package:archive7/core/sync/syncthing/syncthing_conflicts.dart';
import 'package:archive7/core/sync/syncthing/syncthing_discovery.dart';
import 'package:archive7/core/sync/syncthing/syncthing_path_guard.dart';
import 'package:archive7/core/sync/syncthing/syncthing_runtime.dart';
import 'package:archive7/core/sync/syncthing/syncthing_support.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:xml/xml.dart';

import 'syncthing_test_support.dart';

class Fixture {
  Fixture(Directory root, {bool persistent = false}) {
    data = Directory(p.join(root.path, 'data'))..createSync();
    userHome = Directory(p.join(root.path, 'user'))..createSync();
    home = Directory(p.join(data.path, 'sync', 'syncthing', 'home'));
    vault = FakeVault();
    credentials = SecureSyncCredentialStore(
      vault: vault,
      persistent: persistent,
    );
    runner = FakeProcessRunner();
    http = FakeHttpTransport()..configFile = configFile;
    clock = TestClock(DateTime.utc(2026, 11, 24, 7));
    log = SyncthingLog(capacity: 5);
    runtime = SyncthingRuntime(
      runner: runner,
      http: http,
      log: log,
      sleep: clock.sleep,
      now: clock.now,
      allocateLoopbackPort: () async => http.port,
      shutdownTimeout: const Duration(milliseconds: 20),
      startupTimeout: const Duration(seconds: 2),
    );
    backend = SyncthingBackend(
      credentials: credentials,
      dataDirectory: data,
      homeDirectory: home,
      userHome: userHome.path,
      processRunner: runner,
      runtime: runtime,
      log: log,
      discovery:
          FakeDiscovery(const SyncthingExecutable('/fake/syncthing', '2.1.7')),
      localDeviceName: 'Test Linux',
    );
  }

  late final Directory data;
  late final Directory userHome;
  late final Directory home;
  late final FakeVault vault;
  late final SecureSyncCredentialStore credentials;
  late final FakeProcessRunner runner;
  late final FakeHttpTransport http;
  late final TestClock clock;
  late final SyncthingLog log;
  late final SyncthingRuntime runtime;
  late final SyncthingBackend backend;

  File get configFile => File(p.join(home.path, 'config.xml'));
}

void main() {
  late Directory root;
  late Fixture fixture;

  setUp(() {
    root = Directory.systemTemp.createTempSync('a7-syncthing-test-');
    fixture = Fixture(root);
  });

  tearDown(() async {
    await fixture.backend.disconnect();
    runtimeClose(fixture);
    if (root.existsSync()) root.deleteSync(recursive: true);
  });

  group('sidecar discovery', () {
    final syncthingName = Platform.isWindows ? 'syncthing.exe' : 'syncthing';

    test('resources/tools/bin wins over PATH and checks pinned version/hash',
        () async {
      final resources = Directory(p.join(root.path, 'bundle'))..createSync();
      final bundled = File(
        p.join(resources.path, 'resources', 'tools', 'bin', syncthingName),
      )
        ..createSync(recursive: true)
        ..writeAsStringSync('official bytes');
      if (!Platform.isWindows) {
        Process.runSync('chmod', ['0755', bundled.path]);
      }
      final pathDir = Directory(p.join(root.path, 'path'))..createSync();
      final pathBinary = File(p.join(pathDir.path, syncthingName))
        ..writeAsStringSync('path bytes');
      if (!Platform.isWindows) {
        Process.runSync('chmod', ['0755', pathBinary.path]);
      }
      final runner = FakeProcessRunner();
      final discovery = SyncthingDiscovery(
        runner: runner,
        environment: {'PATH': pathDir.path},
        workingDirectory: root.path,
        resourceRoots: [resources.path],
        expectedVersion: '2.1.7',
        expectedBundledSha256:
            sha256.convert(bundled.readAsBytesSync()).toString(),
      );
      final executable = await discovery.discover();
      expect(executable.path, bundled.path);
      expect(executable.version, '2.1.7');
      expect(runner.runs.single.executable, bundled.path);
      expect(runner.runs.single.arguments, ['--version']);
    });

    test('falls back to PATH when packaged sidecar is absent', () async {
      final pathDir = Directory(p.join(root.path, 'path'))..createSync();
      final binary = File(p.join(pathDir.path, syncthingName))
        ..writeAsStringSync('system sidecar');
      if (!Platform.isWindows) {
        Process.runSync('chmod', ['0755', binary.path]);
      }
      final emptyPathDir = Directory(p.join(root.path, 'empty-path'))
        ..createSync();
      final pathListSeparator = Platform.isWindows ? ';' : ':';
      final searchPath =
          [emptyPathDir.path, pathDir.path].join(pathListSeparator);
      final runner = FakeProcessRunner();
      final discovery = SyncthingDiscovery(
        runner: runner,
        environment: {'PATH': searchPath},
        workingDirectory: root.path,
        expectedVersion: '2.1.7',
      );
      expect(binary.existsSync(), isTrue);
      if (!Platform.isWindows) {
        expect(binary.statSync().mode & 0x49, isNot(0));
      }
      expect(discovery.environment['PATH'], searchPath);
      expect(discovery.workingDirectory, root.path);
      try {
        expect((await discovery.discover()).path, binary.path);
      } catch (_) {
        expect(runner.runs, isNotEmpty,
            reason:
                'PATH candidate ${p.join(pathDir.path, syncthingName)} was not runnable');
        rethrow;
      }
    });

    test('rejects a packaged sidecar without a SHA-256 sidecar', () async {
      final resources = Directory(p.join(root.path, 'bundle'))..createSync();
      final name = Platform.isWindows ? 'syncthing.exe' : 'syncthing';
      File(p.join(resources.path, 'resources/tools/bin', name))
        ..createSync(recursive: true)
        ..writeAsStringSync('unverified');
      final discovery = SyncthingDiscovery(
        runner: FakeProcessRunner(),
        environment: const {},
        workingDirectory: root.path,
        resourceRoots: [resources.path],
        expectedVersion: '2.1.7',
      );
      await expectLater(
        discovery.discover(),
        _throwsCode(SyncFailureCode.sidecarMissing),
      );
    });

    test('rejects bad bundled hash, wrong version, and missing sidecar',
        () async {
      final resources = Directory(p.join(root.path, 'bundle'))..createSync();
      final binary = File(
        p.join(resources.path, 'resources', 'tools', 'bin', syncthingName),
      )
        ..createSync(recursive: true)
        ..writeAsStringSync('tampered');
      if (!Platform.isWindows) {
        Process.runSync('chmod', ['0755', binary.path]);
      }
      final discovery = SyncthingDiscovery(
        runner: FakeProcessRunner(),
        environment: const {},
        workingDirectory: root.path,
        resourceRoots: [resources.path],
        expectedVersion: '2.1.7',
        expectedBundledSha256: '00' * 32,
      );
      await expectLater(
        discovery.discover(),
        _throwsCode(SyncFailureCode.sidecarMissing),
      );
      final missing = SyncthingDiscovery(
        runner: FakeProcessRunner(),
        environment: const {},
        workingDirectory: root.path,
        expectedVersion: '2.1.7',
      );
      await expectLater(
        missing.discover(),
        _throwsCode(SyncFailureCode.sidecarMissing),
      );
    });
  });

  group('secure bootstrap and owned process', () {
    test(
        'creates 0700 managed home and stores API key only in credential store',
        () async {
      await fixture.backend.connect();
      if (!Platform.isWindows) {
        expect(fixture.home.statSync().mode & 0x1FF, 0x1C0);
      }
      expect(fixture.configFile.existsSync(), isTrue);
      final key =
          await fixture.credentials.read(SyncthingBootstrap.credentialTarget);
      expect(key, isNotNull);
      expect(key, isNot('discarded-generated-key'));
      final xml = XmlDocument.parse(fixture.configFile.readAsStringSync());
      final folders = xml.rootElement.findAllElements('folder');
      expect(folders.where((folder) => folder.getAttribute('id') == 'default'),
          isEmpty);
      final gui = xml.rootElement.findElements('gui').single;
      expect(gui.getAttribute('enabled'), 'true');
      expect(gui.getAttribute('tls'), 'false');
      expect(gui.findElements('apikey'), isEmpty);
      final options = xml.rootElement.findElements('options').single;
      expect(options.findElements('startBrowser').single.innerText, 'false');
      expect(options.findElements('urAccepted').single.innerText, '-1');
      expect(
          options.findElements('autoUpgradeIntervalH').single.innerText, '0');
      expect(options.findElements('crashReportingEnabled').single.innerText,
          'false');
      final environment = fixture.runner.starts.single.environment!;
      expect(environment['STGUIAPIKEY'], key);
      expect(environment['STHOMEDIR'], fixture.home.path);
      expect(fixture.runner.starts.single.arguments.join(' '),
          isNot(contains(key!)));
      expect(fixture.log.lines.join('\n'), isNot(contains(key)));
      expect(fixture.configFile.readAsStringSync(), isNot(contains(key)));
      expect(fixture.runner.runs.single.arguments,
          ['generate', '--home=${fixture.home.path}']);
    });

    test('persistent fake vault round trip and restart keep identity/config',
        () async {
      final persistent = Fixture(root, persistent: true);
      addTearDown(() async {
        await persistent.backend.disconnect();
        runtimeClose(persistent);
      });
      final first = await persistent.backend.connect();
      final folder = Directory(p.join(persistent.userHome.path, 'Shared'))
        ..createSync();
      await persistent.backend.addDevice(remoteDeviceId, name: 'Peer');
      await persistent.backend.addFolder(SyncFolderInput(
        name: 'Shared',
        localPath: folder.path,
        deviceIds: [remoteDeviceId],
      ));
      final folderId = persistent.http.folders.single['id'] as String;
      await persistent.backend.setFolderPaused(folderId, true);
      final key = await persistent.credentials
          .read(SyncthingBootstrap.credentialTarget);
      expect(persistent.vault.values[SyncthingBootstrap.credentialTarget], key);
      expect(first.credentialPersistence, SyncCredentialPersistence.persistent);
      await persistent.backend.disconnect();
      await persistent.backend.connect();
      expect(
          persistent.runner.runs
              .where((run) => run.arguments.contains('generate')),
          hasLength(1));
      expect(persistent.http.folders.single['id'], folderId);
      expect(persistent.http.folders.single['paused'], isTrue);
      expect(
          await persistent.credentials
              .read(SyncthingBootstrap.credentialTarget),
          key);
      expect(
          XmlDocument.parse(persistent.configFile.readAsStringSync())
              .rootElement
              .findAllElements('folder')
              .single
              .getAttribute('id'),
          folderId);
    });

    test(
        'verifies noauth health and authenticated status, uses loopback random port',
        () async {
      final state = await fixture.backend.connect();
      expect(fixture.http.requests.first.uri.path, '/rest/noauth/health');
      expect(fixture.http.requests.first.apiKey, isNull);
      expect(fixture.http.requests[1].uri.path, '/rest/system/status');
      expect(fixture.http.requests[1].apiKey, isNotNull);
      expect(state.serverUrl, 'http://127.0.0.1:48384');
      expect(state.localDeviceId, localDeviceId);
      expect(state.deviceName, 'Test Linux');
      expect(state.connection, SyncConnectionState.connected);
      expect(state.mode, SyncMode.peerToPeer);
    });

    test('startup failure kills only owned child and maps timeout/crash',
        () async {
      fixture.http.healthReady = false;
      await expectLater(
        fixture.backend.connect(),
        _throwsCode(SyncFailureCode.sidecarCrashed),
      );
      expect(fixture.runner.children.single.terminated, isTrue);
      expect(fixture.runner.children.single.pid, greaterThan(0));
      expect(
          fixture.http.requests
              .every((request) => request.uri.host == '127.0.0.1'),
          isTrue);
    });

    test('disconnect is idempotent and never signals a non-owned process',
        () async {
      await fixture.backend.connect();
      final child = fixture.runner.children.single;
      await fixture.backend.disconnect();
      await fixture.backend.disconnect();
      expect(child.terminated, isTrue);
      expect(fixture.runner.children, hasLength(1));
      expect(
          fixture.http.requests
              .where((request) => request.uri.path == '/rest/system/shutdown'),
          hasLength(1));
    });

    test('sidecar output/errors are bounded and API keys redacted', () async {
      await fixture.backend.connect();
      final key = fixture.runner.starts.single.environment!['STGUIAPIKEY']!;
      for (var i = 0; i < 20; i++) {
        fixture.log
            .write('X-API-Key: $key Bearer $key ${'x' * 3000}', secrets: {key});
      }
      expect(fixture.log.lines, hasLength(5));
      expect(fixture.log.lines.every((line) => line.length <= 2070), isTrue);
      expect(fixture.log.lines.join('\n'), isNot(contains(key)));
      expect(fixture.log.lines.last, contains('[redacted]'));
    });
  });

  group('real REST operations and snapshots', () {
    test('adds from defaults, accepts pending, shares folder, pauses/resumes',
        () async {
      fixture.http.pendingDevices[remoteDeviceId] = {
        'time': '2026-11-24T06:59:00Z',
        'address': '192.0.2.10:22000',
      };
      await fixture.backend.connect();
      var state =
          await fixture.backend.addDevice(remoteDeviceId, name: 'Office');
      expect(
          state.devices.map((device) => device.id), contains(remoteDeviceId));
      expect(state.pendingDevices, isEmpty);
      final device = fixture.http.postedDevices.single;
      expect(device['deviceID'], remoteDeviceId);
      expect(device['name'], 'Office');
      expect(device['addresses'], contains('tcp://192.0.2.10:22000'));
      expect(device['autoAcceptFolders'], isFalse);

      final folder = Directory(p.join(fixture.userHome.path, 'Shared'))
        ..createSync();
      state = await fixture.backend.addFolder(SyncFolderInput(
        name: 'Shared',
        localPath: folder.path,
        remotePath: 'Remote label',
        remoteRepoId: 'shared-id',
        deviceIds: [remoteDeviceId],
      ));
      final config = fixture.http.postedFolders.single;
      expect(config['id'], 'shared-id');
      expect(config['label'], 'Shared');
      expect(config['path'], folder.resolveSymbolicLinksSync());
      expect(config['type'], 'sendreceive');
      expect((config['devices'] as List).map((device) => device['deviceID']),
          containsAll([localDeviceId, remoteDeviceId]));
      expect(state.folders.single.remotePath, 'Remote label');
      expect(state.folders.single.remoteRepoId, 'shared-id');

      state = await fixture.backend.setFolderPaused('shared-id', true);
      expect(fixture.http.patches.single, {'paused': true});
      expect(state.folders.single.paused, isTrue);
      expect(state.folders.single.status, SyncItemStatus.paused);
      state = await fixture.backend.setFolderPaused('shared-id', false);
      expect(fixture.http.patches.last, {'paused': false});
      expect(state.folders.single.paused, isFalse);
    });

    test('pending acceptance is real and repeated acceptance is idempotent',
        () async {
      fixture.http.pendingDevices[remoteDeviceId] = {
        'time': '2026-11-24T06:59:00Z',
        'address': 'dynamic',
      };
      await fixture.backend.connect();
      final state = await fixture.backend.acceptPendingDevice(remoteDeviceId);
      expect(state.pendingDevices, isEmpty);
      expect(
          state.devices.any((device) => device.id == remoteDeviceId), isTrue);
      expect(fixture.http.postedDevices, hasLength(1));
      await fixture.backend.acceptPendingDevice(remoteDeviceId);
      expect(fixture.http.postedDevices, hasLength(1));
    });

    test('snapshot uses all required endpoints and advances event cursor',
        () async {
      fixture.http.events.addAll([
        {
          'id': 3,
          'type': 'Starting',
          'time': DateTime.utc(2026, 11, 24, 6).toIso8601String()
        },
        {
          'id': 8,
          'type': 'FolderCompletion',
          'time': DateTime.utc(2026, 11, 24, 7).toIso8601String()
        },
      ]);
      await fixture.backend.connect();
      final shared = Directory(p.join(fixture.userHome.path, 'Shared'))
        ..createSync();
      await fixture.backend.addDevice(remoteDeviceId);
      await fixture.backend.addFolder(SyncFolderInput(
        name: 'Shared',
        localPath: shared.path,
        deviceIds: [remoteDeviceId],
      ));
      expect(fixture.backend.eventCursor, 8);
      await fixture.backend.refresh();
      final paths =
          fixture.http.requests.map((request) => request.uri.path).toSet();
      expect(
          paths,
          containsAll([
            '/rest/system/status',
            '/rest/system/connections',
            '/rest/config',
            '/rest/config/devices',
            '/rest/config/folders',
            '/rest/db/status',
            '/rest/folder/errors',
            '/rest/events',
          ]));
      final secondPoll = fixture.http.requests
          .lastWhere((request) => request.uri.path == '/rest/events');
      expect(secondPoll.uri.queryParameters['since'], '8');
      expect(secondPoll.uri.queryParameters['timeout'], '0');
    });

    test('emits only real folder aggregate transfer with real counters',
        () async {
      final folder = Directory(p.join(fixture.userHome.path, 'Shared'))
        ..createSync();
      await fixture.backend.connect();
      await fixture.backend.addDevice(remoteDeviceId);
      await fixture.backend.addFolder(SyncFolderInput(
        name: 'Shared',
        localPath: folder.path,
        deviceIds: [remoteDeviceId],
      ));
      final id = fixture.http.folders.single['id'] as String;
      fixture.http.folderStatus[id] = {
        'state': 'syncing',
        'stateChanged': '2026-11-24T07:00:00Z',
        'globalBytes': 1000,
        'localBytes': 250,
        'inSyncBytes': 400,
        'needBytes': 600,
        'needTotalItems': 3,
        'pullErrors': 0,
      };
      final state = await fixture.backend.refresh();
      expect(state.transfers, hasLength(1));
      final transfer = state.transfers.single;
      expect(transfer.aggregate, isTrue);
      expect(transfer.folderId, id);
      expect(transfer.totalBytes, 1000);
      expect(transfer.transferredBytes, 400);
      expect(transfer.bytesPerSecond, 0);
      expect(transfer.fileName, contains('folder aggregate'));
      expect(transfer.direction, SyncDirection.download);
      await expectLater(
        fixture.backend.cancelTransfer(transfer.id),
        _throwsCode(SyncFailureCode.unsupported),
      );
    });

    test('reports pending folders/devices, connections, errors and storage',
        () async {
      await fixture.backend.connect();
      fixture.http.devices
          .add({'deviceID': remoteDeviceId, 'name': 'Peer', 'paused': false});
      fixture.http.connections[remoteDeviceId] = {
        'connected': true,
        'at': '2026-11-24T07:01:00Z',
      };
      fixture.http.pendingDevices[remoteDeviceId] = {
        'time': '2026-11-24T07:00:00Z'
      };
      fixture.http.pendingFolders['offered'] = {
        'label': 'Offered',
        'path': '/untrusted/proposed/path',
        'deviceIDs': [localDeviceId, remoteDeviceId],
      };
      final folder = Directory(p.join(fixture.userHome.path, 'Shared'))
        ..createSync();
      await fixture.backend.addDevice(remoteDeviceId);
      await fixture.backend.addFolder(SyncFolderInput(
        name: 'Shared',
        localPath: folder.path,
        deviceIds: [remoteDeviceId],
      ));
      final id = fixture.http.folders.single['id'] as String;
      fixture.http.folderErrors[id] = {
        'folder': id,
        'errors': [
          {'path': 'broken.txt', 'error': 'permission denied'},
        ],
      };
      fixture.http.folderStatus[id] = {
        'state': 'idle',
        'localBytes': 321,
        'globalBytes': 321,
        'inSyncBytes': 321,
        'needTotalItems': 0,
        'pullErrors': 0,
      };
      final state = await fixture.backend.refresh();
      expect(
          state.devices
              .singleWhere((device) => device.id == remoteDeviceId)
              .status,
          SyncItemStatus.idle);
      expect(state.pendingFolders.single.name, 'Offered');
      expect(state.pendingFolders.single.localPath, '/untrusted/proposed/path');
      expect(state.pendingFolders.single.deviceIds, [remoteDeviceId]);
      fixture.http.pendingFolders['nested-offer'] = {
        'offeredBy': {
          remoteDeviceId: {'label': 'Nested offer', 'time': 'now'},
        },
      };
      final nested = (await fixture.backend.refresh())
          .pendingFolders
          .singleWhere((folder) => folder.id == 'nested-offer');
      expect(nested.name, 'Nested offer');
      expect(nested.deviceIds, [remoteDeviceId]);
      expect(state.folders.single.status, SyncItemStatus.error);
      expect(state.folders.single.error, contains('broken.txt'));
      expect(state.storage.localUsedBytes, 321);
    });
  });

  group('path validation and real conflict scanning', () {
    test('rejects missing/file/root/home/data ancestors and descendants',
        () async {
      final guard = SyncthingFolderPathGuard(
        dataDirectory: fixture.data.path,
        userHome: fixture.userHome.path,
      );
      final file = File(p.join(fixture.userHome.path, 'file'))
        ..writeAsStringSync('keep');
      final invalid = <String>[
        '',
        'relative',
        '\u0000',
        '/',
        p.rootPrefix(fixture.data.path),
        fixture.userHome.path,
        fixture.data.path,
        fixture.data.parent.path,
        p.join(fixture.data.path, 'child'),
        p.join(root.path, 'missing'),
        file.path,
      ];
      for (final path in invalid) {
        await expectLater(
          Future<void>.sync(() => guard.validate(path)),
          throwsA(isA<SyncException>().having(
            (error) => error.code,
            'code',
            anyOf(SyncFailureCode.invalidPath, SyncFailureCode.notFound),
          )),
          reason: path,
        );
      }
      expect(file.readAsStringSync(), 'keep');
      final shared = Directory(p.join(fixture.userHome.path, 'Shared'))
        ..createSync();
      expect(guard.validate(shared.path), shared.resolveSymbolicLinksSync());
    });

    test('rejects symlink folder and symlinked ancestors', () async {
      final outside = Directory(p.join(root.path, 'outside'))..createSync();
      final link = Link(p.join(fixture.userHome.path, 'escape'))
        ..createSync(outside.path);
      final guard = SyncthingFolderPathGuard(
        dataDirectory: fixture.data.path,
        userHome: fixture.userHome.path,
      );
      expect(() => guard.validate(link.path),
          _throwsCode(SyncFailureCode.invalidPath));
      final real = Directory(p.join(fixture.userHome.path, 'real'))
        ..createSync();
      final ancestorLink = Link(p.join(root.path, 'linked-parent'))
        ..createSync(real.path);
      expect(() => guard.validate(p.join(ancestorLink.path, '.')),
          _throwsCode(SyncFailureCode.invalidPath));
      expect(outside.existsSync(), isTrue);
    });

    test(
        'finds nested real conflict files but never follows symlinks or markers',
        () async {
      final shared = Directory(p.join(fixture.userHome.path, 'Shared'))
        ..createSync();
      final nested = Directory(p.join(shared.path, 'nested'))..createSync();
      final conflict = File(
          p.join(nested.path, 'note.sync-conflict-20261124-070000-PEER.txt'))
        ..writeAsStringSync('conflict copy');
      final original = File(p.join(nested.path, 'note.txt'))
        ..writeAsStringSync('local version');
      File(p.join(shared.path, 'ordinary.txt')).writeAsStringSync('keep');
      Directory(p.join(shared.path, '.stfolder')).createSync();
      File(p.join(
              shared.path, '.stfolder', 'x.sync-conflict-20261124-070000-PEER'))
          .writeAsStringSync('not user data');
      final outside = Directory(p.join(root.path, 'outside'))..createSync();
      File(p.join(outside.path, 'hidden.sync-conflict-20261124-070000-PEER'))
          .writeAsStringSync('must not scan');
      Link(p.join(shared.path, 'linked')).createSync(outside.path);
      final guard = SyncthingFolderPathGuard(
        dataDirectory: fixture.data.path,
        userHome: fixture.userHome.path,
      );
      final scanner = SyncthingConflictScanner(pathGuard: guard);
      final conflicts = scanner.scan('folder', shared.path);
      expect(conflicts, hasLength(1));
      expect(conflicts.single.path, p.join('nested', 'note.txt'));
      expect(conflicts.single.conflictPath,
          p.join('nested', p.basename(conflict.path)));
      expect(conflicts.single.localModified, original.statSync().modified);
      expect(conflicts.single.remoteModified, conflict.statSync().modified);
      expect(conflicts.single.folderId, 'folder');
      expect(conflicts.single.detectedAt, conflict.statSync().modified);
      expect(
          File(p.join(shared.path, 'ordinary.txt')).readAsStringSync(), 'keep');
    });

    test('unsafe configured folder becomes visible error without deletion',
        () async {
      final shared = Directory(p.join(fixture.userHome.path, 'Shared'))
        ..createSync();
      final keep = File(p.join(shared.path, 'keep.txt'))
        ..writeAsStringSync('keep');
      await fixture.backend.connect();
      await fixture.backend.addDevice(remoteDeviceId);
      await fixture.backend.addFolder(SyncFolderInput(
        name: 'Shared',
        localPath: shared.path,
        deviceIds: [remoteDeviceId],
      ));
      shared.deleteSync(recursive: true);
      final state = await fixture.backend.refresh();
      expect(state.folders.single.error, contains('does not exist'));
      expect(state.folders.single.status, SyncItemStatus.error);
      expect(
          keep.existsSync(), isFalse); // The test deleted it, not the backend.
      expect(fixture.http.requests.any((request) => request.method == 'DELETE'),
          isFalse);
    });
  });

  group('error mapping and input validation', () {
    test('maps HTTP 401/403/404/409/429/500 and redacts response body',
        () async {
      await fixture.backend.connect();
      final cases = <int, SyncFailureCode>{
        401: SyncFailureCode.authRequired,
        403: SyncFailureCode.authRequired,
        404: SyncFailureCode.notFound,
        409: SyncFailureCode.alreadyRunning,
        429: SyncFailureCode.quotaExceeded,
        500: SyncFailureCode.protocol,
      };
      for (final entry in cases.entries) {
        fixture.http.fixedResponses['/rest/config/devices'] = SyncthingHttpResponse(
            entry.key,
            'bad key ${fixture.runner.starts.single.environment!['STGUIAPIKEY']}');
        await expectLater(
          fixture.backend.refresh(),
          _throwsCode(entry.value),
        );
      }
      expect(
          fixture.log.lines.join('\n'),
          isNot(contains(
              fixture.runner.starts.single.environment!['STGUIAPIKEY'])));
    });

    test('maps timeout, socket and format failures', () async {
      await fixture.backend.connect();
      fixture.http.sendError = TimeoutException('late');
      await expectLater(
          fixture.backend.refresh(), _throwsCode(SyncFailureCode.timeout));
      fixture.http.sendError = const SocketException('refused');
      await expectLater(
          fixture.backend.refresh(), _throwsCode(SyncFailureCode.network));
      fixture.http.sendError = const FormatException('broken JSON');
      await expectLater(
          fixture.backend.refresh(), _throwsCode(SyncFailureCode.protocol));
    });

    test(
        'rejects malformed IDs, unknown peers, empty selection and missing folder',
        () async {
      await fixture.backend.connect();
      await expectLater(fixture.backend.addDevice('../escape'),
          _throwsCode(SyncFailureCode.invalidPath));
      final shared = Directory(p.join(fixture.userHome.path, 'Shared'))
        ..createSync();
      await expectLater(
        fixture.backend
            .addFolder(SyncFolderInput(name: 'Shared', localPath: shared.path)),
        _throwsCode(SyncFailureCode.unsupported),
      );
      await expectLater(
        fixture.backend.addFolder(SyncFolderInput(
          name: 'Shared',
          localPath: shared.path,
          deviceIds: [remoteDeviceId],
        )),
        _throwsCode(SyncFailureCode.notFound),
      );
      await expectLater(
        fixture.backend.acceptPendingDevice(remoteDeviceId),
        _throwsCode(SyncFailureCode.notFound),
      );
      await expectLater(
        fixture.backend.setFolderPaused('missing', true),
        _throwsCode(SyncFailureCode.notFound),
      );
    });
  });
}

Matcher _throwsCode(SyncFailureCode code) =>
    throwsA(isA<SyncException>().having(
      (error) => error.code,
      'code',
      code,
    ));

void runtimeClose(Fixture fixture) => fixture.runtime.close();
