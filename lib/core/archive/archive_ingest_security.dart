import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'archive_format_registry.dart';
import 'archive_models.dart';

/// Per-file ingest assessment. A clean AV result is not a general safety
/// guarantee; `notScanned` and `failed` must never be presented as clean.
class ArchiveFileSecurity {
  ArchiveFileSecurity({
    required this.file,
    required this.identification,
    required List<String> findings,
    required this.securityState,
    required this.avScanned,
    this.infected = false,
    bool? blocked,
    List<String> threatNames = const [],
  })  : blocked = infected || (blocked ?? false),
        findings = List<String>.unmodifiable(findings),
        threatNames = List<String>.unmodifiable(threatNames);

  final File file;
  final ArchiveFormatIdentification identification;
  final List<String> findings;
  final ArchiveSecurityState securityState;
  final bool avScanned;
  final bool infected;
  final bool blocked;
  final List<String> threatNames;

  ArchiveRiskLevel get risk => identification.risk;

  bool get requiresReview =>
      risk == ArchiveRiskLevel.high ||
      risk == ArchiveRiskLevel.unknown ||
      identification.encrypted ||
      identification.macros ||
      !avScanned;
}

/// Aggregate result for one call to [ArchiveIngestScanner.scanFiles].
class ArchiveSecurityScan {
  ArchiveSecurityScan({
    required List<ArchiveFileSecurity> files,
    required this.avAvailable,
    required this.avScanned,
    required List<String> warnings,
  })  : files = List<ArchiveFileSecurity>.unmodifiable(files),
        warnings = List<String>.unmodifiable(warnings);

  final List<ArchiveFileSecurity> files;
  final bool avAvailable;
  final bool avScanned;
  final List<String> warnings;

  bool get infected => files.any((file) => file.infected);
  bool get blocked => files.any((file) => file.blocked);
}

/// Performs bounded identification and ClamAV scanning without extracting any
/// archive. Process invocations use argument arrays and have a wall-time limit.
class ArchiveIngestScanner {
  ArchiveIngestScanner({
    ArchiveFormatRegistry? formatRegistry,
    ArchiveProcessRunner? processRunner,
    ArchiveExecutableResolver? executableResolver,
    this.clamscanExecutable = 'clamscan',
    this.timeout = const Duration(seconds: 30),
    this.maxBatchFiles = 128,
  })  : _processRunner = processRunner ?? runArchiveProcess,
        _executableResolver = executableResolver ?? resolveArchiveExecutable,
        _formatRegistry = formatRegistry ??
            ArchiveFormatRegistry(
              processRunner: processRunner,
              executableResolver: executableResolver,
            ) {
    if (timeout <= Duration.zero) {
      throw ArgumentError.value(timeout, 'timeout');
    }
    if (maxBatchFiles < 1 || maxBatchFiles > 1024) {
      throw ArgumentError.value(maxBatchFiles, 'maxBatchFiles');
    }
  }

  final ArchiveProcessRunner _processRunner;
  final ArchiveExecutableResolver _executableResolver;
  final ArchiveFormatRegistry _formatRegistry;
  final String clamscanExecutable;
  final Duration timeout;
  final int maxBatchFiles;

