import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../sync_backend.dart';

/// Injection boundary for the HTTP transport. Tests never need a live socket.
abstract class SyncthingHttpTransport {
  Future<SyncthingHttpResponse> send(SyncthingHttpRequest request);
  void close();
}

class SyncthingHttpRequest {
  const SyncthingHttpRequest(this.method, this.uri, {this.body, this.apiKey});

  final String method;
  final Uri uri;
  final Object? body;
  final String? apiKey;
}

class SyncthingHttpResponse {
  const SyncthingHttpResponse(this.statusCode, this.body);

  final int statusCode;
  final String body;
}

class SyncthingApiException extends SyncException {
  const SyncthingApiException(
    super.code,
    super.message, {
    required this.statusCode,
    super.retryable,
  });

  final int statusCode;
}

class SyncthingHttpTransportImpl implements SyncthingHttpTransport {
  SyncthingHttpTransportImpl({Duration timeout = const Duration(seconds: 15)})
      : _client = HttpClient()..connectionTimeout = timeout;

  final HttpClient _client;

  @override
  Future<SyncthingHttpResponse> send(SyncthingHttpRequest request) async {
    final clientRequest = await _client
        .openUrl(request.method, request.uri)
        .timeout(const Duration(seconds: 15));
    clientRequest.followRedirects = false;
    clientRequest.headers.set(HttpHeaders.acceptHeader, 'application/json');
    final key = request.apiKey;
    if (key != null && key.isNotEmpty) {
      clientRequest.headers.set('X-API-Key', key);
    }
    if (request.body != null) {
      clientRequest.headers.contentType = ContentType.json;
      clientRequest.write(jsonEncode(request.body));
    }
    final response =
        await clientRequest.close().timeout(const Duration(seconds: 15));
    // REST responses are metadata, but bound untrusted input even if a peer
    // misbehaves or an endpoint unexpectedly returns a large object.
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in response) {
      bytes.add(chunk);
      if (bytes.length > 4 * 1024 * 1024) {
        await response.drain<void>().catchError((Object _) {});
        throw const SyncException(
          SyncFailureCode.protocol,
          'Syncthing returned an oversized REST response.',
        );
      }
    }
    return SyncthingHttpResponse(
      response.statusCode,
      utf8.decode(bytes.takeBytes(), allowMalformed: true),
    );
  }

  @override
  void close() => _client.close(force: true);
}

/// A child process created by this backend, and nobody else's process.
abstract class SyncthingChildProcess {
  int get pid;
  Future<int> get exitCode;
  Future<bool> terminate();
}

class SyncthingCommandResult {
  const SyncthingCommandResult(this.exitCode, this.stdout, this.stderr);

  final int exitCode;
  final String stdout;
  final String stderr;
}

abstract class SyncthingProcessRunner {
  Future<SyncthingCommandResult> run(
    String executable,
    List<String> arguments, {
    Map<String, String>? environment,
  });

  Future<SyncthingChildProcess> start(
    String executable,
    List<String> arguments, {
    Map<String, String>? environment,
    void Function(String line)? onOutput,
  });
}

class _IoChildProcess implements SyncthingChildProcess {
  _IoChildProcess(this._process);

  final Process _process;

  @override
  int get pid => _process.pid;

  @override
  Future<int> get exitCode => _process.exitCode;

  @override
  Future<bool> terminate() async => _process.kill();
}

class SyncthingProcessRunnerImpl implements SyncthingProcessRunner {
  SyncthingProcessRunnerImpl({
    this.commandTimeout = const Duration(seconds: 10),
    void Function(String line)? onOutput,
  }) : _onOutput = onOutput;

  final Duration commandTimeout;
  final void Function(String line)? _onOutput;

  @override
  Future<SyncthingCommandResult> run(
    String executable,
    List<String> arguments, {
    Map<String, String>? environment,
  }) async {
    try {
      final result = await Process.run(
        executable,
        arguments,
        environment: environment,
        includeParentEnvironment: true,
      ).timeout(commandTimeout);
      return SyncthingCommandResult(
        result.exitCode,
        _boundedText(result.stdout),
        _boundedText(result.stderr),
      );
    } on TimeoutException {
      // Process.run cannot selectively kill its child. Discovery/bootstrap
      // commands are short-lived; the outer timeout still turns this into a
      // typed failure instead of leaving a Dart future pending.
      throw const SyncException(
        SyncFailureCode.timeout,
        'Syncthing command timed out.',
        retryable: true,
      );
    }
  }

  @override
  Future<SyncthingChildProcess> start(
    String executable,
    List<String> arguments, {
    Map<String, String>? environment,
    void Function(String line)? onOutput,
  }) async {
    final process = await Process.start(
      executable,
      arguments,
      environment: environment,
      includeParentEnvironment: true,
      mode: ProcessStartMode.normal,
    );
    final output = onOutput ?? _onOutput;
    if (output != null) {
      _consumeOutput(process.stdout, output);
      _consumeOutput(process.stderr, output);
    } else {
      // Drain pipes even in silent mode so the child cannot block.
      unawaited(process.stdout.drain<void>().catchError((Object _) {}));
      unawaited(process.stderr.drain<void>().catchError((Object _) {}));
    }
    return _IoChildProcess(process);
  }

