import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../sync_backend.dart';
import 'syncthing_discovery.dart';
import 'syncthing_support.dart';

typedef SyncthingSleep = Future<void> Function(Duration duration);
typedef SyncthingPortAllocator = Future<int> Function();

class SyncthingOwnedProcess {
  SyncthingOwnedProcess({
    required this.child,
    required this.executable,
    required this.apiBaseUrl,
    required this.apiKey,
  });

  final SyncthingChildProcess child;
  final SyncthingExecutable executable;
  final String apiBaseUrl;
  final String apiKey;

  String get id => 'pid:${child.pid}';
}

class SyncthingRuntime {
  SyncthingRuntime({
    SyncthingProcessRunner? runner,
    SyncthingHttpTransport? http,
    SyncthingLog? log,
    SyncthingSleep sleep = _defaultSleep,
    SyncthingPortAllocator allocateLoopbackPort = allocateRandomLoopbackPort,
    DateTime Function() now = DateTime.now,
    this.startupTimeout = const Duration(seconds: 20),
    this.shutdownTimeout = const Duration(seconds: 5),
  })  : _runner = runner ?? SyncthingProcessRunnerImpl(),
        _http = http ?? SyncthingHttpTransportImpl(),
        _log = log ?? SyncthingLog(),
        _sleep = sleep,
        _now = now,
        _allocatePort = allocateLoopbackPort;

  final SyncthingProcessRunner _runner;
  final SyncthingHttpTransport _http;
  final SyncthingLog _log;
  final SyncthingSleep _sleep;
  final SyncthingPortAllocator _allocatePort;
  final DateTime Function() _now;
  final Duration startupTimeout;
  final Duration shutdownTimeout;
  SyncthingOwnedProcess? _owned;

  SyncthingOwnedProcess? get owned => _owned;

  Future<SyncthingOwnedProcess> start(
    SyncthingExecutable executable, {
    required Directory home,
    required String apiKey,
  }) async {
    if (_owned != null) {
      throw const SyncException(
        SyncFailureCode.alreadyRunning,
        'This backend already owns a running Syncthing process.',
      );
    }
    final port = await _allocatePort();
    if (port < 1 || port > 65535) {
      throw const SyncException(
        SyncFailureCode.protocol,
        'Syncthing port allocator returned an invalid port.',
      );
    }
    final address = 'http://127.0.0.1:$port';
    final environment = {
      'STHOMEDIR': home.path,
      'STGUIAPIKEY': apiKey,
      'STCONFDIR': '',
      'STDATADIR': '',
      'STNOBROWSER': '1',
    };
    final child = await _runner.start(
      executable.path,
      [
        'serve',
        '--home=${home.path}',
        '--gui-address=$address',
        '--no-browser',
      ],
      environment: environment,
      onOutput: (line) => _log.write(line, secrets: {apiKey}),
    );
    final process = SyncthingOwnedProcess(
      child: child,
      executable: executable,
      apiBaseUrl: address,
      apiKey: apiKey,
    );
    _owned = process;
    try {
      await _waitUntilReady(process);
      return process;
    } catch (_) {
      _owned = null;
      await _terminateOwned(process.child, apiKey);
      rethrow;
    }
  }

  Future<void> _waitUntilReady(SyncthingOwnedProcess process) async {
    final deadline = _now().add(startupTimeout);
    Object? lastError;
    while (_now().isBefore(deadline)) {
      if (await childExited(process.child)) {
        throw SyncException(
          SyncFailureCode.sidecarCrashed,
          'Syncthing exited during startup (pid ${process.child.pid}).',
        );
      }
      try {
        final health = await _request(process, '/rest/noauth/health');
        if (health.statusCode == 200) {
          final status = await _request(process, '/rest/system/status');
          if (status.statusCode == 200) {
            final body = decodeSyncthingJson(status.body);
            if (body case {'myID': final String id} when id.isNotEmpty) {
              return;
            }
          }
          lastError = 'system/status did not return a device ID';
        } else {
          lastError = 'health returned HTTP ${health.statusCode}';
        }
      } catch (error) {
        lastError = mapSyncthingError(error, secrets: {process.apiKey});
      }
      await _sleep(const Duration(milliseconds: 200));
    }
    throw SyncException(
      lastError is SyncException && lastError.code == SyncFailureCode.timeout
          ? SyncFailureCode.timeout
          : SyncFailureCode.sidecarCrashed,
      'Syncthing did not become ready: ${lastError?.toString() ?? 'startup timeout'}',
      retryable: true,
    );
  }

