import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive7/core/sync/sync_credential_store.dart';
import 'package:archive7/core/sync/syncthing/syncthing_discovery.dart';
import 'package:archive7/core/sync/syncthing/syncthing_support.dart';
import 'package:path/path.dart' as p;
import 'package:xml/xml.dart';

const localDeviceId =
    'P56IOI7-MZJNU2Y-IQGDREY-DM2MGTI-MGL3BXN-PQ6W5BM-TBBZ4TJ-JZWICQ2';
const remoteDeviceId =
    'S7UKX27-GI7ZTXS-GC6RKUA-7AJGZ44-C6NAYEB-HSKTJQK-KJHU2NO-CWV7EQW';

class FakeVault implements SyncVaultGateway {
  FakeVault({this.available = true});

  @override
  bool available;
  final Map<String, String> values = {};

  @override
  Future<bool> save(String target, String secret, {String? note}) async {
    values[target] = secret;
    return true;
  }

  @override
  Future<String?> lookup(String target) async => values[target];

  @override
  Future<bool> remove(String target) async {
    values.remove(target);
    return true;
  }
}

class FakeDiscovery extends SyncthingDiscovery {
  FakeDiscovery(this.executable) : super();

  final SyncthingExecutable executable;
  Object? error;

  @override
  Future<SyncthingExecutable> discover() async {
    if (error != null) throw error!;
    return executable;
  }
}

class FakeChildProcess implements SyncthingChildProcess {
  FakeChildProcess(this.pid);

  @override
  final int pid;
  final Completer<int> _exit = Completer<int>();
  bool terminated = false;
  int? forcedExit;

  @override
  Future<int> get exitCode => _exit.future;

  void exit([int code = 0]) {
    if (!_exit.isCompleted) _exit.complete(code);
  }

  @override
  Future<bool> terminate() async {
    terminated = true;
    exit(forcedExit ?? 0);
    return true;
  }
}

class FakeProcessRunner implements SyncthingProcessRunner {
  FakeProcessRunner({this.commandTimeout = const Duration(seconds: 10)});

  final List<ProcessInvocation> runs = [];
  final Duration commandTimeout;
  final List<ProcessInvocation> starts = [];
  final List<FakeChildProcess> children = [];
  int generateExitCode = 0;
  bool generateConfig = true;

  @override
  Future<SyncthingCommandResult> run(
    String executable,
    List<String> arguments, {
    Map<String, String>? environment,
  }) async {
    runs.add(ProcessInvocation(executable, List.of(arguments), environment));
    if (arguments.contains('--version')) {
      return const SyncthingCommandResult(
          0, 'syncthing v2.1.7 linux-amd64', '');
    }
    if (arguments.contains('generate') && generateConfig) {
      final homeArg =
          arguments.firstWhere((argument) => argument.startsWith('--home='));
      final home = homeArg.substring('--home='.length);
      Directory(home).createSync(recursive: true);
      File(p.join(home, 'config.xml')).writeAsStringSync('''
<configuration version="52">
  <folder id="default" label="Default Folder" path="/tmp/default" type="sendreceive" />
  <gui enabled="true" tls="false"><address>127.0.0.1:8384</address><apikey>discarded-generated-key</apikey></gui>
  <options><listenAddress>default</listenAddress><startBrowser>true</startBrowser><urAccepted>0</urAccepted><autoUpgradeIntervalH>12</autoUpgradeIntervalH><crashReportingEnabled>true</crashReportingEnabled></options>
</configuration>''');
    }
    return SyncthingCommandResult(
        generateExitCode, '', 'failure $generateExitCode');
  }

  @override
  Future<SyncthingChildProcess> start(
    String executable,
    List<String> arguments, {
    Map<String, String>? environment,
    void Function(String line)? onOutput,
  }) async {
    starts.add(ProcessInvocation(executable, List.of(arguments), environment));
    onOutput?.call('started with STGUIAPIKEY=${environment?['STGUIAPIKEY']}');
    final child = FakeChildProcess(1000 + children.length);
    children.add(child);
    return child;
  }
}

