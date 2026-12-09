import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../search/bundled_tool_resolver.dart';
import 'archive_database.dart';
import 'archive_models.dart';
import 'archive_process_runner.dart';
import 'archive_support.dart';

/// A validated watermarked derivative. The hash always describes [output].
class ArchiveDipWatermarkResult {
  const ArchiveDipWatermarkResult({
    required this.output,
    required this.sha256,
    required this.sizeBytes,
  });

  final File output;
  final String sha256;
  final int sizeBytes;

  File get file => output;
  String get hash => sha256;
}

class ArchiveDipException implements Exception {
  const ArchiveDipException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// DIP access decisions and watermark production. Expiry is evaluated at the
/// point of access; callers must not treat a previously approved request as a
/// permanent grant.
class ArchiveDipService {
  ArchiveDipService({
    required ArchiveDatabase database,
    required Directory root,
    ArchiveProcessRunner? runner,
  })  : _database = database,
        _root = root,
        _runner = runner ?? BundledArchiveProcessRunner();

  final ArchiveDatabase _database;
  final Directory _root;
  final ArchiveProcessRunner _runner;

  static const _ghostscriptNames = ['gs', 'gswin64c.exe', 'gswin32c.exe'];
  static const _ffmpegNames = ['ffmpeg', 'ffmpeg.exe'];
  static const _libreOfficeNames = ['soffice', 'libreoffice', 'soffice.exe'];
  static const _officeExtensions = {
    'doc': 'pdf:writer_pdf_Export',
    'docx': 'pdf:writer_pdf_Export',
    'xls': 'pdf:calc_pdf_Export',
    'xlsx': 'pdf:calc_pdf_Export',
    'ppt': 'pdf:impress_pdf_Export',
    'pptx': 'pdf:impress_pdf_Export',
  };
  static const _imageExtensions = {
    'jpg',
    'jpeg',
    'png',
    'gif',
    'webp',
    'bmp',
    'tif',
    'tiff',
  };
  static const _textExtensions = {
    'txt',
    'text',
    'md',
    'csv',
    'tsv',
    'log',
    'json',
    'xml',
    'yaml',
    'yml',
    'html',
    'htm',
    'css',
    'ini',
    'properties',
  };

  Future<DipAccessRequest> requestAccess(
    String unitId,
    String requestedBy,
    String reason, {
    String? watermark,
    DateTime? expiresAt,
  }) async {
    final requester = _requiredActor(requestedBy, 'Requester');
    final normalizedReason = _requiredText(reason, 'Reason', maxLength: 4096);
    final normalizedWatermark =
        _optionalText(watermark, 'Watermark', maxLength: 256);
    if (expiresAt != null && !expiresAt.isAfter(DateTime.now().toUtc())) {
      throw ArgumentError.value(
          expiresAt, 'expiresAt', 'Access expiry must be in the future');
    }
    final unit = _database.unitById(unitId);
    if (unit.disposedAt != null) {
      throw StateError('Disposed archival units cannot request DIP access');
    }
    final request = DipAccessRequest(
      id: newArchiveId('dip-access'),
      unitId: unit.id,
      requestedBy: requester,
      reason: normalizedReason,
      status: DipAccessStatus.requested,
      createdAt: DateTime.now().toUtc(),
      watermark: normalizedWatermark,
      requestedExpiresAt: expiresAt?.toUtc(),
    );
    _database.insertDipAccessRequest(request);
    return request;
  }

  Future<DipAccessRequest> approveAccess(
      String requestId, String approvedBy) async {
    final actor = _requiredActor(approvedBy, 'Approver');
    final current = _requestById(requestId);
    _requireStatus(current, DipAccessStatus.requested, 'approved');
    _requireUnexpired(current, DateTime.now().toUtc());
    final approved = _copyRequest(
      current,
      status: DipAccessStatus.approved,
      approvedBy: actor,
      approvedAt: DateTime.now().toUtc(),
    );
    _database.transaction(() {
      _database.updateDipAccessRequest(approved);
      _appendAudit(
        actor,
        'dip.access.approve',
        current,
        {'approvedBy': actor, 'unitId': current.unitId},
      );
    });
    return approved;
  }

