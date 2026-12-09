import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../sync_backend.dart';
import 'syncthing_support.dart';

class SyncthingExecutable {
  const SyncthingExecutable(this.path, this.version);

  final String path;
  final String version;
}

class SyncthingDiscovery {
  SyncthingDiscovery({
    SyncthingProcessRunner? runner,
    Map<String, String>? environment,
    String? workingDirectory,
    this.resourceRoots = const [],
    this.expectedVersion,
    this.expectedBundledSha256,
    this.commandTimeout = const Duration(seconds: 8),
  })  : _runner = runner ?? SyncthingProcessRunnerImpl(),
        environment = environment ?? Platform.environment,
        workingDirectory = workingDirectory ?? Directory.current.path;

  static const pinnedVersion = '2.1.7';
  static const pinnedBundledSha256 =
      'f5c12679f2bad1b5eff619ba7b04ead1a457e439a1e55dc640d4d8995d7f4dbd';
  static const pinnedWindowsBundledSha256 =
      'cd9aea20afda2b9bdba5aff2e6ac964ed5c2e741ed4ceb48ad9e1be096ca7891';

  final SyncthingProcessRunner _runner;
  final Map<String, String> environment;
  final String workingDirectory;
  final List<String> resourceRoots;
  final String? expectedVersion;
  final String? expectedBundledSha256;
  final Duration commandTimeout;

  /// Packaged sidecar first, then PATH. No shell is involved and no process
  /// from another installation is ever stopped.
  Future<SyncthingExecutable> discover() async {
    final executableName = Platform.isWindows ? 'syncthing.exe' : 'syncthing';
    final packaged = <String>[
      for (final root in resourceRoots)
        p.join(p.absolute(root), 'resources', 'tools', 'bin', executableName),
      p.join(File(Platform.resolvedExecutable).parent.path, 'resources',
          'tools', 'bin', executableName),
      p.join(p.dirname(File(Platform.resolvedExecutable).parent.path),
          'resources', 'tools', 'bin', executableName),
      p.join(p.absolute(workingDirectory), 'resources', 'tools', 'bin',
          executableName),
    ].map((path) => p.normalize(p.absolute(path))).toSet();
    final candidates = <String>[
      ...packaged,
      for (final directory
          in (environment['PATH'] ?? '').split(Platform.isWindows ? ';' : ':'))
        if (directory.isNotEmpty)
          p.join(directory, Platform.isWindows ? 'syncthing.exe' : 'syncthing'),
    ];
    final seen = <String>{};
    Object? lastError;
    for (final rawPath in candidates) {
      final path = p.normalize(p.absolute(rawPath));
      if (!seen.add(path)) continue;
      if (path.contains('\u0000') || !_isRunnable(path)) continue;
      try {
        if (packaged.contains(path)) {
          String? expected = expectedBundledSha256;
          if (expected == null) {
            final checksum = File('$path.sha256');
            if (await checksum.exists()) {
              expected =
                  (await checksum.readAsString()).trim().split(' ').first;
            }
          }
          if (expected == null || expected.isEmpty) {
            throw const SyncException(
              SyncFailureCode.sidecarMissing,
              'Bundled Syncthing SHA-256 sidecar is missing.',
            );
          }
          await _verifyBundledHash(path, expected);
        }
        final result =
            await _runner.run(path, ['--version']).timeout(commandTimeout);
        if (result.exitCode != 0) {
          lastError = 'exit ${result.exitCode}';
          continue;
        }
        final version = RegExp(r'\bv(\d+\.\d+\.\d+(?:[-+][0-9A-Za-z.-]+)?)\b')
            .firstMatch('${result.stdout}\n${result.stderr}')
            ?.group(1);
        if (version == null) {
          lastError = 'unrecognised version output';
          continue;
        }
        if (expectedVersion != null && version != expectedVersion) {
          lastError = 'version $version';
          continue;
        }
        return SyncthingExecutable(path, version);
      } catch (error) {
        lastError = error;
      }
    }
    if (lastError is SyncException) throw lastError;
    throw SyncException(
      SyncFailureCode.sidecarMissing,
      'No usable Syncthing sidecar found. Expected resources/tools/bin/syncthing '
      'or syncthing on PATH${expectedVersion == null ? '' : ' (version $expectedVersion)'}.'
      '${lastError == null ? '' : ' Last candidate: ${mapSyncthingError(lastError).message}'}',
    );
  }

  bool _isRunnable(String path) {
    try {
      final file = File(path);
      if (!file.existsSync()) return false;
      if (!Platform.isLinux) return true;
      return file.statSync().mode & 0x49 != 0;
    } on FileSystemException {
      return false;
    }
  }

  Future<void> _verifyBundledHash(String path, String expected) async {
    final hash = await _sha256(path);
    if (hash.toLowerCase() != expected.toLowerCase()) {
      throw const SyncException(
        SyncFailureCode.sidecarMissing,
        'Bundled Syncthing SHA-256 verification failed.',
      );
    }
  }

  Future<String> _sha256(String path) async {
    final digest = await sha256.bind(File(path).openRead()).first;
    return digest.toString();
  }
}