class ProcessInvocation {
  const ProcessInvocation(this.executable, this.arguments, this.environment);

  final String executable;
  final List<String> arguments;
  final Map<String, String>? environment;
}

class FakeHttpTransport implements SyncthingHttpTransport {
  FakeHttpTransport({this.port = 48384, this.localId = localDeviceId}) {
    devices.add({
      'deviceID': localId,
      'name': 'Test Linux',
      'addresses': ['dynamic'],
      'paused': false,
    });
  }

  final int port;
  final String localId;
  File? configFile;
  final List<SyncthingHttpRequest> requests = [];
  final List<Map<String, dynamic>> postedDevices = [];
  final List<Map<String, dynamic>> postedFolders = [];
  final List<Map<String, dynamic>> patches = [];
  final List<Map<String, dynamic>> events = [];
  final List<Map<String, dynamic>> devices = [];
  final List<Map<String, dynamic>> folders = [];
  String? _apiKey;
  final Map<String, Map<String, dynamic>> pendingDevices = {};
  final Map<String, Map<String, dynamic>> pendingFolders = {};
  final Map<String, Map<String, dynamic>> connections = {};
  final Map<String, Map<String, dynamic>> folderErrors = {};
  final Map<String, Map<String, dynamic>> folderStatus = {};
  final Map<String, SyncthingHttpResponse> fixedResponses = {};
  Object? sendError;
  bool healthReady = true;
  bool shutdown = false;
  int nextEventId = 0;
  int invalidApiKeyRequests = 0;

  String get apiBaseUrl => 'http://127.0.0.1:$port';

  @override
  Future<SyncthingHttpResponse> send(SyncthingHttpRequest request) async {
    requests.add(request);
    if (sendError != null) throw sendError!;
    final fixed = fixedResponses[request.uri.path];
    if (fixed != null) return fixed;
    if (request.uri.path == '/rest/noauth/health') {
      return SyncthingHttpResponse(healthReady ? 200 : 503,
          healthReady ? '{"status":"OK"}' : 'not ready');
    }
    final apiKey = request.apiKey;
    if (apiKey == null || apiKey.isEmpty) {
      invalidApiKeyRequests++;
      return const SyncthingHttpResponse(403, 'missing API key');
    }
    _apiKey ??= apiKey;
    if (apiKey != _apiKey) {
      invalidApiKeyRequests++;
      return const SyncthingHttpResponse(403, 'bad API key');
    }
    final path = request.uri.path;
    if (path == '/rest/system/shutdown') {
      shutdown = true;
      return const SyncthingHttpResponse(200, '{}');
    }
    if (path == '/rest/system/status') {
      return _object({'myID': localId, 'uptime': 3});
    }
    if (path == '/rest/system/connections') {
      return _object({'connections': connections});
    }
    if (path == '/rest/config') {
      return _object({
        'version': 52,
        'deviceName': 'Test Linux',
        'devices': devices,
        'folders': folders,
      });
    }
    if (path == '/rest/config/defaults/device') {
      return _object({
        'deviceID': '',
        'name': '',
        'addresses': ['dynamic'],
        'compression': 'metadata',
        'paused': false,
        'autoAcceptFolders': false,
      });
    }
    if (path == '/rest/config/defaults/folder') {
      return _object({
        'id': '',
        'label': '',
        'path': '',
        'type': 'sendreceive',
        'paused': false,
        'devices': [
          {'deviceID': localId, 'introducedBy': ''},
        ],
        'rescanIntervalS': 3600,
        'fsWatcherEnabled': true,
      });
    }
    if (path == '/rest/config/devices' && request.method == 'POST') {
      final body = Map<String, dynamic>.from(request.body as Map);
      postedDevices.add(body);
      devices.removeWhere((device) => device['deviceID'] == body['deviceID']);
      devices.add(body);
      pendingDevices.remove('${body['deviceID']}');
      return _object(body);
    }
    if (path == '/rest/config/devices') return _list(devices);
    if (path.startsWith('/rest/config/folders/')) {
      final id = path.split('/').last;
      if (request.method == 'GET') {
        final folder = folders.where((value) => value['id'] == id).firstOrNull;
        return folder == null
            ? const SyncthingHttpResponse(404, 'folder missing')
            : _object(folder);
      }
      if (request.method == 'PATCH') {
        final body = Map<String, dynamic>.from(request.body as Map);
        patches.add(body);
        final folder = folders.where((value) => value['id'] == id).first;
        folder.addAll(body);
        _persistFolders();
        return _object(folder);
      }
    }
    if (path == '/rest/config/folders' && request.method == 'POST') {
      final body = Map<String, dynamic>.from(request.body as Map);
      postedFolders.add(body);
      folders.removeWhere((folder) => folder['id'] == body['id']);
      folders.add(body);
      _persistFolders();
      return _object(body);
    }
    if (path == '/rest/config/folders') return _list(folders);
    if (path == '/rest/cluster/pending/devices') {
      return _object(pendingDevices);
    }
    if (path == '/rest/cluster/pending/folders') {
      return _object(pendingFolders);
    }
    if (path == '/rest/events') {
      final since = int.parse(request.uri.queryParameters['since'] ?? '0');
      final result =
          events.where((event) => (event['id'] as int) > since).toList();
      return _list(result);
    }
    if (path == '/rest/folder/errors') {
      return _object(folderErrors[request.uri.queryParameters['folder']] ??
          {'folder': request.uri.queryParameters['folder'], 'errors': []});
    }
    if (path == '/rest/db/status') {
      return _object(folderStatus[request.uri.queryParameters['folder']] ??
          _idleStatus(request.uri.queryParameters['folder']));
    }
    return const SyncthingHttpResponse(404, 'unknown fake endpoint');
  }