  Future<DipAccessRequest> rejectAccess(
    String requestId,
    String approvedBy,
    String reason,
  ) async {
    final actor = _requiredActor(approvedBy, 'Reviewer');
    final rejection =
        _requiredText(reason, 'Rejection reason', maxLength: 4096);
    final current = _requestById(requestId);
    _requireStatus(current, DipAccessStatus.requested, 'rejected');
    final rejected = _copyRequest(
      current,
      status: DipAccessStatus.rejected,
      approvedBy: actor,
      approvedAt: DateTime.now().toUtc(),
      rejectedReason: rejection,
    );
    _database.transaction(() {
      _database.updateDipAccessRequest(rejected);
      _appendAudit(
        actor,
        'dip.access.reject',
        current,
        {
          'approvedBy': actor,
          'unitId': current.unitId,
          'reason': rejection,
        },
      );
    });
    return rejected;
  }

  Future<DipAccessRequest> revokeAccess(String requestId, String actor) async {
    final normalizedActor = _requiredActor(actor, 'Actor');
    final current = _requestById(requestId);
    if (current.status != DipAccessStatus.requested &&
        current.status != DipAccessStatus.approved &&
        current.status != DipAccessStatus.expired) {
      throw StateError(
          'Only an open or approved access request can be revoked');
    }
    final revoked = _copyRequest(
      current,
      status: DipAccessStatus.revoked,
    );
    _database.transaction(() {
      _database.updateDipAccessRequest(revoked);
      _appendAudit(
        normalizedActor,
        'dip.access.revoke',
        current,
        {
          'actor': normalizedActor,
          'previousStatus': current.status.name,
          'unitId': current.unitId,
        },
      );
    });
    return revoked;
  }

  bool isPackageAccessible(String packageId, {DateTime? now}) {
    final checkedAt = (now ?? DateTime.now()).toUtc();
    final ArchivePackage package;
    try {
      package = _database.packageById(packageId);
    } on StateError {
      return false;
    }
    if (package.type != ArchivePackageType.dip ||
        package.revokedAt != null ||
        package.accessRequestId == null) {
      return false;
    }
    final DipAccessRequest request;
    try {
      request = _requestById(package.accessRequestId!);
    } on StateError {
      return false;
    }
    if (_requestExpired(request, checkedAt)) {
      if (request.status == DipAccessStatus.approved) {
        _database.updateDipAccessRequest(_copyRequest(
          request,
          status: DipAccessStatus.expired,
        ));
      }
      return false;
    }
    if (request.status != DipAccessStatus.approved) return false;

    // DIPs created before DB v4 store their package deadline in metadata.
    final organization = _database.ensureOrganization('Archive').id;
    final expiryText = _database
        .metadataFor(organization, 'package', package.id)
        .where((entry) => entry.key == 'expiresAt')
        .map((entry) => entry.value)
        .firstOrNull;
    if (expiryText != null) {
      final expiry = DateTime.tryParse(expiryText)?.toUtc();
      if (expiry == null || checkedAt.isAfter(expiry)) return false;
    }
    return true;
  }

