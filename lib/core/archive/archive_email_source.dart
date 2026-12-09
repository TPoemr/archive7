import 'dart:convert';
import 'dart:io';
import 'dart:typed_data' show BytesBuilder;

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../search/bundled_tool_resolver.dart';

class ParsedEmailAttachment {
  const ParsedEmailAttachment({
    required this.filename,
    required this.mime,
    required this.bytes,
  });

  final String filename;
  final String mime;
  final List<int> bytes;
}

class ParsedEmail {
  const ParsedEmail({
    required this.subject,
    required this.from,
    required this.to,
    required this.date,
    required this.messageId,
    required this.body,
    required this.attachments,
    required this.warnings,
  });

  final String subject;
  final String from;
  final String to;
  final String date;
  final String messageId;
  final String body;
  final List<ParsedEmailAttachment> attachments;
  final List<String> warnings;
}

class ArchiveEmailSource {
  ArchiveEmailSource({
    this.maxMessageBytes = 32 * 1024 * 1024,
    this.maxAttachmentBytes = 128 * 1024 * 1024,
    this.maxAttachments = 200,
  });

  final int maxMessageBytes;
  final int maxAttachmentBytes;
  final int maxAttachments;

  Future<ParsedEmail> parse(File file) async {
    final type = await FileSystemEntity.type(file.path, followLinks: false);
    if (type != FileSystemEntityType.file) {
      throw const FileSystemException('Email source must be a regular file');
    }
    final bytes = await _readBounded(file);
    final separator = _headerEnd(bytes);
    if (separator < 0) {
      throw const FormatException('Email headers are incomplete');
    }
    final headers = _parseHeaders(latin1.decode(bytes.sublist(0, separator)));
    final root = _MimePart(
      headers: headers,
      body: bytes.sublist(separator),
    );
    final warnings = <String>[];
    final attachments = <ParsedEmailAttachment>[];
    var attachmentBytes = 0;
    String? plainText;
    String? htmlText;
    var visited = 0;
    late Future<void> Function(_MimePart, int) visit;
    visit = (part, depth) async {
      if (++visited > 500) {
        throw const FormatException('Email MIME structure is too complex');
      }
      final mime = part.mime.toLowerCase();
      final filename = part.filename;
      final disposition = part.disposition.toLowerCase();
      if (mime == 'message/rfc822') {
        if (attachments.length >= maxAttachments) {
          throw const FormatException('Email has too many attachments');
        }
        final decoded = _decodeAttachment(part, maxAttachmentBytes);
        attachmentBytes += decoded.length;
        if (attachmentBytes > 256 * 1024 * 1024) {
          throw const FormatException(
              'Email attachments exceed the 256 MiB safety limit');
        }
        attachments.add(ParsedEmailAttachment(
          filename: _safeFilename(
              filename ?? 'attached-message-${attachments.length + 1}.eml'),
          mime: mime,
          bytes: decoded,
        ));
        await _walk(_parseMessage(decoded), depth + 1, visit);
      } else if (filename != null || disposition == 'attachment') {
        if (attachments.length >= maxAttachments) {
          throw const FormatException('Email has too many attachments');
        }
        final decoded = _decodeAttachment(part, maxAttachmentBytes);
        attachmentBytes += decoded.length;
        if (attachmentBytes > 256 * 1024 * 1024) {
          throw const FormatException(
              'Email attachments exceed the 256 MiB safety limit');
        }
        attachments.add(ParsedEmailAttachment(
          filename:
              _safeFilename(filename ?? 'attachment-${attachments.length + 1}'),
          mime: mime,
          bytes: decoded,
        ));
      } else if (mime == 'text/plain' && plainText == null) {
        plainText = await _decodeText(
            _decodeTransfer(part.body, part.transferEncoding), part.charset);
      } else if (mime == 'text/html' && htmlText == null) {
        htmlText = await _decodeText(
            _decodeTransfer(part.body, part.transferEncoding), part.charset);
      }
    };
    await _walk(root, 0, visit);
    final body = plainText?.trim().isNotEmpty == true
        ? plainText!.trim()
        : _htmlToText(htmlText ?? '');
    if (body.isEmpty && attachments.isEmpty) {
      throw const FormatException(
          'Email contains no readable body or attachments');
    }
    if (plainText == null && htmlText != null) {
      warnings.add(
          'HTML body converted to searchable text; original MIME retained');
    }
    return ParsedEmail(
      subject: _header(headers, 'subject'),
      from: _header(headers, 'from'),
      to: _header(headers, 'to'),
      date: _header(headers, 'date'),
      messageId: _header(headers, 'message-id'),
      body: body,
      attachments: List.unmodifiable(attachments),
      warnings: List.unmodifiable(warnings),
    );
  }