  Future<SyncthingHttpResponse> request(
    SyncthingOwnedProcess process,
    String path, {
    String method = 'GET',
    Object? body,
    Map<String, String> query = const {},
    bool authenticated = true,
  }) async {
    final uri = Uri.parse('${process.apiBaseUrl}$path').replace(
      queryParameters: query.isEmpty ? null : query,
    );
    try {
      final response = await _http
          .send(SyncthingHttpRequest(
            method,
            uri,
            body: body,
            apiKey: authenticated ? process.apiKey : null,
          ))
          .timeout(const Duration(seconds: 15));
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw _httpException(response, process.apiKey);
      }
      return response;
    } on TimeoutException {
      throw const SyncException(
        SyncFailureCode.timeout,
        'Syncthing REST request timed out.',
        retryable: true,
      );
    } on HttpException catch (error) {
      throw SyncException(
        SyncFailureCode.protocol,
        'Syncthing REST $method ${uri.path} failed: '
        '${SyncthingRedactor.redact('$error', {process.apiKey})}',
      );
    } on SyncthingApiException {
      rethrow;
    } catch (error) {
      throw mapSyncthingError(error, secrets: {process.apiKey});
    }
  }

  SyncthingApiException _httpException(
      SyncthingHttpResponse response, String apiKey) {
    final detail = SyncthingRedactor.redact(response.body, {apiKey})
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    final bounded = detail.length > 512 ? detail.substring(0, 512) : detail;
    final failure = switch (response.statusCode) {
      400 || 422 => SyncFailureCode.invalidPath,
      401 || 403 => SyncFailureCode.authRequired,
      404 => SyncFailureCode.notFound,
      409 => SyncFailureCode.alreadyRunning,
      429 || 507 => SyncFailureCode.quotaExceeded,
      >= 500 => SyncFailureCode.protocol,
      _ => SyncFailureCode.protocol,
    };
    final retryable = response.statusCode == 429 || response.statusCode >= 500;
    return SyncthingApiException(
      failure,
      'Syncthing REST ${response.statusCode}${bounded.isEmpty ? '' : ': $bounded'}',
      statusCode: response.statusCode,
      retryable: retryable,
    );
  }

  Future<SyncthingHttpResponse> _request(
    SyncthingOwnedProcess process,
    String path,
  ) async {
    try {
      return await _http
          .send(SyncthingHttpRequest(
            'GET',
            Uri.parse('${process.apiBaseUrl}$path'),
            apiKey: path == '/rest/noauth/health' ? null : process.apiKey,
          ))
          .timeout(const Duration(seconds: 3));
    } catch (error) {
      throw mapSyncthingError(error, secrets: {process.apiKey});
    }
  }

  Future<void> stop(SyncthingOwnedProcess process, {String? apiKey}) async {
    if (!identical(_owned, process)) return;
    _owned = null;
    final secrets = {apiKey ?? process.apiKey};
    try {
      await request(process, '/rest/system/shutdown', method: 'POST');
    } catch (error) {
      _log.write(
          'graceful shutdown unavailable: ${mapSyncthingError(error, secrets: secrets)}',
          secrets: secrets);
    }
    try {
      await process.child.exitCode.timeout(shutdownTimeout);
      return;
    } on TimeoutException {
      _log.write('graceful shutdown timed out; signalling owned child',
          secrets: secrets);
    }
    await _terminateOwned(process.child, process.apiKey);
  }

  Future<void> _terminateOwned(
      SyncthingChildProcess child, String apiKey) async {
    final secrets = {apiKey};
    try {
      if (await childExited(child)) return;
      await child.terminate();
      await child.exitCode.timeout(shutdownTimeout);
    } on TimeoutException {
      _log.write('owned child did not stop after SIGTERM', secrets: secrets);
    } catch (error) {
      _log.write(
          'owned child termination failed: ${mapSyncthingError(error, secrets: secrets)}',
          secrets: secrets);
    }
  }

  Future<bool> childExited(SyncthingChildProcess child) async {
    try {
      final code = await child.exitCode.timeout(
        const Duration(milliseconds: 50),
        onTimeout: () => -1,
      );
      return code >= 0;
    } catch (_) {
      return true;
    }
  }

  void close() => _http.close();
}

Future<void> _defaultSleep(Duration duration) => Future<void>.delayed(duration);

Future<int> allocateRandomLoopbackPort() async {
  final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = server.port;
  await server.close();
  return port;
}

Map<String, dynamic> decodeSyncthingJson(String body) {
  final decoded = jsonDecode(body);
  if (decoded is! Map<String, dynamic>) {
    throw const FormatException('Expected a JSON object.');
  }
  return decoded;
}

List<Map<String, dynamic>> decodeSyncthingJsonList(String body) {
  final decoded = jsonDecode(body);
  if (decoded is! List) {
    throw const FormatException('Expected a JSON array.');
  }
  return decoded
      .whereType<Map>()
      .map((value) => Map<String, dynamic>.from(value))
      .toList();
}