  Future<ArchiveDipWatermarkResult> watermarkFile(
    File source,
    String watermark,
    Directory workspace,
  ) async {
    final text = _requiredText(watermark, 'Watermark', maxLength: 256)
        .replaceAll(RegExp(r'[\r\n\t]+'), ' ');
    final prepared = await _prepareSourceAndWorkspace(source, workspace);
    final sourceFingerprint = await _fingerprint(prepared.source);
    if (sourceFingerprint.size == 0) {
      throw const ArchiveDipException('Source file is empty');
    }
    final extension = p.extension(prepared.source.path).toLowerCase();
    var outputExtension = extension.substring(1);
    final job = await _createJob(prepared.workspace);
    File? generated;
    try {
      if (extension == '.pdf') {
        generated = await _watermarkPdf(
            prepared.source, text, job, extension.substring(1));
      } else if (_imageExtensions.contains(extension.substring(1))) {
        generated = await _watermarkImage(
            prepared.source, text, job, extension.substring(1));
      } else if (_officeExtensions.containsKey(extension.substring(1))) {
        generated = await _watermarkOffice(
            prepared.source, text, job, extension.substring(1));
        outputExtension = 'pdf';
      } else if (_textExtensions.contains(extension.substring(1))) {
        generated = await _watermarkText(
            prepared.source, text, job, extension.substring(1));
      } else {
        throw UnsupportedError(
            'No watermarking strategy exists for ${extension.isEmpty ? 'this file type' : extension}; '
            'the binary was not copied or returned unchanged.');
      }
      final generatedHash = await _validatedOutput(
          generated, prepared.workspace, outputExtension);
      final sourceAfter = await _fingerprint(prepared.source);
      if (sourceAfter.sha256 != sourceFingerprint.sha256 ||
          sourceAfter.size != sourceFingerprint.size) {
        throw const ArchiveDipException(
            'Source SHA-256 changed during watermarking');
      }
      if (generatedHash.sha256 == sourceFingerprint.sha256) {
        throw const ArchiveDipException(
            'Watermarking did not change the source bytes');
      }
      final suffix = outputExtension.isEmpty ? '' : '.$outputExtension';
      final output = File(p.join(
        prepared.workspace.path,
        '${_safeStem(prepared.source)}-watermarked-${newArchiveId('dip')}$suffix',
      ));
      await generated.rename(output.path);
      generated = null;
      final fingerprint =
          await _validatedOutput(output, prepared.workspace, outputExtension);
      if (fingerprint.sha256 != generatedHash.sha256) {
        throw const ArchiveDipException(
            'Watermarked output changed while being published');
      }
      await deleteArchiveDirectoryNoFollow(job.directory);
      return ArchiveDipWatermarkResult(
        output: output,
        sha256: fingerprint.sha256,
        sizeBytes: fingerprint.size,
      );
    } catch (_) {
      if (generated != null && await generated.exists()) {
        try {
          await generated.delete();
        } on FileSystemException {
          // Private-job cleanup below also removes the file without following links.
        }
      }
      try {
        await deleteArchiveDirectoryNoFollow(job.directory);
      } on FileSystemException {
        // Preserve the watermarking error.
      }
      rethrow;
    }
  }

  Future<File> _watermarkText(
    File source,
    String watermark,
    _DipJob job,
    String extension,
  ) async {
    final bytes = await source.readAsBytes();
    late final String original;
    try {
      original = utf8.decode(bytes);
    } on FormatException {
      throw UnsupportedError('Only UTF-8 plain text can be watermarked');
    }
    if (original.contains('\u0000')) {
      throw UnsupportedError('Binary content is not plain text');
    }
    const rule =
        '========================================================================';
    final banner = '$rule\nDIP WATERMARK: $watermark\n$rule\n';
    final output = File(p.join(job.output.path, 'watermarked.$extension'));
    await output.writeAsString('$banner$original', flush: true);
    return output;
  }

  Future<File> _watermarkPdf(
    File source,
    String watermark,
    _DipJob job,
    String extension,
  ) async {
    final executable = await _resolve(_ghostscriptNames, 'Ghostscript');
    final output = File(p.join(job.output.path, 'watermarked.$extension'));
    final overlay = _pdfOverlay(watermark);
    final result = await _run([
      '-dSAFER',
      '-dBATCH',
      '-dNOPAUSE',
      '-sDEVICE=pdfwrite',
      '-sOutputFile=${output.path}',
      '-c',
      overlay,
      '-f',
      source.path,
    ], job, executable: executable);
    _requireSuccess(result, 'Ghostscript PDF watermarking');
    return output;
  }

