import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'archive_models.dart';

/// A hard ceiling for content inspection. This is deliberately not a promise
/// that every member of a container, or even every relevant signature, fits in
/// the prefix (for example, a very large ZIP member name).
const int archiveDefaultInspectionBytes = 256 * 1024;

/// Result of an injected, shell-free process invocation.
class ArchiveProcessResult {
  const ArchiveProcessResult({
    required this.exitCode,
    this.stdout = '',
    this.stderr = '',
  });

  final int exitCode;
  final String stdout;
  final String stderr;
}

/// Invoked separately with an executable and arguments; never through a shell.
typedef ArchiveProcessRunner = Future<ArchiveProcessResult> Function(
  String executable,
  List<String> arguments, {
  required Duration timeout,
});

/// Returns an absolute executable path, or null when it is unavailable.
typedef ArchiveExecutableResolver = Future<String?> Function(String name);

/// A process could not complete within the caller's resource limits.
class ArchiveProcessException implements Exception {
  const ArchiveProcessException(this.message, {this.timedOut = false});

  final String message;
  final bool timedOut;

  @override
  String toString() => message;
}

enum ArchiveIdentificationConfidence { high, medium, low, none }

/// Immutable, bounded format identification. `encrypted == false` means only
/// that encryption was not observed in the inspected bytes.
class ArchiveFormatIdentification {
  ArchiveFormatIdentification({
    required this.formatId,
    required this.formatName,
    required this.mime,
    required this.risk,
    required List<String> findings,
    required this.identifiedBy,
    required this.confidence,
    required this.encrypted,
    required this.macros,
    required this.container,
    required this.executable,
    required this.bytesInspected,
    required this.inspectionLimit,
  }) : findings = List<String>.unmodifiable(findings);

  final String formatId;
  final String formatName;
  final String mime;
  final ArchiveRiskLevel risk;
  final List<String> findings;
  final String identifiedBy;
  final ArchiveIdentificationConfidence confidence;
  final bool encrypted;
  final bool macros;
  final bool container;
  final bool executable;
  final int bytesInspected;
  final int inspectionLimit;

  String get riskLabel => risk.name;
}

/// Identifies files without extracting them. Built-in signatures always work;
/// `file --mime-type` is an optional refinement for otherwise unknown content.
class ArchiveFormatRegistry {
  ArchiveFormatRegistry({
    ArchiveProcessRunner? processRunner,
    ArchiveExecutableResolver? executableResolver,
    this.maxInspectionBytes = archiveDefaultInspectionBytes,
    this.enableMimeRefinement = true,
    this.processTimeout = const Duration(seconds: 5),
  })  : _processRunner = processRunner ?? runArchiveProcess,
        _executableResolver = executableResolver ?? resolveArchiveExecutable {
    if (maxInspectionBytes < 512 || maxInspectionBytes > 16 * 1024 * 1024) {
      throw ArgumentError.value(
        maxInspectionBytes,
        'maxInspectionBytes',
        'Must be between 512 bytes and 16 MiB',
      );
    }
    if (processTimeout <= Duration.zero) {
      throw ArgumentError.value(processTimeout, 'processTimeout');
    }
  }

  final ArchiveProcessRunner _processRunner;
  final ArchiveExecutableResolver _executableResolver;
  final int maxInspectionBytes;
  final bool enableMimeRefinement;
  final Duration processTimeout;

