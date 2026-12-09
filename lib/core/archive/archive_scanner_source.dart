import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'archive_models.dart';
import 'archive_process_runner.dart';
import 'archive_support.dart';

class ArchiveScannerSource {
  ArchiveScannerSource({
    ArchiveProcessRunner? runner,
    this.maxScanBytes = 512 * 1024 * 1024,
  }) : _runner = runner ?? BundledArchiveProcessRunner();

  final ArchiveProcessRunner _runner;
  final int maxScanBytes;

  Future<List<String>> discoverDevices() async {
    final executable = await _runner.resolveExecutable(const ['scanimage']);
    if (executable == null) {
      throw StateError('SANE scanimage is not installed');
    }
    final result = await _runner.run(ArchiveProcessRequest(
      executableCandidates: const ['scanimage'],
      arguments: const ['-L'],
      timeout: const Duration(seconds: 20),
      maxOutputBytes: 64 * 1024,
    ));
    if (!result.succeeded) {
      throw StateError('Unable to list SANE scanners: ${result.stderr.trim()}');
    }
    final devices = RegExp(r"device\s+'([^']+)'")
        .allMatches(result.stdout)
        .map((match) => match.group(1)!)
        .toSet()
        .toList(growable: false);
    if (devices.isEmpty) {
      throw StateError('No SANE scanners detected');
    }
    return devices;
  }

  Future<PreparedContentIntake> capture({
    required String device,
    required int dpi,
    required ScanColorMode mode,
    required ScanOutputFormat format,
    String title = '',
  }) async {
    if (device.isEmpty || device.contains('\u0000')) {
      throw const FormatException('Scanner device is invalid');
    }
    if (dpi < 75 || dpi > 1200) {
      throw const FormatException(
          'Scanner resolution must be between 75 and 1200 dpi');
    }
    final executable = await _runner.resolveExecutable(const ['scanimage']);
    if (executable == null) {
      throw StateError('SANE scanimage is not installed');
    }
    final workspace = await createArchivePrivateDirectory(
      parent: Directory.systemTemp,
      prefix: 'a7-scan-intake-',
    );
    try {
      final output =
          File(p.join(workspace.path, 'scan-${_timestamp()}.${format.name}'));
      final result = await _runner.run(ArchiveProcessRequest(
        executableCandidates: const ['scanimage'],
        arguments: [
          '--device-name',
          device,
          '--resolution',
          '$dpi',
          '--mode',
          _modeArgument(mode),
          '--format',
          format.name,
          '--output-file',
          output.path,
        ],
        workingDirectoryParent: workspace,
        outputFile: output,
        maxOutputFileBytes: maxScanBytes,
        timeout: const Duration(minutes: 5),
        maxOutputBytes: 64 * 1024,
      ));
      if (result.outputTruncated) {
        throw StateError('Scanner output exceeded the safety limit');
      }
      if (!result.succeeded) {
        throw StateError('Scanner capture failed: ${result.stderr.trim()}');
      }
      final type = await FileSystemEntity.type(output.path, followLinks: false);
      if (type != FileSystemEntityType.file || await output.length() == 0) {
        throw StateError('Scanner did not produce a regular image');
      }
      if (await output.length() > maxScanBytes) {
        throw const FormatException(
            'Scanner output exceeds the 512 MiB safety limit');
      }
      final hash = (await sha256.bind(output.openRead()).single).toString();
      return PreparedContentIntake(
        directory: workspace,
        sourceType: ContentSourceType.scanner,
        sourceRef: 'SANE:$device',
        title: title.trim().isEmpty ? '扫描文书 ${_timestamp()}' : title.trim(),
        proof: {
          'schemaVersion': 'archive7.scanner-intake-proof/1',
          'device': device,
          'dpi': dpi,
          'mode': mode.name,
          'format': format.name,
          'fileName': p.basename(output.path),
          'size': await output.length(),
          'sha256': hash,
          'batch': false,
        },
        metadata: const {
          'source': 'SANE scanner',
          'category': '扫描文书',
        },
      );
    } catch (_) {
      await deleteArchiveDirectoryNoFollow(workspace);
      rethrow;
    }
  }

  Future<PreparedContentIntake> prepareFiles(
    List<File> files, {
    String title = '',
  }) async {
    if (files.isEmpty) throw const FormatException('No scanned files selected');
    if (files.length > 500) {
      throw const FormatException('Too many scanned files');
    }
    final workspace = await createArchivePrivateDirectory(
      parent: Directory.systemTemp,
      prefix: 'a7-scan-files-',
    );
    try {
      final proofFiles = <Map<String, Object?>>[];
      var totalBytes = 0;
      for (var index = 0; index < files.length; index++) {
        final source = files[index];
        final type =
            await FileSystemEntity.type(source.path, followLinks: false);
        if (type != FileSystemEntityType.file) {
          throw const FormatException('Scanned source must be a regular file');
        }
        final extension = p.extension(source.path).toLowerCase();
        if (!const {'.png', '.jpg', '.jpeg', '.tif', '.tiff', '.pdf', '.bmp'}
            .contains(extension)) {
          throw FormatException('Unsupported scanned file format: $extension');
        }
        final size = await source.length();
        totalBytes += size;
        if (size == 0 || totalBytes > maxScanBytes) {
          throw const FormatException(
              'Scanned files are empty or exceed the safety limit');
        }
        final name = _uniqueName(workspace, p.basename(source.path), index);
        final target = File(p.join(workspace.path, name));
        await copyFileStream(source, target);
        final hash = (await sha256.bind(target.openRead()).single).toString();
        proofFiles.add({
          'fileName': name,
          'size': size,
          'sha256': hash,
        });
      }
      return PreparedContentIntake(
        directory: workspace,
        sourceType: ContentSourceType.scanner,
        sourceRef: 'scanned-files:${_timestamp()}',
        title: title.trim().isEmpty ? '扫描文件 ${_timestamp()}' : title.trim(),
        proof: {
          'schemaVersion': 'archive7.scanner-files-proof/1',
          'files': proofFiles,
          'captureDevice': 'external',
        },
        metadata: const {
          'source': 'Scanner file import',
          'category': '扫描文书',
        },
      );
    } catch (_) {
      await deleteArchiveDirectoryNoFollow(workspace);
      rethrow;
    }
  }

  static String _modeArgument(ScanColorMode mode) => switch (mode) {
        ScanColorMode.color => 'Color',
        ScanColorMode.gray => 'Gray',
        ScanColorMode.lineart => 'Lineart',
      };

  static String _uniqueName(Directory directory, String name, int index) {
    final safe = name.replaceAll(RegExp(r'[\x00-\x1f<>:"|?*]'), '_');
    final base = safe.isEmpty || safe == '.' || safe == '..'
        ? 'scan-$index${p.extension(safe)}'
        : safe;
    var candidate = base;
    var suffix = 1;
    while (File(p.join(directory.path, candidate)).existsSync()) {
      candidate =
          '${p.basenameWithoutExtension(base)}-$suffix${p.extension(base)}';
      suffix++;
    }
    return candidate;
  }

  static String _timestamp() =>
      DateTime.now().toUtc().toIso8601String().replaceAll(RegExp(r'[:.]'), '-');
}