  Future<File> _watermarkImage(
    File source,
    String watermark,
    _DipJob job,
    String extension,
  ) async {
    final executable = await _resolve(_ffmpegNames, 'ffmpeg');
    final output = File(p.join(job.output.path, 'watermarked.$extension'));
    final textFile = File(p.join(job.work.path, 'watermark.txt'));
    await textFile.writeAsString(watermark, flush: true);
    final filter = 'drawtext=textfile=${_escapeFilterPath(textFile.path)}:'
        'fontcolor=white@0.65:fontsize=max(18\\,h/18):'
        'box=1:boxcolor=black@0.35:boxborderw=10:'
        'x=(w-text_w)/2:y=(h-text_h)/2';
    final result = await _run([
      '-nostdin',
      '-hide_banner',
      '-loglevel',
      'error',
      '-y',
      '-i',
      source.path,
      '-vf',
      filter,
      '-map',
      '0',
      output.path,
    ], job, executable: executable);
    _requireSuccess(result, 'ffmpeg image watermarking');
    return output;
  }

  Future<File> _watermarkOffice(
    File source,
    String watermark,
    _DipJob job,
    String extension,
  ) async {
    if (const {'docm', 'xlsm', 'pptm'}.contains(extension)) {
      throw UnsupportedError(
          'Macro-enabled Office documents are not converted');
    }
    final office = await _resolve(_libreOfficeNames, 'LibreOffice');
    final ghostscript = await _resolve(_ghostscriptNames, 'Ghostscript');
    final profile = Directory(p.join(job.profile.path, 'user'));
    await profile.create(recursive: true);
    await File(p.join(profile.path, 'registrymodifications.xcu'))
        .writeAsString('''
<?xml version="1.0" encoding="UTF-8"?>
<oor:items xmlns:oor="http://openoffice.org/2001/registry">
  <item oor:path="/org.openoffice.Office.Common/Security/Scripting">
    <prop oor:name="MacroSecurityLevel" oor:op="fuse"><value>3</value>
  </item>
</oor:items>
''');
    final converted = File(p.join(job.output.path, '${_safeStem(source)}.pdf'));
    final conversion = await _run(
        [
          '-env:UserInstallation=${Uri.directory(job.profile.path).toString()}',
          '--headless',
          '--nologo',
          '--nodefault',
          '--nolockcheck',
          '--nofirststartwizard',
          '--norestore',
          '--convert-to',
          _officeExtensions[extension]!,
          '--outdir',
          job.output.path,
          source.path,
        ],
        job,
        executable: office,
        environment: {
          'HOME': job.profile.path,
          'TMPDIR': job.work.path,
        });
    _requireSuccess(conversion, 'LibreOffice PDF conversion');
    await _validatedOutput(converted, job.output, 'pdf');
    final output = File(p.join(job.output.path, 'watermarked.pdf'));
    final result = await _run([
      '-dSAFER',
      '-dBATCH',
      '-dNOPAUSE',
      '-sDEVICE=pdfwrite',
      '-sOutputFile=${output.path}',
      '-c',
      _pdfOverlay(watermark),
      '-f',
      converted.path,
    ], job, executable: ghostscript);
    _requireSuccess(result, 'Ghostscript Office watermarking');
    return output;
  }

  Future<String> _resolve(List<String> names, String tool) async {
    final executable = await _runner.resolveExecutable(names);
    if (executable == null) {
      throw UnsupportedError(
          '$tool is unavailable; no unwatermarked copy was produced');
    }
    return executable;
  }

  Future<ArchiveProcessResult> _run(
    List<String> arguments,
    _DipJob job, {
    required String executable,
    Map<String, String> environment = const {},
  }) async {
    try {
      return await _runner.run(ArchiveProcessRequest(
        executableCandidates: [executable],
        arguments: arguments,
        workingDirectoryParent: job.work,
        environment: {
          ...BundledToolResolver.processEnvironment(
            tool: p.basenameWithoutExtension(executable),
          ),
          ...environment,
        },
        timeout: const Duration(minutes: 2),
      ));
    } on ArchiveProcessException catch (error) {
      throw ArchiveDipException(error.message);
    }
  }

  void _requireSuccess(ArchiveProcessResult result, String operation) {
    if (!result.succeeded) {
      final diagnostic = result.stderr.trim().isNotEmpty
          ? result.stderr.trim()
          : result.stdout.trim();
      throw ArchiveDipException(
          '$operation failed (exit ${result.exitCode}): ${_diagnostic(diagnostic)}');
    }
  }

