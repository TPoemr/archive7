import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'archive_models.dart';
import 'archive_process_runner.dart';

/// An immutable derivative description. [output] is always a validated file;
/// unsupported inputs produce an outcome with warnings and no derivatives.
class ArchiveTransformResult {
  ArchiveTransformResult({
    required this.role,
    required this.format,
    required this.output,
    required this.tool,
    required this.validationState,
    Map<String, Object?> details = const {},
    List<String> warnings = const [],
  })  : details = Map<String, Object?>.unmodifiable(details),
        warnings = List<String>.unmodifiable(warnings);

  final RepresentationRole role;
  final String format;
  final File output;
  final String tool;
  final String validationState;
  final Map<String, Object?> details;
  final List<String> warnings;
}

class ArchiveTransformOutcome {
  ArchiveTransformOutcome({
    List<ArchiveTransformResult> derivatives = const [],
    List<String> warnings = const [],
    Map<String, Object?> details = const {},
  })  : derivatives = List<ArchiveTransformResult>.unmodifiable(derivatives),
        warnings = List<String>.unmodifiable(warnings),
        details = Map<String, Object?>.unmodifiable(details);

  final List<ArchiveTransformResult> derivatives;
  final List<String> warnings;
  final Map<String, Object?> details;

  bool get hasDerivatives => derivatives.isNotEmpty;
}

class ArchiveTransformException implements Exception {
  const ArchiveTransformException(this.message);

  final String message;

  @override
  String toString() => message;
}

class ArchiveTransformCancelledException extends ArchiveTransformException {
  const ArchiveTransformCancelledException()
      : super('Archive transformation was cancelled.');
}

class ArchiveTransformTimeoutException extends ArchiveTransformException {
  const ArchiveTransformTimeoutException()
      : super('Archive transformation timed out.');
}

class ArchiveToolExecutionException extends ArchiveTransformException {
  const ArchiveToolExecutionException(super.message);
}

class ArchiveOutputValidationException extends ArchiveTransformException {
  const ArchiveOutputValidationException(super.message);
}

/// Generates preservation/access derivatives without modifying the source.
/// Tool paths may be injected; an empty override explicitly disables that
/// tool, while null uses the bundled/system resolver.
class ArchiveTransformService {
  ArchiveTransformService({
    ArchiveProcessRunner? runner,
    String? ghostscript,
    String? libreOffice,
    String? veraPdf,
    this.commandTimeout = const Duration(minutes: 2),
    this.maxDerivativeBytes = 1024 * 1024 * 1024,
  })  : assert(commandTimeout > Duration.zero),
        assert(maxDerivativeBytes > 0),
        _runner = runner ?? BundledArchiveProcessRunner(),
        _ghostscript = ghostscript,
        _libreOffice = libreOffice,
        _veraPdf = veraPdf;

  final ArchiveProcessRunner _runner;
  final String? _ghostscript;
  final String? _libreOffice;
  final String? _veraPdf;
  final Duration commandTimeout;
  final int maxDerivativeBytes;

  static const _ghostscriptNames = ['gs', 'gswin64c.exe', 'gswin32c.exe'];
  static const _libreOfficeNames = ['soffice', 'libreoffice', 'soffice.exe'];
  static const _veraPdfNames = ['verapdf', 'verapdf.exe', 'veraPDF.exe'];
  static const _pdfAccessFilters = {
    'doc': 'pdf:writer_pdf_Export',
    'docx': 'pdf:writer_pdf_Export',
    'xls': 'pdf:calc_pdf_Export',
    'xlsx': 'pdf:calc_pdf_Export',
    'ppt': 'pdf:impress_pdf_Export',
    'pptx': 'pdf:impress_pdf_Export',
  };
  static const _ooxmlExtensions = {
    'doc': 'docx',
    'xls': 'xlsx',
    'ppt': 'pptx',
  };
  static const _ooxmlFilters = {
    'doc': 'docx:Office Open XML Text',
    'xls': 'xlsx:Calc MS Excel 2007 XML',
    'ppt': 'pptx:Impress MS PowerPoint 2007 XML',
  };

