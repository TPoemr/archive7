import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;
import 'package:xml/xml.dart';

import '../../platform/private_path.dart';
import '../sync_backend.dart';
import '../sync_center_state.dart';
import 'syncthing_discovery.dart';
import 'syncthing_support.dart';

class SyncthingBootstrap {
  SyncthingBootstrap({
    required this.home,
    required this.dataDirectory,
    required this.credentials,
    SyncthingProcessRunner? runner,
    SyncthingLog? log,
  })  : _runner = runner ?? SyncthingProcessRunnerImpl(),
        _log = log ?? SyncthingLog();

  static const credentialTarget = 'sync:syncthing:api-key';

  final Directory home;
  final Directory dataDirectory;
  final SyncCredentialStore credentials;
  final SyncthingProcessRunner _runner;
  final SyncthingLog _log;

  File get configFile => File(p.join(home.path, 'config.xml'));

  Future<SyncthingBootstrapResult> ensure(
    SyncthingExecutable executable, {
    required String localDeviceName,
  }) async {
    _preparePrivateHome();
    final (apiKey, persistence) = await _ensureApiKey();
    if (!configFile.existsSync()) {
      final environment = _environment(apiKey);
      final result = await _runner.run(
        executable.path,
        ['generate', '--home=${home.path}'],
        environment: environment,
      );
      if (result.exitCode != 0) {
        _log.write(
          'configuration generation failed: ${result.stderr}',
          secrets: {apiKey},
        );
        throw const SyncException(
          SyncFailureCode.sidecarCrashed,
          'Syncthing could not generate its private configuration.',
        );
      }
      if (!configFile.existsSync()) {
        throw const SyncException(
          SyncFailureCode.protocol,
          'Syncthing generation completed without creating config.xml.',
        );
      }
    }
    _applyManagedPolicy(localDeviceName);
    return SyncthingBootstrapResult(apiKey, persistence);
  }

  void _preparePrivateHome() {
    if (home.existsSync()) {
      final type = FileSystemEntity.typeSync(home.path, followLinks: false);
      if (type != FileSystemEntityType.directory) {
        throw const SyncException(
          SyncFailureCode.invalidPath,
          'Syncthing home must be a real directory, not a file or symbolic link.',
        );
      }
    } else {
      home.createSync(recursive: true);
    }
    // Refuse a symlinked ancestor as well: writing cert.pem/config.xml through
    // one would escape the application's private storage.
    if (!Platform.isWindows) {
      final probe = Directory(home.absolute.path);
      final parts = p.split(probe.path);
      var current = Directory(p.rootPrefix(probe.path)).path;
      for (final part in parts.skip(1)) {
        current = p.join(current, part);
        if (FileSystemEntity.typeSync(current, followLinks: false) ==
            FileSystemEntityType.link) {
          throw const SyncException(
            SyncFailureCode.invalidPath,
            'Syncthing home must not contain symbolic links.',
          );
        }
      }
      try {
        final stat = home.statSync();
        final permissions = stat.mode & 0x777;
        if (permissions != 0x700) {
          Process.runSync('chmod', ['0700', home.path]);
        }
      } on ProcessException {
        throw const SyncException(
          SyncFailureCode.permissionDenied,
          'Unable to secure the Syncthing home directory (0700 required).',
        );
      } on FileSystemException catch (error) {
        throw mapSyncthingError(error);
      }
      if ((home.statSync().mode & 0x1FF) != 0x1C0) {
        throw const SyncException(
          SyncFailureCode.permissionDenied,
          'Syncthing home permissions are not 0700.',
        );
      }
    } else {
      try {
        protectPrivatePathSync(home);
      } on FileSystemException {
        throw const SyncException(
          SyncFailureCode.permissionDenied,
          'Unable to secure the Syncthing home directory ACL.',
        );
      }
    }
    final protectedData = p.normalize(dataDirectory.absolute.path);
    final resolvedHome = home.resolveSymbolicLinksSync();
    if (p.equals(resolvedHome, protectedData) ||
        p.isWithin(resolvedHome, protectedData)) {
      throw const SyncException(
        SyncFailureCode.invalidPath,
        'Syncthing home escapes the expected private data directory.',
      );
    }
  }

  Future<(String, SyncCredentialPersistence)> _ensureApiKey() async {
    final existing = await credentials.read(credentialTarget);
    if (existing != null && existing.trim().isNotEmpty) {
      final persistence = await credentials.save(credentialTarget, existing);
      if (persistence == SyncCredentialPersistence.failed) {
        throw const SyncException(
          SyncFailureCode.credentialUnavailable,
          'Unable to retain the Syncthing API key in the secure credential store.',
        );
      }
      return (existing, persistence);
    }
    final random = Random.secure();
    final bytes = List<int>.generate(32, (_) => random.nextInt(256));
    final key = base64UrlEncode(bytes).replaceAll('=', '');
    final persistence = await credentials.save(credentialTarget, key);
    if (persistence == SyncCredentialPersistence.failed ||
        await credentials.read(credentialTarget) != key) {
      throw const SyncException(
        SyncFailureCode.credentialUnavailable,
        'Unable to save the Syncthing API key in the secure credential store.',
      );
    }
    return (key, persistence);
  }