  void _persistFolders() {
    final file = configFile;
    if (file == null || !file.existsSync()) return;
    final document = XmlDocument.parse(file.readAsStringSync());
    final root = document.rootElement;
    root.children
        .whereType<XmlElement>()
        .where((element) => element.name.local == 'folder')
        .toList()
        .forEach(root.children.remove);
    for (final folder in folders) {
      final element = XmlElement(XmlName('folder'));
      for (final name in ['id', 'label', 'path', 'type']) {
        element.setAttribute(name, '${folder[name] ?? ''}');
      }
      element.setAttribute('paused', '${folder['paused'] == true}');
      final devices = folder['devices'];
      if (devices is List) {
        for (final device in devices.whereType<Map>()) {
          element.children.add(XmlElement(XmlName('device'))
            ..setAttribute('id', '${device['deviceID'] ?? ''}')
            ..setAttribute('introducedBy', '${device['introducedBy'] ?? ''}')
            ..setAttribute(
                'encryptionPassword', '${device['encryptionPassword'] ?? ''}'));
        }
      }
      root.children.add(element);
    }
    file.writeAsStringSync(document.toXmlString(pretty: true), flush: true);
  }

  @override
  void close() {}

  Map<String, dynamic> _idleStatus(String? folder) => {
        'folder': folder,
        'state': 'idle',
        'stateChanged': '2026-11-24T07:00:00Z',
        'globalBytes': 100,
        'localBytes': 100,
        'inSyncBytes': 100,
        'needBytes': 0,
        'needTotalItems': 0,
        'pullErrors': 0,
      };

  SyncthingHttpResponse _object(Map<String, dynamic> value) =>
      SyncthingHttpResponse(200, jsonEncode(value));
  SyncthingHttpResponse _list(List<Map<String, dynamic>> value) =>
      SyncthingHttpResponse(200, jsonEncode(value));
}

class TestClock {
  TestClock(this.value);
  DateTime value;

  DateTime now() => value;
  Future<void> sleep(Duration duration) async {
    value = value.add(duration);
  }
}