  String _diagnostic(String text) => text.isEmpty
      ? 'no diagnostic output'
      : text.substring(0, text.length.clamp(0, 500));

  Future<_PreparedDip> _prepareSourceAndWorkspace(
      File source, Directory workspace) async {
    if (FileSystemEntity.typeSync(source.path, followLinks: false) !=
        FileSystemEntityType.file) {
      throw const ArchiveDipException(
          'Source must be a regular, non-link file');
    }
    if (FileSystemEntity.typeSync(workspace.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      throw const ArchiveDipException(
          'Workspace must be a regular, non-link directory');
    }
    if (FileSystemEntity.typeSync(_root.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      throw const ArchiveDipException(
          'Archive root must be a regular directory');
    }
    final canonicalRoot = await _root.resolveSymbolicLinks();
    final canonicalWorkspace = await workspace.resolveSymbolicLinks();
    if (!p.isWithin(canonicalRoot, canonicalWorkspace)) {
      throw const ArchiveDipException(
          'Workspace resolves outside the archive root');
    }
    final canonicalSource = await source.resolveSymbolicLinks();
    return _PreparedDip(File(canonicalSource), Directory(canonicalWorkspace));
  }

  Future<_DipJob> _createJob(Directory workspace) async {
    final directory = await createArchivePrivateDirectory(
      parent: workspace,
      prefix: '.archive7-dip-',
    );
    try {
      final output = await Directory(p.join(directory.path, 'output')).create();
      final work = await Directory(p.join(directory.path, 'work')).create();
      final profile =
          await Directory(p.join(directory.path, 'profile')).create();
      return _DipJob(directory, output, work, profile);
    } catch (_) {
      await deleteArchiveDirectoryNoFollow(directory);
      rethrow;
    }
  }

  Future<_Fingerprint> _validatedOutput(
      File output, Directory workspace, String format) async {
    if (FileSystemEntity.typeSync(output.path, followLinks: false) !=
        FileSystemEntityType.file) {
      throw const ArchiveDipException(
          'Tool output is missing, a link, or not a regular file');
    }
    final root = await workspace.resolveSymbolicLinks();
    final resolved = await output.resolveSymbolicLinks();
    if (!p.isWithin(root, resolved)) {
      throw const ArchiveDipException(
          'Tool output resolves outside the workspace');
    }
    final fingerprint = await _fingerprint(output);
    if (fingerprint.size == 0) {
      throw const ArchiveDipException('Tool output is empty');
    }
    if (format == 'pdf') {
      final handle = await output.open();
      try {
        final header = await handle.read(5);
        if (utf8.decode(header, allowMalformed: true) != '%PDF-') {
          throw const ArchiveDipException(
              'Tool output does not have a PDF header');
        }
      } finally {
        await handle.close();
      }
    }
    final checkedAgain = await _fingerprint(output);
    if (checkedAgain.sha256 != fingerprint.sha256 ||
        checkedAgain.size != fingerprint.size) {
      throw const ArchiveDipException('Tool output changed during validation');
    }
    return checkedAgain;
  }

  Future<_Fingerprint> _fingerprint(File file) async {
    final collector = _DigestCollector();
    final input = sha256.startChunkedConversion(collector);
    var size = 0;
    await for (final chunk in file.openRead()) {
      input.add(chunk);
      size += chunk.length;
    }
    input.close();
    return _Fingerprint(size, collector.value!.toString());
  }

  void _appendAudit(
    String actor,
    String action,
    DipAccessRequest request,
    Map<String, Object?> payload,
  ) {
    final operators = _database.operators();
    final matching = operators
        .where((item) => item.id == actor || item.name == actor)
        .toList();
    _database.appendAudit(
      actor: actor,
      action: action,
      subjectType: 'dip_access_request',
      subjectId: request.id,
      payload: {
        ...payload,
        'actorId': matching.isEmpty ? actor : matching.single.id,
        'actorName': matching.isEmpty ? actor : matching.single.name,
      },
    );
  }

  DipAccessRequest _copyRequest(
    DipAccessRequest request, {
    required DipAccessStatus status,
    String? approvedBy,
    DateTime? approvedAt,
    String? rejectedReason,
  }) =>
      DipAccessRequest(
        id: request.id,
        unitId: request.unitId,
        requestedBy: request.requestedBy,
        reason: request.reason,
        status: status,
        createdAt: request.createdAt,
        watermark: request.watermark,
        requestedExpiresAt: request.requestedExpiresAt,
        approvedBy: approvedBy ?? request.approvedBy,
        approvedAt: approvedAt ?? request.approvedAt,
        rejectedReason: rejectedReason ?? request.rejectedReason,
      );

  DipAccessRequest _requestById(String id) =>
      _database.dipAccessRequestById(id) ??
      (throw StateError('DIP access request not found'));

  bool _requestExpired(DipAccessRequest request, DateTime now) {
    final expiry = request.requestedExpiresAt;
    return expiry != null && now.isAfter(expiry);
  }

  void _requireUnexpired(DipAccessRequest request, DateTime now) {
    if (_requestExpired(request, now)) {
      throw StateError('Access request expiry has passed');
    }
  }

  void _requireStatus(
      DipAccessRequest request, DipAccessStatus expected, String operation) {
    if (request.status != expected) {
      throw StateError(
          'Access request cannot be $operation from status ${request.status.name}');
    }
  }

  String _requiredActor(String value, String label) =>
      _requiredText(value, label, maxLength: 256);

  String _requiredText(String value, String label, {required int maxLength}) {
    final normalized = value.trim();
    if (normalized.isEmpty) {
      throw ArgumentError.value(value, label, '$label is required');
    }
    if (normalized.length > maxLength || normalized.contains('\u0000')) {
      throw ArgumentError.value(value, label, '$label is invalid or too long');
    }
    return normalized;
  }

  String? _optionalText(String? value, String label, {required int maxLength}) {
    if (value == null) return null;
    return _requiredText(value, label, maxLength: maxLength);
  }

  String _safeStem(File source) {
    var stem = p
        .basenameWithoutExtension(source.path)
        .replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_')
        .replaceAll(RegExp(r'\.{2,}'), '.');
    if (stem.isEmpty || stem == '.') stem = 'dip';
    return stem.substring(0, stem.length.clamp(0, 80));
  }

  String _escapeFilterPath(String path) => path
      .replaceAll('\\', '\\\\')
      .replaceAll("'", "\\'")
      .replaceAll(':', '\\:')
      .replaceAll(',', '\\,')
      .replaceAll('[', '\\[')
      .replaceAll(']', '\\]');
}

/// Octal escapes make watermark data literal PostScript string bytes, never
/// executable PostScript. Non-Latin-1 runes use a visible fallback glyph.
String _pdfOverlay(String watermark) {
  final bytes = <int>[];
  for (final rune in watermark.runes) {
    if (rune >= 32 && rune <= 126) {
      bytes.add(rune);
    } else if (rune <= 255) {
      bytes.add(rune);
    } else {
      bytes.add(63);
    }
  }
  final literal =
      bytes.map((byte) => '\\${byte.toRadixString(8).padLeft(3, '0')}').join();
  return '''
<< /EndPage {
  gsave
  /watermarktext ($literal) def
  /Helvetica-Bold findfont 36 scalefont setfont
  0.72 0.72 0.72 setrgbcolor
  currentpagedevice /PageSize get aload pop
  2 copy 0.45 mul exch 0.50 mul moveto
  watermarktext dup stringwidth pop neg 2 div 0 rmoveto
  watermarktext show
  grestore
  true
} bind >> setpagedevice
''';
}

class _PreparedDip {
  const _PreparedDip(this.source, this.workspace);

  final File source;
  final Directory workspace;
}

class _DipJob {
  const _DipJob(this.directory, this.output, this.work, this.profile);

  final Directory directory;
  final Directory output;
  final Directory work;
  final Directory profile;
}

class _Fingerprint {
  const _Fingerprint(this.size, this.sha256);

  final int size;
  final String sha256;
}

class _DigestCollector implements Sink<Digest> {
  Digest? value;

  @override
  void add(Digest data) => value = data;

  @override
  void close() {}
}
