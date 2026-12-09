import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import 'archive_process_runner.dart';

class FormalSchemaValidationResult {
  const FormalSchemaValidationResult({
    required this.available,
    required this.valid,
    required this.errors,
    required this.warnings,
    required this.versions,
  });

  final bool available;
  final bool valid;
  final List<String> errors;
  final List<String> warnings;
  final Map<String, String> versions;
}

class ArchiveFormalSchemaValidator {
  ArchiveFormalSchemaValidator({
    ArchiveProcessRunner? runner,
    Future<List<int>> Function(String asset)? assetLoader,
  })  : _runner = runner ?? BundledArchiveProcessRunner(),
        _assetLoader = assetLoader ?? _loadAsset;

  final ArchiveProcessRunner _runner;
  final Future<List<int>> Function(String) _assetLoader;

  static const _schemas = <String, String>{
    'ead': 'ead-2002.xsd',
    'mets': 'mets-1.12.1.xsd',
    'premis': 'premis-v2.0.xsd',
  };

  Future<FormalSchemaValidationResult> validate(Directory bundle) async {
    final executable = await _runner.resolveExecutable(const ['xmllint']);
    if (executable == null) {
      return const FormalSchemaValidationResult(
        available: false,
        valid: false,
        errors: [],
        warnings: ['xmllint is unavailable; XSD validation was not performed'],
        versions: {},
      );
    }
    final workspace = await createArchivePrivateDirectory(
      parent: Directory.systemTemp,
      prefix: 'a7-xsd-validation-',
    );
    try {
      for (final name in ['xml.xsd', 'xlink.xsd', ..._schemas.values]) {
        final bytes = await _assetLoader('assets/schemas/$name');
        final file = File(p.join(workspace.path, name));
        await file.writeAsBytes(bytes, flush: true);
      }
      final errors = <String>[];
      final documents = <String, String>{
        'ead': 'data/metadata/ead.xml',
        'mets': 'data/metadata/mets.xml',
        'premis': 'data/metadata/premis.xml',
      };
      for (final entry in documents.entries) {
        final xml = File(p.join(bundle.path, entry.value));
        if (!await xml.exists()) {
          errors.add('${entry.key.toUpperCase()} XML is missing');
          continue;
        }
        final result = await _runner.run(ArchiveProcessRequest(
          executableCandidates: const ['xmllint'],
          arguments: [
            '--nonet',
            '--noout',
            '--schema',
            p.join(workspace.path, _schemas[entry.key]!),
            xml.absolute.path,
          ],
          workingDirectoryParent: workspace,
          timeout: const Duration(seconds: 30),
          maxOutputBytes: 128 * 1024,
        ));
        if (!result.succeeded) {
          final diagnostic = result.stderr.trim().isEmpty
              ? result.stdout.trim()
              : result.stderr.trim();
          errors.add(
              '${entry.key.toUpperCase()} XSD validation failed: $diagnostic');
        }
      }
      return FormalSchemaValidationResult(
        available: true,
        valid: errors.isEmpty,
        errors: List.unmodifiable(errors),
        warnings: const [],
        versions: const {
          'EAD': '2002-20210412',
          'METS': '1.12.1',
          'PREMIS': '2.0',
          'BagIt': '0.97',
        },
      );
    } finally {
      await deleteArchiveDirectoryNoFollow(workspace);
    }
  }

  static Future<List<int>> _loadAsset(String asset) async {
    final data = await rootBundle.load(asset);
    return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
  }
}