  void _consumeOutput(Stream<List<int>> stream, void Function(String) output) {
    utf8.decoder.bind(stream).transform(const LineSplitter()).listen(
          (line) =>
              output(line.length <= 2048 ? line : line.substring(0, 2048)),
          onError: (Object _) {},
          cancelOnError: false,
        );
  }

  String _boundedText(Object? value) {
    final text = value?.toString() ?? '';
    return text.length <= 4096 ? text : text.substring(0, 4096);
  }
}

/// A small fixed-size, redacted log sink. It never stores environments,
/// request headers, API keys, or unbounded sidecar output.
class SyncthingLog {
  SyncthingLog({this.capacity = 100, this.sink});

  final int capacity;
  final void Function(String line)? sink;
  final List<String> _lines = [];

  Iterable<String> get lines => _lines;

  void write(String message, {Set<String> secrets = const {}}) {
    var safe = SyncthingRedactor.redact(message, secrets);
    safe = safe.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (safe.length > 2048) safe = '${safe.substring(0, 2048)}…';
    final line = '[syncthing] $safe';
    _lines.add(line);
    if (_lines.length > capacity) _lines.removeAt(0);
    sink?.call(line);
  }
}

class SyncthingRedactor {
  static String redact(String input, Set<String> secrets) {
    var result = input;
    for (final secret in secrets) {
      if (secret.isNotEmpty) result = result.replaceAll(secret, '[redacted]');
    }
    result = result.replaceAllMapped(
      RegExp(
        r'((?:x-api-key|api[-_ ]?key|authorization)\s*[:=]\s*)'
        r'(bearer\s+)?([^\s,;}"&]+)',
        caseSensitive: false,
      ),
      (match) => '${match[1]}${match[2] ?? ''}[redacted]',
    );
    result = result.replaceAllMapped(
      RegExp(
        r'([?&](?:api[-_]?key|access_token)=)([^&\s]+)',
        caseSensitive: false,
      ),
      (match) => '${match[1]}[redacted]',
    );
    return result;
  }
}

SyncException mapSyncthingError(Object error,
    {Set<String> secrets = const {}}) {
  if (error is SyncthingApiException) {
    return SyncException(
      error.code,
      SyncthingRedactor.redact(error.message, secrets),
      retryable: error.retryable,
    );
  }
  if (error is SyncException) {
    return SyncException(
      error.code,
      SyncthingRedactor.redact(error.message, secrets),
      retryable: error.retryable,
    );
  }
  if (error is TimeoutException) {
    return const SyncException(
      SyncFailureCode.timeout,
      'Syncthing operation timed out.',
      retryable: true,
    );
  }
  if (error is HandshakeException) {
    return SyncException(
      SyncFailureCode.tls,
      SyncthingRedactor.redact(
          'Syncthing TLS handshake failed: $error', secrets),
    );
  }
  if (error is SocketException) {
    final code = error.osError?.errorCode;
    return SyncException(
      code == 13 || code == 1
          ? SyncFailureCode.permissionDenied
          : SyncFailureCode.network,
      SyncthingRedactor.redact(
          'Syncthing connection failed: ${error.message}', secrets),
      retryable: true,
    );
  }
  if (error is HttpException) {
    return SyncException(
      SyncFailureCode.protocol,
      SyncthingRedactor.redact(
          'Syncthing HTTP protocol error: $error', secrets),
    );
  }
  if (error is FileSystemException) {
    final code = error.osError?.errorCode;
    final failure = switch (code) {
      2 => SyncFailureCode.notFound,
      13 || 1 => SyncFailureCode.permissionDenied,
      28 => SyncFailureCode.diskSpace,
      _ => error.path?.contains('\u0000') == true
          ? SyncFailureCode.invalidPath
          : SyncFailureCode.unknown,
    };
    return SyncException(
      failure,
      SyncthingRedactor.redact(
          'Syncthing filesystem error: ${error.message}', secrets),
    );
  }
  if (error is ProcessException) {
    final failure = error.errorCode == 2 || error.errorCode == 127
        ? SyncFailureCode.sidecarMissing
        : SyncFailureCode.sidecarCrashed;
    return SyncException(
      failure,
      SyncthingRedactor.redact(
          'Syncthing process error: ${error.message}', secrets),
    );
  }
  if (error is FormatException) {
    return SyncException(
      SyncFailureCode.protocol,
      SyncthingRedactor.redact(
          'Invalid Syncthing data: ${error.message}', secrets),
    );
  }
  return SyncException(
    SyncFailureCode.unknown,
    SyncthingRedactor.redact('Syncthing operation failed: $error', secrets),
  );
}