  Future<ArchiveTransformOutcome> transform(
    File source,
    Directory workspace, {
    bool Function()? isCancelled,
    Duration? timeout,
  }) async {
    _checkCancelled(isCancelled);
    final canonicalWorkspace = await _prepareWorkspace(workspace, isCancelled);
    final input = await _prepareSource(source, isCancelled);
    final extension = p.extension(input.path).toLowerCase().substring(1);
    final sourceFingerprint = await _fingerprint(input, isCancelled);

    if (extension == 'ofd' || !_supportedExtension(extension)) {
      _checkCancelled(isCancelled);
      final warning = extension == 'ofd'
          ? 'OFD conversion is not supported; no derivative was fabricated. '
              'The main application should alias the original.'
          : 'No safe conversion strategy exists for this format; no derivative '
              'was fabricated. The main application should alias the original.';
      return _outcome(input, extension, const [], [warning], const {});
    }

    if (_isOoxmlExtension(extension)) {
      final inspection = await _inspectOoxml(input, isCancelled);
      if (inspection.refusalReason != null) {
        return _outcome(
            input, extension, const [], [inspection.refusalReason!], const {});
      }
      if (inspection.hasMacros) {
        return _outcome(
          input,
          extension,
          const [],
          const [
            'Macro-containing OOXML conversion was refused; the original must '
                'remain authoritative and no access copy was generated.',
          ],
          const {'macroDetected': true},
        );
      }
    }

    if (extension == 'pdf') {
      return _transformPdf(
          input, canonicalWorkspace, sourceFingerprint, isCancelled, timeout);
    }
    if (_isOoxmlExtension(extension) || _isLegacyOfficeExtension(extension)) {
      return _transformOffice(
        input,
        canonicalWorkspace,
        extension,
        sourceFingerprint,
        isCancelled,
        timeout,
      );
    }
    throw StateError('Unreachable transformation strategy');
  }

  Future<ArchiveTransformOutcome> _transformPdf(
    File input,
    Directory workspace,
    _Fingerprint sourceFingerprint,
    bool Function()? isCancelled,
    Duration? timeout,
  ) async {
    final executable = await _resolveTool(_ghostscript, _ghostscriptNames);
    if (executable == null) {
      return _outcome(input, 'pdf', const [], const [
        'Ghostscript was not found or its executable was unsafe; no PDF/A '
            'derivative was generated.',
      ], const {
        'strategy': 'pdfa-2b'
      });
    }
    final job = await _createJob(workspace);
    try {
      final output =
          File(p.join(job.output.path, '${_safeStem(input)}-pdfa-2b.pdf'));
      final generated = await _convert(
        executable: executable,
        input: input,
        output: output,
        outputDirectory: job.output,
        arguments: [
          '-dSAFER',
          '-dBATCH',
          '-dNOPAUSE',
          '-sDEVICE=pdfwrite',
          '-dCompatibilityLevel=2',
          '-dPDFA=2',
          '-sColorConversionStrategy=RGB',
          '-sOutputFile=${output.path}',
          input.path,
        ],
        workspace: workspace,
        workParent: job.work,
        environment: const {},
        format: 'pdf',
        isCancelled: isCancelled,
        timeout: timeout,
      );

      final warnings = <String>[];
      final details = <String, Object?>{
        'strategy': 'pdfa-2b',
        'executable': executable,
      };
      var validationState = 'generated_unvalidated';
      final validator = await _resolveTool(_veraPdf, _veraPdfNames);
      if (validator == null) {
        warnings.add(
            'veraPDF is unavailable; PDF/A-2b conformance is unvalidated and '
            'this preservation candidate is not certified.');
      } else {
        final validation = await _runProcess(
          executable: validator,
          arguments: ['--format', 'pdfa-2b', generated.file.path],
          workspace: workspace,
          workParent: job.work,
          environment: const {},
          isCancelled: isCancelled,
          timeout: timeout,
        );
        if (!validation.succeeded) {
          throw ArchiveToolExecutionException(
              'veraPDF did not confirm PDF/A-2b conformance: '
              '${_diagnostic(validation)}');
        }
        await _assertStable(generated, workspace, isCancelled);
        validationState = 'validated';
        details['validator'] = 'veraPDF PDF/A-2b';
        details['validatorExitCode'] = validation.exitCode;
      }
      final derivative = await _derivative(
        role: RepresentationRole.preservation,
        format: 'PDF/A-2b',
        generated: generated,
        tool: 'Ghostscript',
        validationState: validationState,
        sourceFingerprint: sourceFingerprint,
        workspace: workspace,
        details: details,
        warnings: warnings,
        isCancelled: isCancelled,
      );
      return await _finish(
        input,
        job,
        sourceFingerprint,
        [generated],
        [derivative],
        workspace,
        isCancelled,
      );
    } catch (_) {
      await _discardJob(job);
      rethrow;
    }
  }