  Future<ArchiveFormatIdentification> identify(File file) async {
    Uint8List bytes;
    var prefixTruncated = false;
    try {
      final handle = file.openSync();
      try {
        final length = await handle.length();
        prefixTruncated = length > maxInspectionBytes;
        final count = length < maxInspectionBytes ? length : maxInspectionBytes;
        bytes = handle.readSync(count);
        if (bytes.length != count) {
          throw const FileSystemException('Short read while inspecting file');
        }
      } finally {
        handle.closeSync();
      }
    } on FileSystemException catch (error) {
      return ArchiveFormatIdentification(
        formatId: 'unknown',
        formatName: 'Unknown',
        mime: 'application/octet-stream',
        risk: ArchiveRiskLevel.unknown,
        findings: ['identification_read_failed: ${error.message}'],
        identifiedBy: 'unavailable',
        confidence: ArchiveIdentificationConfidence.none,
        encrypted: false,
        macros: false,
        container: false,
        executable: false,
        bytesInspected: 0,
        inspectionLimit: maxInspectionBytes,
      );
    }

    final extension = _extension(file.path);
    final extensionSpec = _specForExtension(extension);
    final findings = <String>[];
    final magic =
        _detectMagic(bytes, extension, prefixTruncated: prefixTruncated);
    String? refinedMime;

    if (magic == null && enableMimeRefinement) {
      refinedMime = await _refineMime(file);
    }

    final refinedSpec = magic == null ? _specForMime(refinedMime) : null;
    final detected = magic?.spec ?? refinedSpec;
    final text = detected == null ? _looksLikeText(bytes) : false;
    final preferScriptExtension = extensionSpec?.family == 'script';
    final _FormatSpec? effective = detected ??
        (preferScriptExtension
            ? extensionSpec
            : text
                ? _text
                : extensionSpec);
    final extensionOnly = effective != null &&
        detected == null &&
        (!text || preferScriptExtension);
    final identifiedFromText = text && !extensionOnly;

    if (effective == null) {
      findings.add('unknown_format: no supported signature or extension');
      if (refinedMime != null && refinedMime != 'application/octet-stream') {
        findings.add('mime_refinement_inconclusive: $refinedMime');
      }
      return ArchiveFormatIdentification(
        formatId: 'unknown',
        formatName: 'Unknown',
        mime: refinedMime ?? 'application/octet-stream',
        risk: ArchiveRiskLevel.unknown,
        findings: findings,
        identifiedBy: refinedMime == null ? 'none' : 'file',
        confidence: ArchiveIdentificationConfidence.none,
        encrypted: false,
        macros: false,
        container: false,
        executable: false,
        bytesInspected: bytes.length,
        inspectionLimit: maxInspectionBytes,
      );
    }

    final by = magic != null
        ? magic.identifiedBy
        : refinedSpec != null
            ? 'file'
            : identifiedFromText
                ? 'content'
                : 'extension';
    final confidence = magic != null
        ? magic.confidence
        : refinedSpec != null
            ? ArchiveIdentificationConfidence.medium
            : identifiedFromText
                ? ArchiveIdentificationConfidence.medium
                : ArchiveIdentificationConfidence.low;

    if (extensionOnly) {
      findings.add(
        'extension_only: ${effective.formatName} was not verified by magic',
      );
    }
    final extensionMismatch = extensionSpec != null &&
        (extensionSpec.family != effective.family ||
            (extensionSpec.family == 'ooxml' &&
                effective.formatId != 'ooxml' &&
                extensionSpec.formatId != effective.formatId)) &&
        !(effective.formatId == 'office-encrypted' &&
            (extensionSpec.family == 'ooxml' || extensionSpec.family == 'ole'));
    if (extensionMismatch) {
      findings.add(
        'extension_mismatch: extension suggests ${extensionSpec.formatName}, '
        'content suggests ${effective.formatName}',
      );
    }

    final encrypted = magic?.encrypted ?? false;
    final macros = (magic?.macros ?? false) ||
        (effective.family == 'ooxml' && _isMacroExtension(extension));
    final activeContent = magic?.activeContent ?? false;
    if (magic?.scanLimited ?? false) {
      findings.add(
        'zip_member_scan_limited: initial member names could not all be inspected',
      );
    }
    if (activeContent) {
      findings.add('active_content: executable script/action marker observed');
    }
    if (encrypted) {
      findings.add(
        effective.formatId == 'pdf'
            ? 'encrypted_pdf: /Encrypt marker observed in bounded bytes'
            : effective.family == 'ooxml'
                ? 'encrypted_office: encrypted package marker observed'
                : 'encrypted_archive: ZIP encryption flag observed',
      );
    }
    if (macros) {
      findings.add(
        _isMacroExtension(extension) && magic?.macros != true
            ? 'macro_enabled_extension: macro payload was not observed'
            : 'macros_detected: macro marker observed in bounded bytes',
      );
    }
    final isExecutable = effective.executable && !extensionOnly;
    if (isExecutable) {
      findings
          .add('executable_signature: native/bytecode executable identified');
    }
    if (effective.formatId == 'script' && !extensionOnly) {
      findings.add('script_signature: executable script identified');
    }
    if (effective.container) {
      findings.add('container_contents_not_inspected: no archive extraction');
    }
    findings.add(
      'bounded_inspection: examined ${bytes.length} of at most '
      '$maxInspectionBytes leading bytes',
    );

    var risk = effective.risk;
    if (confidence == ArchiveIdentificationConfidence.low) {
      risk = _raiseRisk(risk, ArchiveRiskLevel.medium);
    }
    if (encrypted || macros || isExecutable || activeContent) {
      risk = ArchiveRiskLevel.high;
    }
    if (findings.any((finding) => finding.startsWith('extension_mismatch:'))) {
      risk = _raiseRisk(risk, ArchiveRiskLevel.medium);
    }

    return ArchiveFormatIdentification(
      formatId: effective.formatId,
      formatName: effective.formatName,
      mime: effective.mime,
      risk: risk,
      findings: findings,
      identifiedBy: by,
      confidence: confidence,
      encrypted: encrypted,
      macros: macros,
      container: effective.container,
      executable: isExecutable,
      bytesInspected: bytes.length,
      inspectionLimit: maxInspectionBytes,
    );
  }

