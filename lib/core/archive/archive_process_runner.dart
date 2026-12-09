import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../platform/private_path.dart';

import '../search/bundled_tool_resolver.dart';

/// Resolves one executable name (or an explicit path) to a safe candidate.
typedef ArchiveExecutableResolver = String? Function(List<String> candidates);

/// Supplies the environment used by bundled command-line tools.
typedef ArchiveEnvironmentProvider = Map<String, String> Function();

class ArchiveProcessRequest {
  ArchiveProcessRequest({
    required List<String> executableCandidates,
    required List<String> arguments,
    this.workingDirectoryParent,
    Map<String, String>? environment,
    this.timeout = const Duration(minutes: 2),
    this.maxOutputBytes = 64 * 1024,
    this.outputFile,
    this.maxOutputFileBytes,
    this.isCancelled,
  })  : assert(timeout > Duration.zero),
        assert(maxOutputBytes > 0),
        assert((outputFile == null) == (maxOutputFileBytes == null)),
        assert(maxOutputFileBytes == null || maxOutputFileBytes > 0),
        executableCandidates = List<String>.unmodifiable(executableCandidates),
        arguments = List<String>.unmodifiable(arguments),
        environment = environment == null
            ? null
            : Map<String, String>.unmodifiable(environment);

  final List<String> executableCandidates;
  final List<String> arguments;

  /// A private child directory is created here and removed after the process.
  /// Defaults to the system temporary directory.
  final Directory? workingDirectoryParent;
  final Map<String, String>? environment;
  final Duration timeout;

  /// Maximum retained bytes for each of stdout and stderr. Both streams are
  /// still drained after the limit is reached, and the process is stopped.
  final int maxOutputBytes;
  final File? outputFile;
  final int? maxOutputFileBytes;
  final bool Function()? isCancelled;
}

class ArchiveProcessResult {
  const ArchiveProcessResult({
    required this.executable,
    required this.exitCode,
    this.stdout = '',
    this.stderr = '',
    this.timedOut = false,
    this.cancelled = false,
    this.outputTruncated = false,
    this.streamError,
  });

  final String executable;
  final int exitCode;
  final String stdout;
  final String stderr;
  final bool timedOut;
  final bool cancelled;
  final bool outputTruncated;
  final String? streamError;

  bool get succeeded =>
      exitCode == 0 &&
      !timedOut &&
      !cancelled &&
      !outputTruncated &&
      streamError == null;
}

class ArchiveProcessException implements Exception {
  const ArchiveProcessException(this.message, {this.result});

  final String message;
  final ArchiveProcessResult? result;

  @override
  String toString() => message;
}

abstract class ArchiveProcessRunner {
  Future<String?> resolveExecutable(List<String> candidates);

  Future<ArchiveProcessResult> run(ArchiveProcessRequest request);
}