  Future<ArchiveTransformOutcome> _transformOffice(
    File input,
    Directory workspace,
    String extension,
    _Fingerprint sourceFingerprint,
    bool Function()? isCancelled,
    Duration? timeout,
  ) async {
    final executable = await _resolveTool(_libreOffice, _libreOfficeNames);
    if (executable == null) {
      return _outcome(input, extension, const [], const [
        'LibreOffice was not found or its executable was unsafe; no Office '
            'derivative was generated.',
      ], {
        'strategy': extension
      });
    }
    final job = await _createJob(workspace);
    final generated = <_GeneratedFile>[];
    try {
      await _prepareLibreOfficeProfile(job.profile);
      _GeneratedFile? preservation;
      if (_isLegacyOfficeExtension(extension)) {
        preservation = await _convert(
          executable: executable,
          input: input,
          output: File(p.join(job.output.path,
              '${_safeStem(input)}.${_ooxmlExtensions[extension]!}')),
          outputDirectory: job.output,
          arguments: _libreOfficeArguments(
            input,
            job.output,
            job.profile,
            _ooxmlFilters[extension]!,
          ),
          workspace: workspace,
          workParent: job.work,
          environment: _libreOfficeEnvironment(job),
          format: 'ooxml',
          isCancelled: isCancelled,
          timeout: timeout,
        );
        generated.add(preservation);
      }

      final warnings = <String>[];
      _GeneratedFile? access;
      final accessExtension =
          preservation == null ? extension : _ooxmlExtensions[extension]!;
      try {
        final accessInput = preservation?.file ?? input;
        access = await _convert(
          executable: executable,
          input: accessInput,
          output: File(p.join(job.output.path, '${_safeStem(input)}.pdf')),
          outputDirectory: job.output,
          arguments: _libreOfficeArguments(
            accessInput,
            job.output,
            job.profile,
            _pdfAccessFilters[accessExtension]!,
          ),
          workspace: workspace,
          workParent: job.work,
          environment: _libreOfficeEnvironment(job),
          format: 'pdf',
          isCancelled: isCancelled,
          timeout: timeout,
        );
        generated.add(access);
        warnings.add(
            'LibreOffice access copy was not certified for visual or semantic '
            'equivalence.');
      } on ArchiveTransformCancelledException {
        rethrow;
      } on ArchiveTransformTimeoutException {
        rethrow;
      } on ArchiveOutputValidationException {
        rethrow;
      } on ArchiveToolExecutionException catch (error) {
        // A migrated OOXML preservation copy remains useful when only the
        // optional PDF access rendering fails. Partial PDF files are removed
        // by _convert before this warning is returned.
        warnings
            .add('PDF access copy could not be generated: ${error.message}');
      }

      final derivatives = <ArchiveTransformResult>[];
      if (preservation != null) {
        final preservationDetails = <String, Object?>{
          'strategy': 'legacy-office-to-ooxml',
          'sourceFormat': extension,
          'executable': executable,
          'validation': 'No OOXML schema validation was performed.',
        };
        derivatives.add(await _derivative(
          role: RepresentationRole.preservation,
          format: 'OOXML',
          generated: preservation,
          tool: 'LibreOffice',
          validationState: 'generated_unvalidated',
          sourceFingerprint: sourceFingerprint,
          workspace: workspace,
          details: preservationDetails,
          warnings: const [
            'LibreOffice format migration may alter legacy features; the '
                'original remains authoritative.',
          ],
          isCancelled: isCancelled,
        ));
      }
      if (access != null) {
        derivatives.add(await _derivative(
          role: RepresentationRole.access,
          format: 'PDF',
          generated: access,
          tool: 'LibreOffice',
          validationState: 'generated_unvalidated',
          sourceFingerprint: sourceFingerprint,
          workspace: workspace,
          details: {
            'strategy': 'office-to-pdf',
            'executable': executable,
            'validation':
                'No PDF/A or visual-equivalence validation was performed.',
          },
          warnings: warnings,
          isCancelled: isCancelled,
        ));
      }
      return await _finish(
        input,
        job,
        sourceFingerprint,
        generated,
        derivatives,
        workspace,
        isCancelled,
        extraWarnings: access == null ? warnings : const [],
      );
    } catch (_) {
      await _discardJob(job);
      rethrow;
    }
  }

  List<String> _libreOfficeArguments(
    File input,
    Directory outputDirectory,
    Directory profile,
    String filter,
  ) =>
      [
        '-env:UserInstallation=${Uri.directory(profile.path).toString()}',
        '--headless',
        '--nologo',
        '--nodefault',
        '--nolockcheck',
        '--nofirststartwizard',
        '--norestore',
        '--convert-to',
        filter,
        '--outdir',
        outputDirectory.path,
        input.path,
      ];