  Future<String?> _refineMime(File file) async {
    try {
      final executable = await _executableResolver('file');
      if (executable == null) return null;
      final result = await _processRunner(
        executable,
        ['--mime-type', '--', file.path],
        timeout: processTimeout,
      );
      if (result.exitCode != 0) return null;
      final line = const LineSplitter().convert(result.stdout).firstOrNull;
      if (line == null) return null;
      final mime = line.trim().toLowerCase();
      return RegExp(r'^[a-z0-9][a-z0-9!#$&^_.+-]*/[a-z0-9][a-z0-9!#$&^_.+-]*$')
              .hasMatch(mime)
          ? mime
          : null;
    } on ArchiveProcessException {
      return null;
    } on ProcessException {
      return null;
    } on TimeoutException {
      return null;
    }
  }
}

Future<String?> resolveArchiveExecutable(String name) async {
  if (name.contains('/') || name.contains(r'\')) {
    return _isExecutableFile(name) ? File(name).absolute.path : null;
  }
  final path = Platform.environment['PATH'] ?? '';
  final extensions = Platform.isWindows
      ? (Platform.environment['PATHEXT'] ?? '.EXE;.CMD;.BAT;.COM')
          .split(';')
          .where((value) => value.isNotEmpty)
          .toList()
      : <String>[''];
  for (final directory in path.split(Platform.isWindows ? ';' : ':')) {
    for (final extension in extensions) {
      final candidate =
          File('$directory${Platform.pathSeparator}$name$extension');
      if (_isExecutableFile(candidate.path)) return candidate.absolute.path;
    }
  }
  return null;
}

bool _isExecutableFile(String path) {
  try {
    if (FileSystemEntity.typeSync(path, followLinks: false) !=
        FileSystemEntityType.file) {
      return false;
    }
    if (Platform.isWindows) return true;
    return FileStat.statSync(path).mode & 0x49 != 0;
  } on FileSystemException {
    return false;
  }
}

/// Default bounded process runner. Output is capped as well as wall time.
Future<ArchiveProcessResult> runArchiveProcess(
  String executable,
  List<String> arguments, {
  required Duration timeout,
}) async {
  const outputLimit = 1024 * 1024;
  final process = await Process.start(executable, arguments);
  final stdout = StringBuffer();
  final stderr = StringBuffer();
  var outputLength = 0;
  var outputExceeded = false;

  void collect(StringBuffer target, String chunk) {
    outputLength += chunk.length;
    if (outputLength > outputLimit) {
      outputExceeded = true;
      process.kill(ProcessSignal.sigkill);
      return;
    }
    target.write(chunk);
  }

  const decoder = Utf8Decoder(allowMalformed: true);
  final stdoutDone = process.stdout
      .transform(decoder)
      .forEach((chunk) => collect(stdout, chunk));
  final stderrDone = process.stderr
      .transform(decoder)
      .forEach((chunk) => collect(stderr, chunk));

  var exitCode = 0;
  try {
    final completion = Future.wait<Object?>([
      process.exitCode,
      stdoutDone,
      stderrDone,
    ]);
    final results = await completion.timeout(timeout);
    exitCode = results[0]! as int;
  } on TimeoutException {
    process.kill(ProcessSignal.sigkill);
    throw ArchiveProcessException(
      'Process exceeded its ${timeout.inMilliseconds} ms timeout',
      timedOut: true,
    );
  }
  if (outputExceeded) {
    throw const ArchiveProcessException('Process output exceeded 1 MiB limit');
  }
  return ArchiveProcessResult(
    exitCode: exitCode,
    stdout: stdout.toString(),
    stderr: stderr.toString(),
  );
}

class _FormatSpec {
  const _FormatSpec(
    this.formatId,
    this.formatName,
    this.mime,
    this.family,
    this.risk, {
    this.container = false,
    this.executable = false,
  });

  final String formatId;
  final String formatName;
  final String mime;
  final String family;
  final ArchiveRiskLevel risk;
  final bool container;
  final bool executable;
}

class _Detection {
  const _Detection(
    this.spec, {
    this.identifiedBy = 'magic',
    this.confidence = ArchiveIdentificationConfidence.high,
    this.encrypted = false,
    this.macros = false,
    this.activeContent = false,
    this.scanLimited = false,
  });

  final _FormatSpec spec;
  final String identifiedBy;
  final ArchiveIdentificationConfidence confidence;
  final bool encrypted;
  final bool macros;
  final bool activeContent;
  final bool scanLimited;
}

const _pdf = _FormatSpec(
    'pdf', 'PDF document', 'application/pdf', 'pdf', ArchiveRiskLevel.medium);
const _zip = _FormatSpec(
    'zip', 'ZIP archive', 'application/zip', 'zip', ArchiveRiskLevel.medium,
    container: true);
const _ofd = _FormatSpec('ofd', 'Open Fixed-layout Document', 'application/ofd',
    'ofd', ArchiveRiskLevel.medium,
    container: true);
const _ole = _FormatSpec('ole', 'OLE compound document',
    'application/x-ole-storage', 'ole', ArchiveRiskLevel.medium,
    container: true);
const _officeEncrypted = _FormatSpec(
  'office-encrypted',
  'Encrypted Office document',
  'application/x-ole-storage',
  'ooxml',
  ArchiveRiskLevel.high,
  container: true,
);
const _ooxmlGeneric = _FormatSpec(
  'ooxml',
  'Office Open XML document',
  'application/zip',
  'ooxml',
  ArchiveRiskLevel.medium,
  container: true,
);
const _ooxmlWord = _FormatSpec(
  'ooxml-word',
  'Microsoft Word OOXML document',
  'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
  'ooxml',
  ArchiveRiskLevel.medium,
  container: true,
);
const _ooxmlExcel = _FormatSpec(
  'ooxml-excel',
  'Microsoft Excel OOXML workbook',
  'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
  'ooxml',
  ArchiveRiskLevel.medium,
  container: true,
);
const _ooxmlPowerpoint = _FormatSpec(
  'ooxml-powerpoint',
  'Microsoft PowerPoint OOXML presentation',
  'application/vnd.openxmlformats-officedocument.presentationml.presentation',
  'ooxml',
  ArchiveRiskLevel.medium,
  container: true,
);
const _sevenZip = _FormatSpec('7z', '7-Zip archive',
    'application/x-7z-compressed', '7z', ArchiveRiskLevel.medium,
    container: true);
const _rar = _FormatSpec(
    'rar', 'RAR archive', 'application/vnd.rar', 'rar', ArchiveRiskLevel.medium,
    container: true);
const _gzip = _FormatSpec(
    'gzip', 'gzip stream', 'application/gzip', 'gzip', ArchiveRiskLevel.medium,
    container: true);
const _tar = _FormatSpec('tar', 'POSIX tar archive', 'application/x-tar', 'tar',
    ArchiveRiskLevel.medium,
    container: true);
const _sqlite = _FormatSpec('sqlite', 'SQLite database',
    'application/vnd.sqlite3', 'sqlite', ArchiveRiskLevel.medium);
const _png =
    _FormatSpec('png', 'PNG image', 'image/png', 'image', ArchiveRiskLevel.low);
const _jpeg = _FormatSpec(
    'jpeg', 'JPEG image', 'image/jpeg', 'image', ArchiveRiskLevel.low);
const _gif =
    _FormatSpec('gif', 'GIF image', 'image/gif', 'image', ArchiveRiskLevel.low);
const _bmp =
    _FormatSpec('bmp', 'BMP image', 'image/bmp', 'image', ArchiveRiskLevel.low);
const _tiff = _FormatSpec(
    'tiff', 'TIFF image', 'image/tiff', 'image', ArchiveRiskLevel.low);
const _webp = _FormatSpec(
    'webp', 'WebP image', 'image/webp', 'image', ArchiveRiskLevel.low);
const _ico = _FormatSpec(
    'ico', 'Icon image', 'image/x-icon', 'image', ArchiveRiskLevel.low);
const _heic = _FormatSpec(
    'heic', 'HEIC image', 'image/heic', 'image', ArchiveRiskLevel.low);
const _avif = _FormatSpec(
    'avif', 'AVIF image', 'image/avif', 'image', ArchiveRiskLevel.low);
const _svg = _FormatSpec(
    'svg', 'SVG image', 'image/svg+xml', 'image', ArchiveRiskLevel.medium);
const _psd = _FormatSpec('psd', 'Photoshop document',
    'image/vnd.adobe.photoshop', 'image', ArchiveRiskLevel.low);
const _text = _FormatSpec(
    'text', 'Plain text', 'text/plain', 'text', ArchiveRiskLevel.low);
const _rtf = _FormatSpec('rtf', 'Rich Text Format', 'application/rtf', 'rtf',
    ArchiveRiskLevel.medium);
const _pe = _FormatSpec(
    'pe',
    'Windows PE executable',
    'application/vnd.microsoft.portable-executable',
    'executable',
    ArchiveRiskLevel.high,
    executable: true);
const _dos = _FormatSpec('dos-executable', 'DOS executable',
    'application/x-dosexec', 'executable', ArchiveRiskLevel.high,
    executable: true);
const _elf = _FormatSpec('elf', 'ELF executable', 'application/x-executable',
    'executable', ArchiveRiskLevel.high,
    executable: true);
const _macho = _FormatSpec('mach-o', 'Mach-O executable',
    'application/x-mach-binary', 'executable', ArchiveRiskLevel.high,
    executable: true);
const _java = _FormatSpec('java-class', 'Java bytecode', 'application/java-vm',
    'executable', ArchiveRiskLevel.high,
    executable: true);
const _script = _FormatSpec('script', 'Executable script', 'text/plain',
    'script', ArchiveRiskLevel.high);

const _extensionSpecs = <String, _FormatSpec>{
  'pdf': _pdf,
  'zip': _zip,
  'ofd': _ofd,
  'doc': _ole,
  'xls': _ole,
  'ppt': _ole,
  'docx': _ooxmlWord,
  'docm': _ooxmlWord,
  'dotx': _ooxmlWord,
  'dotm': _ooxmlWord,
  'xlsx': _ooxmlExcel,
  'xlsm': _ooxmlExcel,
  'xltx': _ooxmlExcel,
  'xltm': _ooxmlExcel,
  'pptx': _ooxmlPowerpoint,
  'pptm': _ooxmlPowerpoint,
  'potx': _ooxmlPowerpoint,
  'potm': _ooxmlPowerpoint,
  '7z': _sevenZip,
  'rar': _rar,
  'gz': _gzip,
  'gzip': _gzip,
  'tar': _tar,
  'sqlite': _sqlite,
  'sqlite3': _sqlite,
  'db': _sqlite,
  'png': _png,
  'jpg': _jpeg,
  'jpeg': _jpeg,
  'gif': _gif,
  'bmp': _bmp,
  'tif': _tiff,
  'tiff': _tiff,
  'webp': _webp,
  'ico': _ico,
  'heic': _heic,
  'heif': _heic,
  'avif': _avif,
  'svg': _svg,
  'psd': _psd,
  'txt': _text,
  'text': _text,
  'md': _text,
  'markdown': _text,
  'csv': _text,
  'tsv': _text,
  'log': _text,
  'json': _text,
  'xml': _text,
  'html': _text,
  'htm': _text,
  'yaml': _text,
  'yml': _text,
  'rtf': _rtf,
  'exe': _pe,
  'dll': _pe,
  'sys': _pe,
  'elf': _elf,
  'so': _elf,
  'sh': _script,
  'bash': _script,
  'zsh': _script,
  'py': _script,
  'pl': _script,
  'rb': _script,
  'js': _script,
  'ps1': _script,
};

const _macroExtensions = {'docm', 'dotm', 'xlsm', 'xltm', 'pptm', 'potm'};

_Detection? _detectMagic(
  Uint8List bytes,
  String extension, {
  required bool prefixTruncated,
}) {
  final prefix = _latin1(bytes, bytes.length < 2048 ? bytes.length : 2048);
  final pdfOffset = prefix.indexOf('%PDF-');
  if (prefix.startsWith('%PDF-') || (pdfOffset >= 0 && pdfOffset <= 1024)) {
    final content = _latin1(bytes, bytes.length);
    final encrypted = RegExp(r'/(?:Encrypt)\b').hasMatch(content);
    final active = RegExp(
      r'/(?:JavaScript|JS|OpenAction|Launch|EmbeddedFile|AA)\b',
      caseSensitive: false,
    ).hasMatch(content);
    return _Detection(
      _pdf,
      encrypted: encrypted,
      activeContent: active,
    );
  }

  if (_startsWith(bytes, [0x50, 0x4b, 0x03, 0x04]) ||
      _startsWith(bytes, [0x50, 0x4b, 0x05, 0x06]) ||
      _startsWith(bytes, [0x50, 0x4b, 0x07, 0x08])) {
    final zip = _inspectZip(bytes, prefixTruncated: prefixTruncated);
    final names = zip.names.map((name) => name.toLowerCase()).toList();
    final macros = names.any((name) => name.endsWith('vbaproject.bin'));
    _FormatSpec spec;
    var by = 'magic+zip-members';
    var confidence = ArchiveIdentificationConfidence.high;
    if (names.any((name) => name == 'ofd.xml' || name.startsWith('ofd/'))) {
      spec = _ofd;
    } else if (names.any((name) => name == 'word/document.xml')) {
      spec = _ooxmlWord;
    } else if (names.any((name) => name == 'xl/workbook.xml')) {
      spec = _ooxmlExcel;
    } else if (names.any((name) => name == 'ppt/presentation.xml')) {
      spec = _ooxmlPowerpoint;
    } else if (names.any((name) => name.startsWith('word/'))) {
      spec = _ooxmlWord;
      confidence = ArchiveIdentificationConfidence.medium;
    } else if (names.any((name) => name.startsWith('xl/'))) {
      spec = _ooxmlExcel;
      confidence = ArchiveIdentificationConfidence.medium;
    } else if (names.any((name) => name.startsWith('ppt/'))) {
      spec = _ooxmlPowerpoint;
      confidence = ArchiveIdentificationConfidence.medium;
    } else if (names.any((name) => name == '[content_types].xml')) {
      spec = _ooxmlGeneric;
      confidence = ArchiveIdentificationConfidence.medium;
    } else {
      spec = zip.encrypted ? _zipSpecForExtension(extension) : _zip;
      by = zip.encrypted ? 'magic+zip-header' : 'magic';
    }
    return _Detection(spec,
        identifiedBy: by,
        confidence: confidence,
        encrypted: zip.encrypted,
        macros: macros,
        scanLimited: zip.scanLimited);
  }

  if (_startsWith(bytes, [0xd0, 0xcf, 0x11, 0xe0, 0xa1, 0xb1, 0x1a, 0xe1])) {
    final encryptedPackage = _containsUtf16Le(bytes, 'EncryptedPackage');
    final macros = _containsUtf16Le(bytes, 'VBA') ||
        _containsAscii(bytes, '_VBA_PROJECT_CUR') ||
        _containsUtf16Le(bytes, 'vbaProject');
    return _Detection(
      encryptedPackage ? _officeEncrypted : _ole,
      encrypted: encryptedPackage,
      macros: macros,
    );
  }

  if (_startsWith(bytes, [0x37, 0x7a, 0xbc, 0xaf, 0x27, 0x1c])) {
    return const _Detection(_sevenZip);
  }
  if (_startsWith(bytes, [0x52, 0x61, 0x72, 0x21, 0x1a, 0x07])) {
    return const _Detection(_rar);
  }
  if (_startsWith(bytes, [0x1f, 0x8b])) return const _Detection(_gzip);
  if (bytes.length >= 262 && _latin1(bytes, 262).substring(257) == 'ustar') {
    return const _Detection(_tar);
  }
  if (_startsWith(bytes, [
    0x53,
    0x51,
    0x4c,
    0x69,
    0x74,
    0x65,
    0x20,
    0x66,
    0x6f,
    0x72,
    0x6d,
    0x61,
    0x74,
    0x20,
    0x33,
    0x00
  ])) {
    return const _Detection(_sqlite);
  }

  if (_startsWith(bytes, [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])) {
    return const _Detection(_png);
  }
  if (_startsWith(bytes, [0xff, 0xd8, 0xff])) {
    return const _Detection(_jpeg);
  }
  if (_startsWith(bytes, [0x47, 0x49, 0x46, 0x38])) {
    return const _Detection(_gif);
  }
  if (_startsWith(bytes, [0x42, 0x4d])) return const _Detection(_bmp);
  if (_startsWith(bytes, [0x49, 0x49, 0x2a, 0x00]) ||
      _startsWith(bytes, [0x4d, 0x4d, 0x00, 0x2a])) {
    return const _Detection(_tiff);
  }
  if (_startsWith(bytes, [0x52, 0x49, 0x46, 0x46]) &&
      bytes.length >= 12 &&
      _latin1(bytes, 12).substring(8) == 'WEBP') {
    return const _Detection(_webp);
  }
  if (_startsWith(bytes, [0x00, 0x00, 0x01, 0x00])) {
    return const _Detection(_ico);
  }
  if (bytes.length >= 12 && _latin1(bytes, 12).substring(4, 8) == 'ftyp') {
    final brand = _latin1(bytes, 16).substring(8, 12);
    if (brand == 'avif' || brand == 'avis') return const _Detection(_avif);
    if (brand == 'heic' ||
        brand == 'heif' ||
        brand == 'heix' ||
        brand == 'mif1') {
      return const _Detection(_heic);
    }
  }
  if (_startsWith(bytes, [0x38, 0x42, 0x50, 0x53])) {
    return const _Detection(_psd);
  }
  if (prefix.trimLeft().startsWith('<svg') ||
      (prefix.contains('<svg') && prefix.trimLeft().startsWith('<?xml'))) {
    final lower = prefix.toLowerCase();
    return _Detection(
      _svg,
      activeContent: lower.contains('<script') ||
          RegExp(r'\son[a-z]+\s*=').hasMatch(lower),
    );
  }
  if (prefix.startsWith(r'{\rtf')) return const _Detection(_rtf);

  if (_startsWith(bytes, [0x4d, 0x5a])) {
    if (bytes.length >= 64) {
      final peOffset =
          ByteData.sublistView(bytes).getUint32(0x3c, Endian.little);
      if (peOffset <= bytes.length - 24 &&
          _startsWith(bytes, [0x50, 0x45, 0x00, 0x00], offset: peOffset)) {
        return const _Detection(_pe);
      }
    }
    return const _Detection(_dos);
  }
  if (_startsWith(bytes, [0x7f, 0x45, 0x4c, 0x46])) {
    return const _Detection(_elf);
  }
  if (_startsWith(bytes, [0xca, 0xfe, 0xba, 0xbe]) ||
      _startsWith(bytes, [0xbe, 0xba, 0xfe, 0xca])) {
    if (bytes.length >= 8 && bytes[6] == 0 && bytes[7] >= 45) {
      return const _Detection(_java);
    }
    return const _Detection(_macho);
  }
  if (_startsWith(bytes, [0xfe, 0xed, 0xfa, 0xce]) ||
      _startsWith(bytes, [0xce, 0xfa, 0xed, 0xfe]) ||
      _startsWith(bytes, [0xfe, 0xed, 0xfa, 0xcf]) ||
      _startsWith(bytes, [0xcf, 0xfa, 0xed, 0xfe])) {
    return const _Detection(_macho);
  }
  if (_startsWith(bytes, [0x23, 0x21])) {
    final firstLine = _latin1(bytes, bytes.length < 4096 ? bytes.length : 4096)
        .split('\n')
        .first;
    if (firstLine.length > 2) {
      return const _Detection(_script, identifiedBy: 'magic+shebang');
    }
  }
  return null;
}

_FormatSpec? _specForExtension(String extension) =>
    _extensionSpecs[extension] ??
    (_macroExtensions.contains(extension) ? _extensionSpecs[extension] : null);

_FormatSpec _zipSpecForExtension(String extension) =>
    _extensionSpecs[extension] ?? _zip;

_FormatSpec? _specForMime(String? mime) {
  if (mime == null) return null;
  if (mime == 'application/pdf') return _pdf;
  if (mime == 'application/zip') return _zip;
  if (mime == 'application/ofd') return _ofd;
  if (mime == 'application/x-ole-storage' ||
      mime == 'application/vnd.ms-office') {
    return _ole;
  }
  if (mime == 'application/x-7z-compressed') return _sevenZip;
  if (mime == 'application/vnd.rar' || mime == 'application/x-rar-compressed') {
    return _rar;
  }
  if (mime == 'application/gzip' || mime == 'application/x-gzip') return _gzip;
  if (mime == 'application/x-tar') return _tar;
  if (mime == 'application/vnd.sqlite3' || mime == 'application/x-sqlite3') {
    return _sqlite;
  }
  if (mime == 'application/vnd.microsoft.portable-executable' ||
      mime == 'application/x-dosexec') {
    return _pe;
  }
  if (mime == 'application/x-executable' || mime == 'application/x-sharedlib') {
    return _elf;
  }
  if (mime == 'application/x-mach-binary') return _macho;
  if (mime == 'application/java-vm' || mime == 'application/x-java-applet') {
    return _java;
  }
  if (mime == 'text/x-shellscript' || mime == 'application/x-shellscript') {
    return _script;
  }
  const images = {
    'image/png': _png,
    'image/jpeg': _jpeg,
    'image/gif': _gif,
    'image/bmp': _bmp,
    'image/tiff': _tiff,
    'image/webp': _webp,
    'image/x-icon': _ico,
    'image/heic': _heic,
    'image/heif': _heic,
    'image/avif': _avif,
    'image/svg+xml': _svg,
    'image/vnd.adobe.photoshop': _psd,
  };
  if (images[mime] case final spec?) return spec;
  if (mime == 'text/plain') return _text;
  if (mime == 'application/rtf') return _rtf;
  return null;
}

bool _isMacroExtension(String extension) =>
    _macroExtensions.contains(extension);

ArchiveRiskLevel _raiseRisk(ArchiveRiskLevel value, ArchiveRiskLevel minimum) {
  const order = [
    ArchiveRiskLevel.low,
    ArchiveRiskLevel.medium,
    ArchiveRiskLevel.high,
    ArchiveRiskLevel.unknown,
  ];
  return order.indexOf(value) >= order.indexOf(minimum) ? value : minimum;
}

String _extension(String path) {
  final name = path.replaceAll(r'\', '/').split('/').lastOrNull ?? path;
  final dot = name.lastIndexOf('.');
  return dot <= 0 ? '' : name.substring(dot + 1).toLowerCase();
}

bool _startsWith(List<int> bytes, List<int> signature, {int offset = 0}) {
  if (offset < 0 || bytes.length < offset + signature.length) return false;
  for (var index = 0; index < signature.length; index++) {
    if (bytes[offset + index] != signature[index]) return false;
  }
  return true;
}

String _latin1(Uint8List bytes, int length) => latin1
    .decode(bytes.sublist(0, length < bytes.length ? length : bytes.length));

bool _looksLikeText(Uint8List bytes) {
  if (bytes.isEmpty) return false;
  if (bytes.contains(0)) return false;
  try {
    final text = utf8.decode(bytes, allowMalformed: false);
    var suspicious = 0;
    for (final unit in text.codeUnits) {
      if (unit < 32 && unit != 9 && unit != 10 && unit != 13) suspicious++;
      if (unit == 0x7f) suspicious++;
    }
    return suspicious <= (text.length * 0.01).floor();
  } on FormatException {
    return false;
  }
}

bool _containsAscii(Uint8List bytes, String marker) {
  final needle = latin1.encode(marker);
  final content = _latin1(bytes, bytes.length).toLowerCase();
  return content.contains(marker.toLowerCase()) && needle.isNotEmpty;
}

bool _containsUtf16Le(Uint8List bytes, String marker) {
  final content = _latin1(bytes, bytes.length);
  final encoded = marker.codeUnits;
  for (var offset = 0;
      offset + encoded.length * 2 <= content.length;
      offset += 2) {
    var matches = true;
    for (var index = 0; index < encoded.length; index++) {
      final value = content.codeUnitAt(offset + index * 2) |
          (content.codeUnitAt(offset + index * 2 + 1) << 8);
      if (value != encoded[index]) {
        matches = false;
        break;
      }
    }
    if (matches) return true;
  }
  return false;
}

class _ZipInspection {
  const _ZipInspection({
    required this.names,
    required this.encrypted,
    required this.scanLimited,
  });

  final List<String> names;
  final bool encrypted;
  final bool scanLimited;
}

_ZipInspection _inspectZip(
  Uint8List bytes, {
  required bool prefixTruncated,
}) {
  const localHeader = [0x50, 0x4b, 0x03, 0x04];
  final names = <String>[];
  var offset = 0;
  var encrypted = false;
  var scanLimited = false;
  while (offset + 30 <= bytes.length && names.length < 1024) {
    final next = _indexOfBytes(bytes, localHeader, offset);
    if (next < 0) {
      final atDirectory =
          _startsWith(bytes, [0x50, 0x4b, 0x01, 0x02], offset: offset) ||
              _startsWith(bytes, [0x50, 0x4b, 0x05, 0x06], offset: offset) ||
              _startsWith(bytes, [0x50, 0x4b, 0x06, 0x06], offset: offset);
      scanLimited = prefixTruncated || (offset < bytes.length && !atDirectory);
      break;
    }
    if (next + 30 > bytes.length) {
      scanLimited = true;
      break;
    }
    final data = ByteData.sublistView(bytes);
    final flags = data.getUint16(next + 6, Endian.little);
    encrypted = encrypted || flags & 1 != 0;
    final nameLength = data.getUint16(next + 26, Endian.little);
    final extraLength = data.getUint16(next + 28, Endian.little);
    final compressedSize = data.getUint32(next + 18, Endian.little);
    final nameStart = next + 30;
    final nameEnd = nameStart + nameLength;
    final dataStart = nameEnd + extraLength;
    if (nameEnd > bytes.length || dataStart > bytes.length) break;
    if (nameLength > 0) {
      names.add(
          utf8.decode(bytes.sublist(nameStart, nameEnd), allowMalformed: true));
    }
    // Local sizes are authoritative unless a data descriptor is used. Do not
    // mistake PK-like compressed bytes for another member header.
    // A data descriptor means the next local header cannot be located without
    // scanning compressed bytes. Stop rather than trust PK-like payload bytes.
    if (flags & 8 != 0) {
      scanLimited = true;
      break;
    }
    offset = dataStart + compressedSize;
  }
  if (prefixTruncated && offset >= bytes.length) {
    scanLimited = true;
  }
  return _ZipInspection(
      names: List<String>.unmodifiable(names),
      encrypted: encrypted,
      scanLimited: scanLimited);
}

int _indexOfBytes(Uint8List bytes, List<int> needle, int start) {
  for (var index = start; index + needle.length <= bytes.length; index++) {
    if (_startsWith(bytes, needle, offset: index)) return index;
  }
  return -1;
}