  Future<List<int>> _readBounded(File file) async {
    if (await file.length() > maxMessageBytes) {
      throw const FormatException('Email exceeds the 32 MiB safety limit');
    }
    final output = BytesBuilder(copy: false);
    var length = 0;
    await for (final chunk in file.openRead()) {
      length += chunk.length;
      if (length > maxMessageBytes) {
        throw const FormatException('Email exceeds the 32 MiB safety limit');
      }
      output.add(chunk);
    }
    return output.takeBytes();
  }

  Future<void> _walk(
    _MimePart part,
    int depth,
    Future<void> Function(_MimePart, int) visit,
  ) async {
    if (depth > 20) {
      throw const FormatException('Email MIME nesting is too deep');
    }
    await visit(part, depth);
    if (!part.mime.startsWith('multipart/')) return;
    final boundary = part.parameters['boundary'];
    if (boundary == null || boundary.isEmpty) {
      throw const FormatException('Multipart email has no boundary');
    }
    for (final child in _multipartChildren(part.body, boundary)) {
      await _walk(child, depth + 1, visit);
    }
  }

  Future<String> _decodeText(List<int> bytes, String charset) async {
    final normalized = charset.toLowerCase().replaceAll('_', '-');
    if (normalized.isEmpty ||
        normalized == 'utf-8' ||
        normalized == 'utf8' ||
        normalized == 'us-ascii') {
      try {
        return utf8.decode(bytes);
      } on FormatException {
        return latin1.decode(bytes);
      }
    }
    if (normalized == 'iso-8859-1' || normalized == 'latin1') {
      return latin1.decode(bytes);
    }
    final iconv = BundledToolResolver.execute('iconv');
    if (iconv == null || !RegExp(r'^[a-z0-9._:-]+$').hasMatch(normalized)) {
      return latin1.decode(bytes);
    }
    final temporaryDirectory =
        await Directory.systemTemp.createTemp('a7-mail-charset-');
    final temporary = File(p.join(temporaryDirectory.path, 'text.bin'));
    try {
      await temporary.writeAsBytes(bytes);
      final result = await Process.run(
        iconv,
        ['-f', normalized, '-t', 'UTF-8', temporary.path],
        environment: BundledToolResolver.processEnvironment(),
      );
      if (result.exitCode == 0) return utf8.decode(result.stdout as List<int>);
      return latin1.decode(bytes);
    } finally {
      await temporaryDirectory.delete(recursive: true);
    }
  }

  List<int> _decodeAttachment(_MimePart part, int maximumBytes) {
    if (part.body.length > maximumBytes * 2) {
      throw const FormatException('Email attachment exceeds the safety limit');
    }
    final decoded = _decodeTransfer(part.body, part.transferEncoding);
    if (decoded.length > maximumBytes) {
      throw const FormatException('Email attachment exceeds the safety limit');
    }
    return decoded;
  }

  static _MimePart _parseMessage(List<int> bytes) {
    final separator = _headerEnd(bytes);
    if (separator < 0) {
      throw const FormatException('Embedded email headers are incomplete');
    }
    return _MimePart(
      headers: _parseHeaders(latin1.decode(bytes.sublist(0, separator))),
      body: bytes.sublist(separator),
    );
  }