  Map<String, String> _libreOfficeEnvironment(_TransformJob job) => {
        'HOME': job.profile.path,
        'TMPDIR': job.work.path,
      };

  Future<void> _prepareLibreOfficeProfile(Directory profile) async {
    final user = Directory(p.join(profile.path, 'user'));
    await user.create(recursive: true);
    await File(p.join(user.path, 'registrymodifications.xcu')).writeAsString('''
<?xml version="1.0" encoding="UTF-8"?>
<oor:items xmlns:oor="http://openoffice.org/2001/registry">
  <item oor:path="/org.openoffice.Office.Common/Security/Scripting">
    <prop oor:name="MacroSecurityLevel" oor:op="fuse"><value>3</value></prop>
  </item>
</oor:items>
''');
  }

  Future<_GeneratedFile> _convert({
    required String executable,
    required File input,
    required File output,
    required Directory outputDirectory,
    required List<String> arguments,
    required Directory workspace,
    required Directory workParent,
    required Map<String, String> environment,
    required String format,
    required bool Function()? isCancelled,
    Duration? timeout,
  }) async {
    try {
      final result = await _runProcess(
        executable: executable,
        arguments: arguments,
        workspace: workspace,
        workParent: workParent,
        environment: environment,
        isCancelled: isCancelled,
        timeout: timeout,
      );
      if (!result.succeeded) {
        throw ArchiveToolExecutionException(
            'Conversion exited with code ${result.exitCode}: '
            '${_diagnostic(result)}');
      }
      final fingerprint =
          await _validateOutput(output, workspace, format, isCancelled);
      return _GeneratedFile(output, fingerprint);
    } catch (_) {
      await _deleteConvertedOutput(output, outputDirectory, workspace);
      rethrow;
    }
  }

  Future<void> _deleteConvertedOutput(
    File output,
    Directory outputDirectory,
    Directory workspace,
  ) async {
    try {
      final root = await workspace.resolveSymbolicLinks();
      final parent = await output.parent.resolveSymbolicLinks();
      final expectedParent = await outputDirectory.resolveSymbolicLinks();
      // If a tool replaced the output directory with a link, deleting through
      // that link could remove an unrelated file outside the workspace.
      if (!p.isWithin(root, parent) || parent != expectedParent) return;
      await _deleteEntity(output);
    } on FileSystemException {
      // The enclosing job cleanup removes the private output tree without
      // following links and reports any cleanup failure.
    }
  }

  Future<ArchiveProcessResult> _runProcess({
    required String executable,
    required List<String> arguments,
    required Directory workspace,
    required Directory workParent,
    required Map<String, String> environment,
    required bool Function()? isCancelled,
    Duration? timeout,
  }) async {
    _checkCancelled(isCancelled);
    try {
      final result = await _runner.run(ArchiveProcessRequest(
        executableCandidates: [executable],
        arguments: arguments,
        workingDirectoryParent: workParent,
        environment: environment,
        timeout: timeout ?? commandTimeout,
        isCancelled: isCancelled,
      ));
      if (result.cancelled) throw const ArchiveTransformCancelledException();
      if (result.timedOut) throw const ArchiveTransformTimeoutException();
      return result;
    } on ArchiveProcessException catch (error) {
      throw ArchiveToolExecutionException(error.message);
    }
  }

  Future<ArchiveTransformResult> _derivative({
    required RepresentationRole role,
    required String format,
    required _GeneratedFile generated,
    required String tool,
    required String validationState,
    required _Fingerprint sourceFingerprint,
    required Directory workspace,
    required Map<String, Object?> details,
    required List<String> warnings,
    required bool Function()? isCancelled,
  }) async {
    await _assertStable(generated, workspace, isCancelled);
    return ArchiveTransformResult(
      role: role,
      format: format,
      output: generated.file,
      tool: tool,
      validationState: validationState,
      details: {
        ...details,
        'sourceSha256': sourceFingerprint.sha256,
        'sourceSizeBytes': sourceFingerprint.size,
        'sha256': generated.fingerprint.sha256,
        'sizeBytes': generated.fingerprint.size,
        'hashStable': true,
      },
      warnings: warnings,
    );
  }