  Future<ArchiveSecurityScan> scanFiles(List<File> files) async {
    final input = List<File>.of(files);
    final assessments = <ArchiveFileSecurity>[];
    for (final file in input) {
      final identification = await _formatRegistry.identify(file);
      assessments.add(ArchiveFileSecurity(
        file: file,
        identification: identification,
        findings: identification.findings,
        securityState: ArchiveSecurityState.notScanned,
        avScanned: false,
      ));
    }
    if (assessments.isEmpty) {
      return ArchiveSecurityScan(
        files: assessments,
        avAvailable: false,
        avScanned: false,
        warnings: const [],
      );
    }

    String? executable;
    try {
      executable = await _executableResolver(clamscanExecutable);
    } on Exception catch (error) {
      return _unavailable(assessments, 'resolver failed: $error');
    }
    if (executable == null || executable.isEmpty) {
      return _unavailable(assessments, 'executable is unavailable');
    }

    final warnings = <String>[];
    final threats = List<MapEntry<int, List<String>>>.filled(
      assessments.length,
      const MapEntry(0, <String>[]),
    );
    var scannedBatchCount = 0;
    var failedBatchCount = 0;
    final indeterminateBatch = <int>[];

    for (var start = 0; start < assessments.length; start += maxBatchFiles) {
      final end = start + maxBatchFiles < assessments.length
          ? start + maxBatchFiles
          : assessments.length;
      final batch = assessments.sublist(start, end);
      final paths =
          batch.map((assessment) => assessment.file.absolute.path).toList();
      try {
        final result = await _processRunner(
          executable,
          ['--no-summary', '--infected', ...paths],
          timeout: timeout,
        );
        final parsed = _parseFound(result.stdout, paths);
        for (var index = 0; index < batch.length; index++) {
          threats[start + index] = MapEntry(
            0,
            parsed.threats[paths[index]] ?? const <String>[],
          );
        }
        final exitCode = result.exitCode;
        if (parsed.unmapped) {
          failedBatchCount++;
          indeterminateBatch.add(start);
          warnings.add(
            'ClamAV not scanned: FOUND output could not be mapped to input '
            'files; blocking the affected batch',
          );
          continue;
        }
        if (exitCode != 0 && exitCode != 1) {
          failedBatchCount++;
          final detail = result.stderr.trim().isEmpty
              ? 'exit code $exitCode'
              : 'exit code $exitCode: ${result.stderr.trim()}';
          warnings.add('ClamAV not scanned: batch failed ($detail)');
          continue;
        }
        if (exitCode == 1 &&
            parsed.threats.values.every((names) => names.isEmpty)) {
          failedBatchCount++;
          indeterminateBatch.add(start);
          warnings.add(
            'ClamAV not scanned: reported infection without FOUND output; '
            'blocking the affected batch',
          );
          continue;
        }
        if (exitCode == 0 &&
            parsed.threats.values.any((names) => names.isNotEmpty)) {
          warnings.add(
              'ClamAV returned FOUND output with exit code 0; treating as infected');
        }
        scannedBatchCount++;
        for (var index = 0; index < batch.length; index++) {
          threats[start + index] = MapEntry(
            1,
            parsed.threats[paths[index]] ?? const <String>[],
          );
        }
      } on ArchiveProcessException catch (error) {
        failedBatchCount++;
        warnings.add(
          'ClamAV not scanned: ${error.timedOut ? 'timed out' : 'process failed'} '
          '(${error.message})',
        );
      } on ProcessException catch (error) {
        failedBatchCount++;
        warnings.add('ClamAV not scanned: process failed (${error.message})');
      } on TimeoutException {
        failedBatchCount++;
        warnings.add(
            'ClamAV not scanned: timed out after ${timeout.inMilliseconds} ms');
      }
    }

    final allScanned = scannedBatchCount > 0 && failedBatchCount == 0;
    final results = <ArchiveFileSecurity>[];
    for (var index = 0; index < assessments.length; index++) {
      final assessment = assessments[index];
      final names = threats[index].value;
      final infected = names.isNotEmpty;
      final fileScanned = threats[index].key == 1;
      final blockedIndeterminate = indeterminateBatch.any(
        (start) => index >= start && index < start + maxBatchFiles,
      );
      final state = infected
          ? ArchiveSecurityState.infected
          : fileScanned
              ? ArchiveSecurityState.clean
              : failedBatchCount > 0
                  ? ArchiveSecurityState.failed
                  : ArchiveSecurityState.notScanned;
      final findings = <String>[
        ...assessment.findings,
        if (infected) 'clamav_infected: ${names.join(', ')}',
        if (blockedIndeterminate)
          'av_result_indeterminate: ClamAV reported infection but the affected '
              'file could not be mapped; blocked pending rescanning',
        if (!fileScanned)
          'av_not_scanned: no clean ClamAV result is available for this file',
      ];
      results.add(ArchiveFileSecurity(
        file: assessment.file,
        identification: assessment.identification,
        findings: findings,
        securityState: state,
        avScanned: fileScanned,
        infected: infected,
        blocked: blockedIndeterminate,
        threatNames: names,
      ));
    }
    return ArchiveSecurityScan(
      files: results,
      avAvailable: true,
      avScanned: allScanned,
      warnings: List<String>.unmodifiable(warnings),
    );
  }

  ArchiveSecurityScan _unavailable(
    List<ArchiveFileSecurity> assessments,
    String reason,
  ) {
    final results = assessments.map((assessment) {
      return ArchiveFileSecurity(
        file: assessment.file,
        identification: assessment.identification,
        findings: [
          ...assessment.findings,
          'av_not_scanned: ClamAV $reason',
        ],
        securityState: ArchiveSecurityState.notScanned,
        avScanned: false,
      );
    }).toList();
    return ArchiveSecurityScan(
      files: results,
      avAvailable: false,
      avScanned: false,
      warnings: ['ClamAV not scanned: $reason; this is not a clean result'],
    );
  }

  _FoundParse _parseFound(String output, List<String> paths) {
    final parsed = <String, List<String>>{
      for (final path in paths) path: <String>[]
    };
    var unmapped = false;
    final lines = const LineSplitter().convert(output);
    for (final line in lines) {
      if (!line.endsWith(' FOUND')) continue;
      var matched = false;
      for (final path in paths) {
        final prefix = '$path: ';
        if (!line.startsWith(prefix)) continue;
        final threat =
            line.substring(prefix.length, line.length - ' FOUND'.length).trim();
        if (threat.isNotEmpty && !parsed[path]!.contains(threat)) {
          parsed[path]!.add(threat);
        }
        matched = true;
        break;
      }
      unmapped = unmapped || !matched;
    }
    return _FoundParse(parsed, unmapped: unmapped);
  }
}

class _FoundParse {
  const _FoundParse(this.threats, {required this.unmapped});

  final Map<String, List<String>> threats;
  final bool unmapped;
}