  Map<String, String> _environment(String apiKey) => {
        'STHOMEDIR': home.path,
        'STGUIAPIKEY': apiKey,
        // Never inherit a user's explicit Syncthing paths or browser/API
        // overrides. PATH/HOME remain available to the child process.
        'STCONFDIR': '',
        'STDATADIR': '',
        'STGUIADDRESS': '',
      };

  void _applyManagedPolicy(String deviceName) {
    final document = XmlDocument.parse(configFile.readAsStringSync());
    final root = document.rootElement;
    root.setAttribute('version', '52');
    // Generated older configs may contain the built-in "default" folder.
    // Never remove explicitly configured folders on restart, and never touch
    // any file in a folder when disabling its configuration.
    root.children
        .whereType<XmlElement>()
        .where(
          (element) =>
              element.name.local == 'folder' &&
              element.getAttribute('id') == 'default',
        )
        .toList()
        .forEach(root.children.remove);

    var gui = root.findElements('gui').firstOrNull;
    if (gui == null) {
      gui = XmlElement(XmlName('gui'));
      root.children.insert(0, gui);
    }
    gui.setAttribute('enabled', 'true');
    gui.setAttribute('tls', 'false');
    _setChild(gui, 'address', '127.0.0.1:0');
    for (final name in ['apikey', 'user', 'password']) {
      _removeManagedElements(gui, name);
    }

    var options = root.findElements('options').firstOrNull;
    if (options == null) {
      options = XmlElement(XmlName('options'));
      root.children.add(options);
    }
    _setChild(options, 'listenAddress', 'tcp://0.0.0.0:0');
    _removeManagedElements(options, 'listenAddress');
    _setChild(options, 'listenAddress', 'tcp://0.0.0.0:0');
    _setChild(options, 'globalAnnounceEnabled', 'true');
    _setChild(options, 'localAnnounceEnabled', 'true');
    _setChild(options, 'relaysEnabled', 'true');
    _setChild(options, 'natEnabled', 'true');
    _setChild(options, 'startBrowser', 'false');
    _setChild(options, 'urAccepted', '-1');
    _setChild(options, 'urUniqueID', '');
    _setChild(options, 'autoUpgradeIntervalH', '0');
    _setChild(options, 'crashReportingEnabled', 'false');

    final localName = deviceName.trim();
    if (localName.isNotEmpty) {
      var localDevice = root.findElements('device').firstOrNull;
      if (localDevice == null) {
        localDevice = XmlElement(XmlName('device'));
        root.children.insert(0, localDevice);
      }
      localDevice.setAttribute('name', localName);
    }
    final temporary = File('${configFile.path}.tmp');
    temporary.writeAsStringSync(document.toXmlString(pretty: true),
        flush: true);
    try {
      protectPrivatePathSync(temporary);
      _replaceConfigAtomically(temporary);
      protectPrivatePathSync(configFile);
    } on ProcessException {
      throw const SyncException(
        SyncFailureCode.permissionDenied,
        'Unable to secure the Syncthing configuration file.',
      );
    } on FileSystemException {
      throw const SyncException(
        SyncFailureCode.permissionDenied,
        'Unable to replace the Syncthing configuration file.',
      );
    }
  }

  void _replaceConfigAtomically(File temporary) {
    if (!Platform.isWindows || !configFile.existsSync()) {
      temporary.renameSync(configFile.path);
      return;
    }
    final backup = File(
      '${configFile.path}.${DateTime.now().microsecondsSinceEpoch}.bak',
    );
    _retryFileSystem(() => configFile.renameSync(backup.path));
    try {
      _retryFileSystem(() => temporary.renameSync(configFile.path));
    } catch (error) {
      _log.write('configuration replacement failed: $error');
      try {
        _retryFileSystem(() => backup.renameSync(configFile.path));
      } catch (restoreError) {
        _log.write('configuration restore failed: $restoreError');
      }
      rethrow;
    }
    try {
      _retryFileSystem(() => backup.deleteSync());
    } catch (error) {
      _log.write('configuration backup cleanup failed: $error');
    }
  }

  void _retryFileSystem(void Function() action) {
    const attempts = 8;
    for (var attempt = 0;; attempt++) {
      try {
        action();
        return;
      } on FileSystemException {
        if (!Platform.isWindows || attempt == attempts - 1) rethrow;
        sleep(Duration(milliseconds: 20 * (attempt + 1)));
      }
    }
  }

  XmlElement _setChild(XmlElement parent, String name, String text) {
    final existing = parent.findElements(name).firstOrNull;
    final child = existing ?? XmlElement(XmlName(name));
    if (existing == null) parent.children.add(child);
    child.children
      ..clear()
      ..add(XmlText(text));
    return child;
  }

  void _removeManagedElements(XmlElement parent, String name) {
    parent.children
        .whereType<XmlElement>()
        .where((e) => e.name.local == name)
        .toList()
        .forEach(parent.children.remove);
  }
}

class SyncthingBootstrapResult {
  const SyncthingBootstrapResult(this.apiKey, this.persistence);

  final String apiKey;
  final SyncCredentialPersistence persistence;
}