  Future<ArchiveTransformOutcome> _finish(
    File input,
    _TransformJob job,
    _Fingerprint sourceFingerprint,
    List<_GeneratedFile> generated,
    List<ArchiveTransformResult> derivatives,
    Directory workspace,
    bool Function()? isCancelled, {
    List<String> extraWarnings = const [],
  }) async {
    _checkCancelled(isCancelled);
    final finalSource = await _fingerprint(input, isCancelled);
    if (finalSource != sourceFingerprint) {
      throw const ArchiveOutputValidationException(
          'Source size or SHA-256 changed during transformation.');
    }
    for (final output in generated) {
      await _assertStable(output, workspace, isCancelled);
    }
    if (derivatives.isEmpty) {
      await _discardJob(job);
    } else {
      await _deleteEntity(job.work);
      await _deleteEntity(job.profile);
    }
    final warnings = <String>[
      ...extraWarnings,
      for (final derivative in derivatives) ...derivative.warnings,
    ];
    return _outcome(input, p.extension(input.path).substring(1), derivatives,
        warnings, const {'sourceUnchanged': true});
  }

  ArchiveTransformOutcome _outcome(
    File input,
    String format,
    List<ArchiveTransformResult> derivatives,
    List<String> warnings,
    Map<String, Object?> details,
  ) =>
      ArchiveTransformOutcome(
        derivatives: derivatives,
        warnings: warnings,
        details: {'source': input.path, 'format': format, ...details},
      );

  Future<String?> _resolveTool(String? override, List<String> names) async {
    final candidates = override == null
        ? names
        : override.isEmpty
            ? const <String>[]
            : [override];
    if (candidates.isEmpty) return null;
    return _runner.resolveExecutable(candidates);
  }