  static List<_MimePart> _multipartChildren(List<int> body, String boundary) {
    final marker = utf8.encode('--$boundary');
    final closing = utf8.encode('--$boundary--');
    final children = <_MimePart>[];
    int? partStart;
    var lineStart = 0;
    while (lineStart <= body.length) {
      var lineEnd = lineStart;
      while (lineEnd < body.length && body[lineEnd] != 10) {
        lineEnd++;
      }
      var contentEnd = lineEnd;
      if (contentEnd > lineStart && body[contentEnd - 1] == 13) {
        contentEnd--;
      }
      final length = contentEnd - lineStart;
      final isMarker = length == marker.length &&
          _bytesEqual(body, lineStart, marker, 0, marker.length);
      final isClosing = length == closing.length &&
          _bytesEqual(body, lineStart, closing, 0, closing.length);
      if (isMarker || isClosing) {
        if (partStart != null) {
          if (children.length >= 500) {
            throw const FormatException('Email MIME structure is too complex');
          }
          var partEnd = lineStart;
          if (partEnd > partStart && body[partEnd - 1] == 10) {
            partEnd--;
            if (partEnd > partStart && body[partEnd - 1] == 13) {
              partEnd--;
            }
          }
          children.add(_parsePart(body.sublist(partStart, partEnd)));
        }
        if (isClosing) break;
        partStart = lineEnd < body.length ? lineEnd + 1 : lineEnd;
      }
      if (lineEnd >= body.length) break;
      lineStart = lineEnd + 1;
    }
    if (children.isEmpty) {
      throw const FormatException('Multipart email boundary not found');
    }
    return children;
  }

  static bool _bytesEqual(List<int> source, int sourceStart, List<int> expected,
      int expectedStart, int length) {
    if (sourceStart + length > source.length) {
      return false;
    }
    for (var index = 0; index < length; index++) {
      if (source[sourceStart + index] != expected[expectedStart + index]) {
        return false;
      }
    }
    return true;
  }

  static _MimePart _parsePart(List<int> bytes) {
    final separator = _headerEnd(bytes);
    if (separator < 0) {
      throw const FormatException('MIME part headers are incomplete');
    }
    return _MimePart(
      headers: _parseHeaders(latin1.decode(bytes.sublist(0, separator))),
      body: bytes.sublist(separator),
    );
  }

  static int _headerEnd(List<int> bytes) {
    for (var index = 0; index + 3 < bytes.length; index++) {
      if (bytes[index] == 13 &&
          bytes[index + 1] == 10 &&
          bytes[index + 2] == 13 &&
          bytes[index + 3] == 10) {
        return index + 4;
      }
      if (bytes[index] == 10 && bytes[index + 1] == 10) return index + 2;
    }
    return -1;
  }

  static Map<String, List<String>> _parseHeaders(String text) {
    final headers = <String, List<String>>{};
    String? current;
    for (final line in const LineSplitter().convert(text)) {
      if ((line.startsWith(' ') || line.startsWith('\t')) && current != null) {
        headers[current]!.add(line.trim());
      } else {
        final colon = line.indexOf(':');
        if (colon <= 0) continue;
        current = line.substring(0, colon).trim().toLowerCase();
        headers
            .putIfAbsent(current, () => [])
            .add(line.substring(colon + 1).trim());
      }
    }
    return headers;
  }

  static String _header(Map<String, List<String>> headers, String name) {
    final values = headers[name];
    if (values == null || values.isEmpty) return '';
    return _decodeEncodedWords(values.join(' ').trim());
  }