/// Creates a mode-0700 directory on POSIX. Windows inherits the platform ACL
/// of [parent]. The final path is checked again after creation so callers never
/// receive a link as a working directory.
Future<Directory> createArchivePrivateDirectory({
  required Directory parent,
  String prefix = '.archive7-private-',
}) async {
  if (prefix.isEmpty || prefix.contains('/') || prefix.contains('\\')) {
    throw ArgumentError.value(prefix, 'prefix');
  }
  if (FileSystemEntity.typeSync(parent.path, followLinks: false) !=
      FileSystemEntityType.directory) {
    throw FileSystemException(
        'Working directory parent is not a directory', parent.path);
  }
  final canonicalParent = Directory(await parent.resolveSymbolicLinks());
  final directory = await canonicalParent.createTemp(prefix);
  try {
    await protectPrivatePath(directory);
    if (FileSystemEntity.typeSync(directory.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      throw FileSystemException(
          'Working directory is not a regular directory', directory.path);
    }
    return directory;
  } catch (_) {
    try {
      await deleteArchiveDirectoryNoFollow(directory);
    } on FileSystemException {
      // Preserve the original, more useful error.
    }
    rethrow;
  }
}

/// Deletes a private tree without following links. This is used after running
/// untrusted conversion tools, which may replace a child directory with a link.
Future<void> deleteArchiveDirectoryNoFollow(Directory directory) =>
    _deleteArchiveEntityNoFollow(directory);

Future<void> _deleteArchiveEntityNoFollow(FileSystemEntity entity) async {
  final type = FileSystemEntity.typeSync(entity.path, followLinks: false);
  switch (type) {
    case FileSystemEntityType.notFound:
      return;
    case FileSystemEntityType.link:
      await Link(entity.path).delete();
      return;
    case FileSystemEntityType.file:
      await File(entity.path).delete();
      return;
    case FileSystemEntityType.directory:
      await for (final child
          in Directory(entity.path).list(followLinks: false)) {
        await _deleteArchiveEntityNoFollow(child);
      }
      await Directory(entity.path).delete();
    case FileSystemEntityType.pipe:
    case FileSystemEntityType.unixDomainSock:
      await File(entity.path).delete();
  }
}

class BundledArchiveProcessRunner implements ArchiveProcessRunner {
  BundledArchiveProcessRunner({
    ArchiveExecutableResolver? resolver,
    ArchiveEnvironmentProvider? environmentProvider,
    this.terminationGrace = const Duration(milliseconds: 300),
  })  : assert(terminationGrace >= Duration.zero),
        _resolver = resolver ??
            ((candidates) => BundledToolResolver.execute(candidates.single)),
        _environmentProvider =
            environmentProvider ?? BundledToolResolver.processEnvironment;

  final ArchiveExecutableResolver _resolver;
  final ArchiveEnvironmentProvider _environmentProvider;
  final Duration terminationGrace;

  bool _looksLikePath(String candidate) =>
      p.isAbsolute(candidate) ||
      candidate.startsWith('.') ||
      candidate.contains('/') ||
      candidate.contains('\\') ||
      candidate.contains(':');

  String? _checkedExecutable(String? candidate) {
    if (candidate == null ||
        candidate.isEmpty ||
        candidate.contains('\u0000')) {
      return null;
    }
    final file = File(candidate).absolute;
    if (FileSystemEntity.typeSync(file.path, followLinks: false) !=
        FileSystemEntityType.file) {
      return null;
    }
    if (!Platform.isWindows) {
      final mode = file.statSync().mode;
      if ((mode & 0x49) == 0) return null;
    }
    try {
      // Use the canonical path for Process.start. A link supplied as the tool
      // itself was rejected above; links in parent components are resolved.
      return file.resolveSymbolicLinksSync();
    } on FileSystemException {
      return null;
    }
  }

  @override
  Future<String?> resolveExecutable(List<String> candidates) async {
    for (final candidate in candidates) {
      if (candidate.isEmpty) continue;
      try {
        final resolved =
            _looksLikePath(candidate) ? candidate : _resolver([candidate]);
        final safe = _checkedExecutable(resolved);
        if (safe != null) return safe;
      } on FileSystemException {
        // Try the next candidate rather than executing a questionable target.
      } on ArgumentError {
        // Invalid paths are not executable candidates.
      }
    }
    return null;
  }

  @override
  Future<ArchiveProcessResult> run(ArchiveProcessRequest request) async {
    if (request.isCancelled?.call() ?? false) {
      return const ArchiveProcessResult(
        executable: '',
        exitCode: -1,
        cancelled: true,
      );
    }
    final executable = await resolveExecutable(request.executableCandidates);
    if (executable == null) {
      throw ArchiveProcessException(
          'No safe regular executable found: ${request.executableCandidates.join(', ')}');
    }

    Directory? work;
    var processStarted = false;
    late final Process child;
    Timer? cancellationTimer;
    Timer? outputLimitTimer;
    var checkingOutputFile = false;
    Timer? timeoutTimer;
    StreamSubscription<List<int>>? stdoutSubscription;
    StreamSubscription<List<int>>? stderrSubscription;
    try {
      work = await createArchivePrivateDirectory(
        parent: request.workingDirectoryParent ?? Directory.systemTemp,
      );
      child = await Process.start(
        executable,
        request.arguments,
        workingDirectory: work.path,
        environment: {
          ..._environmentProvider(),
          ...?request.environment,
        },
        includeParentEnvironment: true,
        runInShell: false,
        mode: ProcessStartMode.normal,
      );

      processStarted = true;

      final exit = Completer<int>();
      var exited = false;
      unawaited(child.exitCode.then((code) {
        exited = true;
        if (!exit.isCompleted) exit.complete(code);
      }, onError: (Object error, StackTrace stack) {
        exited = true;
        if (!exit.isCompleted) exit.completeError(error, stack);
      }));

      final stdoutBytes = BytesBuilder(copy: false);
      final stderrBytes = BytesBuilder(copy: false);
      final stdoutDone = Completer<void>();
      final stderrDone = Completer<void>();
      final stop = Completer<void>();
      var stopping = false;
      var timedOut = false;
      var cancelled = false;
      var outputTruncated = false;
      String? streamError;

      void requestStop(String reason) {
        if (stopping) return;
        stopping = true;
        timedOut = reason == 'timeout';
        cancelled = reason == 'cancelled';
        outputTruncated = reason == 'outputLimit' || outputTruncated;
        if (!stop.isCompleted) stop.complete();
        child.kill(ProcessSignal.sigterm);
      }

      void retain(List<int> chunk, BytesBuilder destination, int limit) {
        final remaining = limit - destination.length;
        if (remaining <= 0) {
          outputTruncated = true;
          requestStop('outputLimit');
          return;
        }
        if (chunk.length > remaining) {
          destination.add(chunk.sublist(0, remaining));
          outputTruncated = true;
          requestStop('outputLimit');
        } else {
          destination.add(chunk);
        }
      }

      void listen(
        Stream<List<int>> stream,
        BytesBuilder destination,
        int limit,
        Completer<void> done,
        void Function(StreamSubscription<List<int>>) register,
      ) {
        var finished = false;
        void finish() {
          if (!finished) {
            finished = true;
            done.complete();
          }
        }

        final subscription = stream.listen(
          (chunk) => retain(chunk, destination, limit),
          onError: (Object error, StackTrace stack) {
            streamError ??= error.toString();
            finish();
          },
          onDone: finish,
          cancelOnError: false,
        );
        register(subscription);
      }

      listen(child.stdout, stdoutBytes, request.maxOutputBytes, stdoutDone,
          (subscription) => stdoutSubscription = subscription);
      listen(child.stderr, stderrBytes, request.maxOutputBytes, stderrDone,
          (subscription) => stderrSubscription = subscription);

      if (request.isCancelled != null) {
        cancellationTimer =
            Timer.periodic(const Duration(milliseconds: 25), (_) {
          if (request.isCancelled?.call() ?? false) requestStop('cancelled');
        });
      }
      timeoutTimer = Timer(request.timeout, () => requestStop('timeout'));
      final outputFile = request.outputFile;
      final outputLimit = request.maxOutputFileBytes;
      if (outputFile != null && outputLimit != null) {
        outputLimitTimer =
            Timer.periodic(const Duration(milliseconds: 50), (_) async {
          if (checkingOutputFile || stopping) return;
          checkingOutputFile = true;
          try {
            if (await outputFile.length() > outputLimit) {
              requestStop('outputLimit');
            }
          } on FileSystemException {
            // The child may not have created the output yet.
          } finally {
            checkingOutputFile = false;
          }
        });
      }

      await Future.any<void>([
        Future.wait<void>([exit.future, stdoutDone.future, stderrDone.future]),
        stop.future,
      ]);

      var code = exit.isCompleted ? await exit.future : -1;
      if (stopping) {
        if (!exited) {
          await Future.any<void>([
            exit.future,
            Future<void>.delayed(terminationGrace),
          ]);
        }
        if (!exited) child.kill(ProcessSignal.sigkill);
        await Future.any<void>([
          exit.future,
          Future<void>.delayed(const Duration(milliseconds: 100)),
        ]);
        if (exit.isCompleted) code = await exit.future;
        await stdoutSubscription?.cancel();
        await stderrSubscription?.cancel();
      }

      return ArchiveProcessResult(
        executable: executable,
        exitCode: code,
        stdout: utf8.decode(stdoutBytes.takeBytes(), allowMalformed: true),
        stderr: utf8.decode(stderrBytes.takeBytes(), allowMalformed: true),
        timedOut: timedOut,
        cancelled: cancelled,
        outputTruncated: outputTruncated,
        streamError: streamError,
      );
    } on ArchiveProcessException {
      rethrow;
    } catch (error) {
      if (processStarted) child.kill(ProcessSignal.sigkill);
      throw ArchiveProcessException('Unable to run $executable: $error');
    } finally {
      cancellationTimer?.cancel();
      outputLimitTimer?.cancel();
      timeoutTimer?.cancel();
      await stdoutSubscription?.cancel();
      await stderrSubscription?.cancel();
      if (work != null) {
        try {
          await deleteArchiveDirectoryNoFollow(work);
        } on FileSystemException catch (error) {
          throw ArchiveProcessException(
              'Unable to clean process working directory: $error');
        }
      }
    }
  }
}