  Future<Directory> _prepareWorkspace(
    Directory workspace,
    bool Function()? isCancelled,
  ) async {
    _checkCancelled(isCancelled);
    if (!await workspace.exists()) {
      await workspace.create(recursive: true);
    }
    if (FileSystemEntity.typeSync(workspace.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      throw const ArchiveOutputValidationException(
          'Workspace must be a regular, non-link directory.');
    }
    return Directory(await workspace.resolveSymbolicLinks());
  }

  Future<File> _prepareSource(File source, bool Function()? isCancelled) async {
    _checkCancelled(isCancelled);
    if (FileSystemEntity.typeSync(source.path, followLinks: false) !=
        FileSystemEntityType.file) {
      throw const ArchiveOutputValidationException(
          'Source must be a regular, non-link file.');
    }
    return File(await source.resolveSymbolicLinks());
  }

  Future<_Fingerprint> _validateOutput(
    File output,
    Directory workspace,
    String format,
    bool Function()? isCancelled,
  ) async {
    _checkCancelled(isCancelled);
    if (FileSystemEntity.typeSync(output.path, followLinks: false) !=
        FileSystemEntityType.file) {
      throw const ArchiveOutputValidationException(
          'Tool output is missing, a link, or not a regular file.');
    }
    final root = await workspace.resolveSymbolicLinks();
    final resolved = await output.resolveSymbolicLinks();
    if (!p.isWithin(root, resolved)) {
      throw const ArchiveOutputValidationException(
          'Tool output resolves outside the provided workspace.');
    }
    final fingerprint = await _fingerprint(output, isCancelled);
    if (fingerprint.size == 0) {
      throw const ArchiveOutputValidationException('Tool output is empty.');
    }
    if (fingerprint.size > maxDerivativeBytes) {
      throw const ArchiveOutputValidationException(
          'Tool output exceeds the configured derivative size limit.');
    }
    if (format == 'pdf') {
      final handle = await output.open();
      try {
        final header = await handle.read(5);
        if (utf8.decode(header, allowMalformed: true) != '%PDF-') {
          throw const ArchiveOutputValidationException(
              'Tool output does not have a PDF header.');
        }
      } finally {
        await handle.close();
      }
    } else if (format == 'ooxml') {
      final inspection = await _inspectOoxml(output, isCancelled);
      if (inspection.refusalReason != null) {
        throw ArchiveOutputValidationException(inspection.refusalReason!);
      }
      if (inspection.hasMacros) {
        throw const ArchiveOutputValidationException(
            'Converted OOXML output unexpectedly contains macros.');
      }
    }
    final afterValidation = await _fingerprint(output, isCancelled);
    if (afterValidation != fingerprint) {
      throw const ArchiveOutputValidationException(
          'Tool output size or SHA-256 changed during validation.');
    }
    return afterValidation;
  }

  Future<_Fingerprint> _assertStable(
    _GeneratedFile generated,
    Directory workspace,
    bool Function()? isCancelled,
  ) async {
    final current = await _validateOutput(
        generated.file, workspace, _formatOf(generated.file.path), isCancelled);
    if (current != generated.fingerprint) {
      throw const ArchiveOutputValidationException(
          'Derivative size or SHA-256 changed after generation.');
    }
    return current;
  }

  String _formatOf(String path) {
    final extension = p.extension(path).toLowerCase();
    if (extension == '.pdf') return 'pdf';
    if (const ['.docx', '.xlsx', '.pptx'].contains(extension)) return 'ooxml';
    throw ArchiveOutputValidationException('Unsupported output format: $path');
  }

  Future<_Fingerprint> _fingerprint(
    File file,
    bool Function()? isCancelled,
  ) async {
    final before = await file.stat();
    final collector = _DigestCollector();
    final input = sha256.startChunkedConversion(collector);
    var bytes = 0;
    await for (final chunk in file.openRead()) {
      _checkCancelled(isCancelled);
      input.add(chunk);
      bytes += chunk.length;
    }
    input.close();
    final after = await file.stat();
    if (bytes != before.size || bytes != after.size) {
      throw ArchiveOutputValidationException(
          'File size changed while hashing: ${file.path}');
    }
    return _Fingerprint(bytes, collector.value!.toString());
  }

  Future<_TransformJob> _createJob(Directory workspace) async {
    final directory = await createArchivePrivateDirectory(
      parent: workspace,
      prefix: '.archive7-transform-',
    );
    try {
      final output = Directory(p.join(directory.path, 'output'));
      final work = Directory(p.join(directory.path, 'work'));
      final profile = Directory(p.join(directory.path, 'profile'));
      await output.create();
      await work.create();
      await profile.create();
      return _TransformJob(directory, output, work, profile);
    } catch (_) {
      await _deleteEntity(directory);
      rethrow;
    }
  }

  Future<void> _discardJob(_TransformJob job) async {
    try {
      await deleteArchiveDirectoryNoFollow(job.directory);
    } on FileSystemException catch (error) {
      throw ArchiveTransformException(
          'Temporary transformation output could not be cleaned: $error');
    }
  }

  Future<void> _deleteEntity(FileSystemEntity entity) async {
    final type = FileSystemEntity.typeSync(entity.path, followLinks: false);
    switch (type) {
      case FileSystemEntityType.file:
        await File(entity.path).delete();
      case FileSystemEntityType.directory:
        await deleteArchiveDirectoryNoFollow(Directory(entity.path));
      case FileSystemEntityType.link:
        await Link(entity.path).delete();
      case FileSystemEntityType.notFound:
        break;
      case FileSystemEntityType.pipe:
      case FileSystemEntityType.unixDomainSock:
        break;
    }
  }

  String _safeStem(File input) {
    var stem = p
        .basenameWithoutExtension(input.path)
        .replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_')
        .replaceAll(RegExp(r'\.{2,}'), '.');
    if (stem.isEmpty || stem == '.') stem = 'derivative';
    if (stem.length > 80) stem = stem.substring(0, 80);
    return stem;
  }

  String _diagnostic(ArchiveProcessResult result) {
    final text = result.stderr.trim().isNotEmpty
        ? result.stderr.trim()
        : result.stdout.trim();
    if (text.isEmpty) {
      if (result.timedOut) return 'process timed out';
      if (result.cancelled) return 'process cancelled';
      if (result.outputTruncated) return 'process output limit exceeded';
      return 'no diagnostic output';
    }
    return text.length <= 500 ? text : '${text.substring(0, 500)}…';
  }

  bool _supportedExtension(String extension) =>
      extension == 'pdf' ||
      _isOoxmlExtension(extension) ||
      _isLegacyOfficeExtension(extension);

  bool _isOoxmlExtension(String extension) => const [
        'docx',
        'xlsx',
        'pptx',
        'docm',
        'xlsm',
        'pptm'
      ].contains(extension);

  bool _isLegacyOfficeExtension(String extension) =>
      const ['doc', 'xls', 'ppt'].contains(extension);

  void _checkCancelled(bool Function()? isCancelled) {
    if (isCancelled?.call() ?? false) {
      throw const ArchiveTransformCancelledException();
    }
  }
}

class _Fingerprint {
  const _Fingerprint(this.size, this.sha256);

  final int size;
  final String sha256;

  @override
  bool operator ==(Object other) =>
      other is _Fingerprint && other.size == size && other.sha256 == sha256;

  @override
  int get hashCode => Object.hash(size, sha256);
}

class _GeneratedFile {
  const _GeneratedFile(this.file, this.fingerprint);

  final File file;
  final _Fingerprint fingerprint;
}

class _TransformJob {
  const _TransformJob(this.directory, this.output, this.work, this.profile);

  final Directory directory;
  final Directory output;
  final Directory work;
  final Directory profile;
}

class _OoxmlInspection {
  const _OoxmlInspection({required this.hasMacros, this.refusalReason});