  static String _decodeEncodedWords(String value) {
    final pattern = RegExp(r'=\?([^?]+)\?([bBqQ])\?([^?]*)\?=');
    return value.replaceAllMapped(pattern, (match) {
      try {
        final charset = match.group(1)!;
        final encoding = match.group(2)!.toLowerCase();
        final encoded = match.group(3)!;
        final bytes = encoding == 'b'
            ? base64.decode(encoded)
            : _decodeQuotedPrintable(encoded.replaceAll('_', ' '));
        if (charset.toLowerCase() == 'utf-8') return utf8.decode(bytes);
        if (charset.toLowerCase() == 'iso-8859-1') return latin1.decode(bytes);
        return utf8.decode(bytes, allowMalformed: true);
      } on FormatException {
        return match.group(0)!;
      }
    });
  }

  static List<int> _decodeTransfer(List<int> bytes, String encoding) {
    switch (encoding.toLowerCase()) {
      case 'base64':
        return base64
            .decode(latin1.decode(bytes).replaceAll(RegExp(r'\s+'), ''));
      case 'quoted-printable':
        return _decodeQuotedPrintable(latin1.decode(bytes));
      default:
        return bytes;
    }
  }

  static List<int> _decodeQuotedPrintable(String value) {
    final output = BytesBuilder(copy: false);
    final text = value.replaceAll('=\r\n', '').replaceAll('=\n', '');
    for (var index = 0; index < text.length; index++) {
      if (text[index] == '=' && index + 2 < text.length) {
        final pair = text.substring(index + 1, index + 3);
        final decoded = int.tryParse(pair, radix: 16);
        if (decoded != null) {
          output.addByte(decoded);
          index += 2;
          continue;
        }
      }
      output.addByte(text.codeUnitAt(index));
    }
    return output.takeBytes();
  }

  static String _htmlToText(String html) {
    return html
        .replaceAll(
            RegExp(r'<(script|style)\b[^>]*>.*?</\1>', dotAll: true), '')
        .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n')
        .replaceAll(RegExp(r'</p\s*>', caseSensitive: false), '\n')
        .replaceAll(RegExp(r'<[^>]+>'), '')
        .replaceAll('&nbsp;', ' ')
        .replaceAll('&amp;', '&')
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&quot;', '"')
        .replaceAll('&#39;', "'")
        .trim();
  }

  static String _safeFilename(String value) {
    final name = p.basename(value.replaceAll('\\', '/')).trim();
    final safe = name.replaceAll(RegExp(r'[\x00-\x1f<>:"|?*]'), '_');
    return safe.isEmpty || safe == '.' || safe == '..'
        ? 'attachment.bin'
        : safe;
  }

  static String hashBytes(List<int> bytes) => sha256.convert(bytes).toString();
}

class _MimePart {
  _MimePart({required this.headers, required this.body});

  final Map<String, List<String>> headers;
  final List<int> body;

  String get rawContentType => _joined('content-type');
  String get mime => rawContentType.split(';').first.trim().toLowerCase();
  String get charset => parameters['charset'] ?? 'utf-8';
  String get transferEncoding =>
      _joined('content-transfer-encoding').toLowerCase();
  String get disposition => _joined('content-disposition').toLowerCase();
  String? get filename {
    final disposition = _joined('content-disposition');
    final parameters = _parameters(disposition);
    final name = parameters['filename'] ??
        parameters['filename*'] ??
        _parameters(rawContentType)['name'];
    if (name == null) return null;
    if (parameters.containsKey('filename*')) {
      final parts = name.split("''");
      final encoded = parts.length == 2 ? parts[1] : name;
      try {
        return Uri.decodeComponent(encoded);
      } on ArgumentError {
        return name;
      }
    }
    return ArchiveEmailSource._decodeEncodedWords(name);
  }

  Map<String, String> get parameters => _parameters(rawContentType);

  String _joined(String name) => (headers[name] ?? const <String>[]).join(' ');

  static Map<String, String> _parameters(String value) {
    final result = <String, String>{};
    final pattern = RegExp(r''';\s*([^=;\s]+)\s*=\s*(?:"([^"]*)"|([^;\s]+))''');
    for (final match in pattern.allMatches(value)) {
      result[match.group(1)!.toLowerCase()] = match.group(2) ?? match.group(3)!;
    }
    return result;
  }
}