  final bool hasMacros;
  final String? refusalReason;
}

class _ZipEntry {
  const _ZipEntry({
    required this.name,
    required this.flags,
    required this.method,
    required this.compressedSize,
    required this.uncompressedSize,
    required this.localOffset,
  });

  final String name;
  final int flags;
  final int method;
  final int compressedSize;
  final int uncompressedSize;
  final int localOffset;
}

/// Inspects ZIP metadata and [Content_Types].xml without extracting files or
/// adding an archive dependency. ZIP64 and encrypted packages are refused
/// because their macro content cannot be established safely here.
Future<_OoxmlInspection> _inspectOoxml(
  File file,
  bool Function()? isCancelled,
) async {
  final handle = await file.open();
  try {
    final length = await handle.length();
    if (length < 22 || length > 0xffffffff) {
      return const _OoxmlInspection(
          hasMacros: false,
          refusalReason:
              'OOXML package is malformed or uses unsupported ZIP64; '
              'conversion was refused.');
    }
    final tailLength = length < 65557 ? length : 65557;
    await handle.setPosition(length - tailLength);
    final tail = await handle.read(tailLength);
    final end = ByteData.sublistView(Uint8List.fromList(tail));
    var eocd = -1;
    for (var offset = tail.length - 22; offset >= 0; offset--) {
      if (end.getUint32(offset, Endian.little) == 0x06054b50 &&
          offset + 22 + end.getUint16(offset + 20, Endian.little) ==
              tail.length) {
        eocd = offset;
        break;
      }
    }
    if (eocd < 0 ||
        end.getUint16(eocd + 4, Endian.little) != 0 ||
        end.getUint16(eocd + 6, Endian.little) != 0 ||
        end.getUint16(eocd + 8, Endian.little) !=
            end.getUint16(eocd + 10, Endian.little)) {
      return const _OoxmlInspection(
          hasMacros: false,
          refusalReason: 'OOXML ZIP directory is invalid or multi-disk; '
              'conversion was refused.');
    }
    final entries = end.getUint16(eocd + 10, Endian.little);
    final centralSize = end.getUint32(eocd + 12, Endian.little);
    final centralOffset = end.getUint32(eocd + 16, Endian.little);
    final centralEnd = centralOffset + centralSize;
    if (entries == 0 ||
        entries > 100000 ||
        centralSize > 64 * 1024 * 1024 ||
        centralOffset == 0xffffffff ||
        centralSize == 0xffffffff ||
        centralEnd > length - tail.length + eocd) {
      return const _OoxmlInspection(
          hasMacros: false,
          refusalReason: 'OOXML ZIP directory is unsupported or malformed; '
              'conversion was refused.');
    }

    await handle.setPosition(centralOffset);
    _ZipEntry? contentTypes;
    var hasMacros = false;
    var consumed = 0;
    for (var index = 0; index < entries; index++) {
      if (index % 128 == 0) _checkCancelled(isCancelled);
      final header = await _readExact(handle, 46);
      final data = ByteData.sublistView(Uint8List.fromList(header));
      if (data.getUint32(0, Endian.little) != 0x02014b50) {
        return const _OoxmlInspection(
            hasMacros: false,
            refusalReason: 'OOXML central directory is malformed; conversion '
                'was refused.');
      }
      final flags = data.getUint16(8, Endian.little);
      final method = data.getUint16(10, Endian.little);
      final compressedSize = data.getUint32(20, Endian.little);
      final uncompressedSize = data.getUint32(24, Endian.little);
      final nameLength = data.getUint16(28, Endian.little);
      final extraLength = data.getUint16(30, Endian.little);
      final commentLength = data.getUint16(32, Endian.little);
      final localOffset = data.getUint32(42, Endian.little);
      final recordLength = 46 + nameLength + extraLength + commentLength;
      if (consumed + recordLength > centralSize ||
          compressedSize == 0xffffffff ||
          uncompressedSize == 0xffffffff ||
          localOffset == 0xffffffff) {
        return const _OoxmlInspection(
            hasMacros: false,
            refusalReason: 'OOXML package uses unsupported ZIP64 or has an '
                'invalid directory; conversion was refused.');
      }
      final nameBytes = await _readExact(handle, nameLength);
      await _skip(handle, extraLength + commentLength);
      consumed += recordLength;
      final name = utf8
          .decode(nameBytes, allowMalformed: true)
          .toLowerCase()
          .replaceAll('\\', '/');
      if ((flags & 1) != 0) {
        return const _OoxmlInspection(
            hasMacros: false,
            refusalReason: 'Encrypted OOXML cannot be checked for macros; '
                'conversion was refused.');
      }
      if (name.endsWith('vbaproject.bin') ||
          name.contains('macrosheet') ||
          name.contains('macrosheets')) {
        hasMacros = true;
      }
      if (name == '[content_types].xml') {
        contentTypes = _ZipEntry(
          name: name,
          flags: flags,
          method: method,
          compressedSize: compressedSize,
          uncompressedSize: uncompressedSize,
          localOffset: localOffset,
        );
      }
    }
    if (consumed != centralSize) {
      return const _OoxmlInspection(
          hasMacros: false,
          refusalReason: 'OOXML central directory size is inconsistent; '
              'conversion was refused.');
    }
    if (contentTypes != null) {
      try {
        final xml = await _readZipEntry(handle, contentTypes, centralOffset);
        final lower = utf8.decode(xml, allowMalformed: true).toLowerCase();
        if (lower.contains('macroenabled') ||
            lower.contains('vbaproject') ||
            lower.contains('macrosheet')) {
          hasMacros = true;
        }
      } on FormatException catch (error) {
        return _OoxmlInspection(
          hasMacros: hasMacros,
          refusalReason: 'OOXML content types could not be inspected; '
              'conversion was refused: $error',
        );
      }
    }
    return _OoxmlInspection(hasMacros: hasMacros);
  } finally {
    await handle.close();
  }
}

Future<List<int>> _readZipEntry(
  RandomAccessFile handle,
  _ZipEntry entry,
  int centralOffset,
) async {
  if (entry.uncompressedSize > 1024 * 1024 ||
      entry.compressedSize > 2 * 1024 * 1024) {
    throw const FormatException('content types entry is too large');
  }
  if (entry.localOffset + 30 > centralOffset) {
    throw const FormatException('invalid local entry offset');
  }
  await handle.setPosition(entry.localOffset);
  final header = await _readExact(handle, 30);
  final data = ByteData.sublistView(Uint8List.fromList(header));
  if (data.getUint32(0, Endian.little) != 0x04034b50 ||
      data.getUint16(8, Endian.little) != entry.method ||
      (data.getUint16(6, Endian.little) & 1) != 0) {
    throw const FormatException('invalid local content types header');
  }
  final nameLength = data.getUint16(26, Endian.little);
  final extraLength = data.getUint16(28, Endian.little);
  final start = entry.localOffset + 30 + nameLength + extraLength;
  if (start + entry.compressedSize > centralOffset) {
    throw const FormatException('content types data exceeds local entry area');
  }
  await handle.setPosition(start);
  final compressed = await _readExact(handle, entry.compressedSize);
  if (entry.method == 0) {
    if (entry.compressedSize != entry.uncompressedSize) {
      throw const FormatException('stored content types size mismatch');
    }
    return compressed;
  }
  if (entry.method != 8) {
    throw const FormatException('unsupported content types compression');
  }
  final sink = _BoundedByteSink(entry.uncompressedSize);
  ZLibDecoder(raw: true).startChunkedConversion(sink)
    ..add(compressed)
    ..close();
  return sink.takeBytes();
}

Future<List<int>> _readExact(RandomAccessFile handle, int length) async {
  if (length < 0 || length > 64 * 1024 * 1024) {
    throw const FormatException('ZIP field exceeds safety limit');
  }
  final bytes = await handle.read(length);
  if (bytes.length != length) throw const FormatException('truncated ZIP data');
  return bytes;
}

Future<void> _skip(RandomAccessFile handle, int length) async {
  if (length < 0 || length > 64 * 1024 * 1024) {
    throw const FormatException('ZIP field exceeds safety limit');
  }
  await handle.setPosition(await handle.position() + length);
}

class _BoundedByteSink implements Sink<List<int>> {
  _BoundedByteSink(this.limit);

  final int limit;
  final BytesBuilder _bytes = BytesBuilder(copy: false);

  List<int> takeBytes() => _bytes.takeBytes();

  @override
  void add(List<int> data) {
    if (_bytes.length + data.length > limit) {
      throw const FormatException(
          'decompressed content types exceed safety limit');
    }
    _bytes.add(data);
  }

  @override
  void close() {}
}

class _DigestCollector implements Sink<Digest> {
  Digest? value;

  @override
  void add(Digest data) => value = data;

  @override
  void close() {}
}

void _checkCancelled(bool Function()? isCancelled) {
  if (isCancelled?.call() ?? false) {
    throw const ArchiveTransformCancelledException();
  }
}
