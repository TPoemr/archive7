import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../../engine/archive_engine.dart';
import '../../engine/archive_service.dart';
import 'archive_text_index.dart';
import 'archive_search_query.dart';
import 'bundled_tool_resolver.dart';

enum ArchiveMatchField { name, content, metadata }

class ArchiveSearchHit {
  final String archivePath;
  final String archiveName;
  final ArchiveEntry entry;
  final ArchiveMatchField field;
  final String snippet;

  const ArchiveSearchHit({
    required this.archivePath,
    required this.archiveName,
    required this.entry,
    required this.field,
    this.snippet = '',
  });
}

class ArchiveSearchReport {
  final List<ArchiveSearchHit> hits;
  final int scannedArchives;
  final int contentEntriesScanned;
  final int indexHits;
  final int reparsedEntries;
  final int indexedArchives;
  final List<String> skipped;
  final List<({String archive, String error})> failures;
  final Duration elapsed;

  const ArchiveSearchReport({
    required this.hits,
    required this.scannedArchives,
    required this.contentEntriesScanned,
    required this.indexHits,
    required this.reparsedEntries,
    required this.indexedArchives,
    required this.skipped,
    required this.failures,
    required this.elapsed,
  });
}

typedef ArchiveSearchProgress = void Function(
  int archivesDone,
  int archivesTotal,
  String currentArchive,
);

/// 归档级全文搜索。
///
/// - 文本/代码：读取完整条目并按 UTF-8/UTF-16 BOM 解码；
/// - PDF：调用 `pdftotext` 提取真实文本层；
/// - DOCX/XLSX/PPTX：读取 OOXML 包中的 XML 正文；
/// - 音视频：用 `ffprobe` 读取容器和标签元数据。
///
/// 没有文本层的扫描版 PDF、加密 OOXML 或超限文件会进入 [Report.skipped]，
/// 不会把“没检索”伪装成“没匹配”。
class ArchiveContentSearchService {
  ArchiveContentSearchService(
    this.service, {
    this.maxFileBytes = 64 * 1024 * 1024,
    this.ocrMaxPages = 20,
    this.ocrLanguages,
    ArchiveTextIndex? textIndex,
  }) : textIndex = textIndex ?? ArchiveTextIndex();

  final ArchiveService service;
  final int maxFileBytes;
  final int ocrMaxPages;

  /// 用户选择的 OCR 语言（逗号/加号分隔）；为 null 时按可用语言自动选择。
  final String? ocrLanguages;
  final ArchiveTextIndex textIndex;

  static const Set<String> textExtensions = {
    'txt',
    'md',
    'markdown',
    'log',
    'json',
    'jsonl',
    'yaml',
    'yml',
    'toml',
    'xml',
    'ini',
    'conf',
    'cfg',
    'properties',
    'csv',
    'tsv',
    'dart',
    'js',
    'mjs',
    'ts',
    'tsx',
    'jsx',
    'py',
    'go',
    'rs',
    'java',
    'kt',
    'kts',
    'c',
    'cc',
    'cpp',
    'h',
    'hpp',
    'cs',
    'swift',
    'sh',
    'bash',
    'zsh',
    'fish',
    'ps1',
    'bat',
    'html',
    'htm',
    'css',
    'scss',
    'sql',
    'vue',
    'svelte',
  };
  static const Set<String> officeExtensions = {'docx', 'xlsx', 'pptx'};

  /// 正文可提取（因而值得预先建索引）的全部扩展名。
  ///
  /// 后台增量索引据此决定“哪些条目该解析”，与 [search] 的判定保持一致，
  /// 避免索引口径与检索口径不同导致命中率下降。
  static Set<String> get indexableExtensions => {
        ...textExtensions,
        ...officeExtensions,
        ...legacyOfficeExtensions,
        ...imageExtensions,
        ...mediaExtensions,
        'pdf',
      };
  static const Set<String> legacyOfficeExtensions = {'doc', 'xls', 'ppt'};
  static const Set<String> imageExtensions = {
    'png',
    'jpg',
    'jpeg',
    'bmp',
    'tif',
    'tiff',
    'webp',
  };
  static const Set<String> mediaExtensions = {
    'mp3',
    'm4a',
    'aac',
    'flac',
    'ogg',
    'opus',
    'wav',
    'wma',
    'mp4',
    'mkv',
    'mov',
    'avi',
    'webm',
    'm4v',
    'flv',
    'wmv',
  };

  Future<ArchiveSearchReport> search({
    required List<String> archivePaths,
    required ArchiveSearchQuery query,
    bool searchContent = true,
    String? password,
    int maxHits = 500,
    ArchiveSearchProgress? onProgress,
  }) async {
    final watch = Stopwatch()..start();
    final hits = <ArchiveSearchHit>[];
    final failures = <({String archive, String error})>[];
    final skipped = <String>[];
    var scannedArchives = 0;
    var contentEntriesScanned = 0;
    var indexHits = 0;
    var reparsedEntries = 0;
    var indexedArchives = 0;
    final keyword = query.keyword.trim().toLowerCase();

    for (var archiveIndex = 0;
        archiveIndex < archivePaths.length;
        archiveIndex++) {
      final archivePath = archivePaths[archiveIndex];
      final archiveName = archivePath.replaceAll('\\', '/').split('/').last;
      onProgress?.call(archiveIndex, archivePaths.length, archiveName);
      final listed =
          await service.listInsideChecked(archivePath, password: password);
      if (listed.failed) {
        failures.add((archive: archiveName, error: listed.error!));
        continue;
      }
      scannedArchives++;
      Map<String, String> cache = {};
      var cacheWritable = false;
      FileStat? stat;
      if (searchContent) {
        try {
          stat = await File(archivePath).stat();
          // 加密归档的内容索引不落盘，避免明文绕过归档密码。
          cacheWritable = (await service.test(archivePath)).success;
          if (cacheWritable) {
            cache = await textIndex.load(archivePath, stat) ?? {};
            indexedArchives++;
          }
        } catch (_) {
          cacheWritable = false;
        }
      }
      var cacheDirty = false;
      for (final entry in listed.data) {
        if (!query.matchesFilters(entry)) continue;
        if (hits.length >= maxHits) break;
        final nameMatches =
            keyword.isEmpty || entry.name.toLowerCase().contains(keyword);
        ArchiveMatchField field =
            nameMatches ? ArchiveMatchField.name : ArchiveMatchField.content;
        var snippet = '';

        if (searchContent && keyword.isNotEmpty) {
          final ext = _extension(entry.name);
          final searchable = textExtensions.contains(ext) ||
              ext == 'pdf' ||
              officeExtensions.contains(ext) ||
              legacyOfficeExtensions.contains(ext) ||
              mediaExtensions.contains(ext) ||
              imageExtensions.contains(ext);
          if (searchable) {
            if (entry.size > maxFileBytes) {
              skipped.add('${entry.path}（${_humanSize(entry.size)}，超过单文件上限）');
            } else {
              contentEntriesScanned++;
              try {
                final key = ArchiveTextIndex.entryKey(
                    entry.path, entry.size, entry.crc);
                String? text = cache[key];
                var metadata = mediaExtensions.contains(ext);
                if (text != null) {
                  indexHits++;
                } else {
                  final extracted = await _extractEntryContent(
                    archivePath,
                    entry,
                    password: password,
                  );
                  if (extracted == null) {
                    if (!nameMatches) continue;
                  } else {
                    text = extracted.text;
                    metadata = extracted.metadata;
                    reparsedEntries++;
                    if (cacheWritable) {
                      cache[key] = _indexableText(text);
                      cacheDirty = true;
                    }
                  }
                }
                if (text != null && text.toLowerCase().contains(keyword)) {
                  field = metadata
                      ? ArchiveMatchField.metadata
                      : ArchiveMatchField.content;
                  snippet = _snippet(text, keyword);
                } else if (!nameMatches) {
                  continue;
                }
              } catch (e) {
                skipped.add('${entry.path}（内容提取失败：$e）');
                if (!nameMatches) continue;
              }
            }
          }
        }

        if (nameMatches || snippet.isNotEmpty) {
          hits.add(ArchiveSearchHit(
            archivePath: archivePath,
            archiveName: archiveName,
            entry: entry,
            field: field,
            snippet: snippet,
          ));
        }
      }
      if (cacheWritable && cacheDirty && stat != null) {
        await textIndex.save(archivePath, stat, cache);
      }
    }
    onProgress?.call(archivePaths.length, archivePaths.length, '');
    watch.stop();
    return ArchiveSearchReport(
      hits: hits,
      scannedArchives: scannedArchives,
      contentEntriesScanned: contentEntriesScanned,
      indexHits: indexHits,
      reparsedEntries: reparsedEntries,
      indexedArchives: indexedArchives,
      skipped: skipped,
      failures: failures,
      elapsed: watch.elapsed,
    );
  }

  /// 供后台索引复用：解析单个条目的正文，返回已按索引上限截断的文本。
  Future<({String text, bool metadata})?> extractForIndex(
    String archivePath,
    ArchiveEntry entry, {
    String? password,
  }) async {
    final extracted =
        await _extractEntryContent(archivePath, entry, password: password);
    if (extracted == null) return null;
    return (text: _indexableText(extracted.text), metadata: extracted.metadata);
  }

  /// 直接提取原始文件的正文或媒体元数据，无需先创建归档条目。
  ///
  /// [name] 用于识别格式；缺省时使用文件名。超过 [maxFileBytes]（缺省取构造器
  /// 配置）或格式不受支持时返回 null。调用方负责管理 [file] 的生命周期。
  Future<({String text, bool metadata})?> extractFile(
    File file, {
    String? name,
    int? maxFileBytes,
  }) async {
    final ext = _extension(name ?? file.uri.pathSegments.last);
    final supported = textExtensions.contains(ext) ||
        ext == 'pdf' ||
        officeExtensions.contains(ext) ||
        legacyOfficeExtensions.contains(ext) ||
        imageExtensions.contains(ext) ||
        mediaExtensions.contains(ext);
    if (!supported) return null;
    if (await file.length() > (maxFileBytes ?? this.maxFileBytes)) return null;

    final path = file.path;
    String text;
    var metadata = false;
    if (textExtensions.contains(ext)) {
      text = await _decodeTextFile(file);
    } else if (ext == 'pdf') {
      text = await _pdfText(path);
      if (text.trim().isEmpty) {
        text = await _ocrPdf(path, maxPages: ocrMaxPages);
      }
    } else if (officeExtensions.contains(ext)) {
      text = await _officeText(path);
    } else if (legacyOfficeExtensions.contains(ext)) {
      text = await _legacyOfficeText(path, ext);
    } else if (imageExtensions.contains(ext)) {
      text = await _ocrImage(path);
    } else if (mediaExtensions.contains(ext)) {
      text = await _mediaMetadata(path);
      metadata = true;
    } else {
      return null;
    }
    if (text.trim().isEmpty &&
        (ext == 'pdf' ||
            officeExtensions.contains(ext) ||
            legacyOfficeExtensions.contains(ext) ||
            imageExtensions.contains(ext))) {
      throw const FormatException('没有可检索的文本层');
    }
    return (text: text, metadata: metadata);
  }

  Future<({String text, bool metadata})?> _extractEntryContent(
    String archivePath,
    ArchiveEntry entry, {
    String? password,
  }) async {
    final temp = await Directory.systemTemp.createTemp('a7_search_');
    try {
      final fileName = entry.name.isEmpty ? 'entry' : entry.name;
      final extracted = '${temp.path}/$fileName';
      if (!await service.extractEntryToFile(
        archivePath,
        entry.path,
        extracted,
        password: password,
      )) {
        return null;
      }
      return await extractFile(File(extracted), name: entry.name);
    } finally {
      try {
        await temp.delete(recursive: true);
      } catch (_) {}
    }
  }

  static String _indexableText(String text) {
    const maxChars = 2000000;
    return text.length <= maxChars ? text : text.substring(0, maxChars);
  }

  static String _extension(String name) {
    final dot = name.lastIndexOf('.');
    return dot >= 0 ? name.substring(dot + 1).toLowerCase() : '';
  }

  static String _humanSize(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(0)} KB';
    }
    return '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
  }

  static String _snippet(String text, String keyword) {
    final normalized = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    final index = normalized.toLowerCase().indexOf(keyword);
    if (index < 0) {
      return normalized.substring(0, normalized.length.clamp(0, 160).toInt());
    }
    final start = (index - 60).clamp(0, normalized.length).toInt();
    final end =
        (index + keyword.length + 100).clamp(0, normalized.length).toInt();
    return '${start > 0 ? '…' : ''}'
        '${normalized.substring(start, end)}'
        '${end < normalized.length ? '…' : ''}';
  }

  static Future<String> _decodeTextFile(File file) async {
    final bytes = await file.readAsBytes();
    if (bytes.length >= 2 && bytes[0] == 0xFF && bytes[1] == 0xFE) {
      return _decodeUtf16(bytes.sublist(2), littleEndian: true);
    }
    if (bytes.length >= 2 && bytes[0] == 0xFE && bytes[1] == 0xFF) {
      return _decodeUtf16(bytes.sublist(2), littleEndian: false);
    }
    return utf8.decode(bytes, allowMalformed: true);
  }

  static String _decodeUtf16(List<int> bytes, {required bool littleEndian}) {
    final units = <int>[];
    for (var i = 0; i + 1 < bytes.length; i += 2) {
      units.add(littleEndian
          ? bytes[i] | (bytes[i + 1] << 8)
          : (bytes[i] << 8) | bytes[i + 1]);
    }
    return String.fromCharCodes(units);
  }

  static Future<String> _pdfText(String path) async {
    final executable = BundledToolResolver.execute('pdftotext');
    if (executable == null) return '';
    final result = await Process.run(
      executable,
      ['-layout', path, '-'],
      environment: BundledToolResolver.processEnvironment(tool: 'pdftotext'),
    );
    if (result.exitCode != 0) return '';
    return '${result.stdout}';
  }

  Future<String> _ocrPdf(String path, {int maxPages = 20}) async {
    final pdftoppm = BundledToolResolver.execute('pdftoppm');
    final tesseract = BundledToolResolver.execute('tesseract');
    if (pdftoppm == null || tesseract == null) return '';
    final temp = await Directory.systemTemp.createTemp('a7_ocr_pdf_');
    try {
      final prefix = '${temp.path}/page';
      final convert = await Process.run(
        pdftoppm,
        ['-jpeg', '-r', '150', '-f', '1', '-l', '$maxPages', path, prefix],
        environment: BundledToolResolver.processEnvironment(tool: 'pdftoppm'),
      );
      if (convert.exitCode != 0) return '';
      final pages = await temp
          .list()
          .where((e) => e is File && e.path.endsWith('.jpg'))
          .cast<File>()
          .toList();
      pages.sort((a, b) => a.path.compareTo(b.path));
      final text = StringBuffer();
      for (final page in pages) {
        final recognized = await _ocrImage(page.path, tesseract: tesseract);
        if (recognized.trim().isNotEmpty) {
          text
            ..writeln(recognized)
            ..writeln();
        }
      }
      return text.toString();
    } finally {
      try {
        await temp.delete(recursive: true);
      } catch (_) {}
    }
  }

  Future<String> _ocrImage(
    String path, {
    String? tesseract,
  }) async {
    final executable = tesseract ?? BundledToolResolver.execute('tesseract');
    if (executable == null) return '';
    final language = BundledToolResolver.resolveOcrLanguages(ocrLanguages);
    // 按需下载模式下可能一个语言包都没有：不调用 tesseract（必然失败），
    // 直接返回空，由上层「没有可检索的文本层」统一提示并引导下载。
    if (language.trim().isEmpty) return '';
    final args = <String>[
      path,
      'stdout',
      '-l',
      language,
    ];
    final data = BundledToolResolver.tessdataDir;
    if (data != null) args.addAll(['--tessdata-dir', data]);
    final result = await Process.run(
      executable,
      args,
      environment: BundledToolResolver.processEnvironment(tool: 'tesseract'),
    );
    if (result.exitCode != 0) return '';
    return '${result.stdout}';
  }

  static Future<String> _legacyOfficeText(String path, String ext) async {
    final executable = switch (ext) {
      'doc' => BundledToolResolver.execute('catdoc') ??
          BundledToolResolver.execute('antiword'),
      'xls' => BundledToolResolver.execute('xls2csv'),
      'ppt' => BundledToolResolver.execute('catppt'),
      _ => null,
    };
    if (executable == null) {
      throw FormatException('未检测到 .$ext 的旧版 Office 文本提取工具');
    }
    final result = await Process.run(
      executable,
      [path],
      environment: BundledToolResolver.processEnvironment(),
    );
    if (result.exitCode != 0) return '';
    return '${result.stdout}';
  }

  /// 直接解析 OOXML 包的正文与元数据（测试可见）。
  @visibleForTesting
  static Future<String> officeTextOf(String path) => _officeText(path);

  static Future<String> _officeText(String path) async {
    final sevenZip = await _resolveSevenZip();
    if (sevenZip == null) return '';
    final temp = await Directory.systemTemp.createTemp('a7_office_');
    try {
      final result = await Process.run(
        sevenZip,
        ['x', '-y', '-o${temp.path}', path],
      );
      if (result.exitCode != 0) return '';
      final out = StringBuffer();
      final files = <File>[];
      await for (final entity in temp.list(recursive: true)) {
        if (entity is File) files.add(entity);
      }
      // 只取包内相对路径：绝对路径含随机临时目录名，若直接参与匹配，
      // 目录名里出现 `media`、`chart` 等字样会造成误判（也依赖随机串）。
      String lowerOf(File f) {
        var rel = f.path;
        final root = temp.path;
        if (rel.startsWith(root)) rel = rel.substring(root.length);
        return rel.toLowerCase().replaceAll('\\', '/');
      }

      // 1) 文档属性（标题/作者/主题/关键词/公司）：这些是用户最常搜的元数据。
      for (final f in files) {
        final lower = lowerOf(f);
        if (!lower.contains('/docprops/')) continue;
        if (!(lower.endsWith('core.xml') || lower.endsWith('app.xml'))) {
          continue;
        }
        final props = _officeDocumentProps(
          await f.readAsString(),
          isAppXml: lower.endsWith('app.xml'),
        );
        if (props.isNotEmpty) {
          out
            ..writeln(props)
            ..writeln();
        }
      }

      // 2) 正文 XML（word/xl/ppt 下的 .xml）。
      for (final f in files) {
        final lower = lowerOf(f);
        if (!lower.endsWith('.xml')) continue;
        if (!(lower.contains('/word/') ||
            lower.contains('/xl/') ||
            lower.contains('/ppt/'))) {
          continue;
        }
        final xml = await f.readAsString();
        // 图表、公式、备注单独提取，避免被 _stripXml 揉成一团。
        if (lower.contains('/charts/') || lower.contains('/chart')) {
          final chart = _officeChartText(xml);
          if (chart.isNotEmpty) {
            out
              ..writeln('【图表】$chart')
              ..writeln();
            continue;
          }
        }
        // 备注滑片与批注：路径已统一小写，匹配必须用小写字面量
        //（`notesSlide` / `comments` 的驼峰写法在小写路径上永不命中）。
        if (lower.contains('notesslide') || lower.contains('comments')) {
          final notes = _stripXml(xml).trim();
          if (notes.isNotEmpty) {
            out
              ..writeln('【备注】$notes')
              ..writeln();
            continue;
          }
        }
        final body = _stripXml(xml);
        final formulas = _officeFormulas(xml);
        out
          ..writeln(body)
          ..writeln();
        if (formulas.isNotEmpty) {
          out
            ..writeln('【公式】${formulas.join(' ; ')}')
            ..writeln();
        }
      }

      // 3) 嵌入媒体：只取尺寸/时长/标签这类元数据，不读像素数据。
      final mediaLines = <String>[];
      for (final f in files) {
        final lower = lowerOf(f);
        final isImage = lower.contains('/media/') &&
            RegExp(r'\.(png|jpe?g|gif|bmp|tiff?|webp)$').hasMatch(lower);
        final isAv = lower.contains('/media/') &&
            RegExp(r'\.(mp4|m4a|mp3|wav|avi|mov|mkv|wmv)$').hasMatch(lower);
        if (!isImage && !isAv) continue;
        final name = f.uri.pathSegments.last;
        final meta = isImage
            ? await _embeddedImageMeta(f.path)
            : await _mediaMetadata(f.path);
        if (meta.trim().isEmpty) {
          mediaLines.add(name);
        } else {
          mediaLines.add('$name：${meta.trim()}');
        }
      }
      if (mediaLines.isNotEmpty) {
        out
          ..writeln('【嵌入媒体】')
          ..writeln(mediaLines.join('\n'))
          ..writeln();
      }
      return out.toString();
    } finally {
      try {
        await temp.delete(recursive: true);
      } catch (_) {}
    }
  }

  /// 解析 docProps/core.xml 与 app.xml 中的可见文档属性。
  static String _officeDocumentProps(String xml, {required bool isAppXml}) {
    final buffer = StringBuffer();
    void take(String tag, String label) {
      final v = _xmlTagText(xml, tag);
      if (v.isNotEmpty) buffer.write('$label：$v　');
    }

    if (isAppXml) {
      take('Company', '公司');
      take('Application', '应用');
      take('AppVersion', '版本');
    } else {
      take('dc:title', '标题');
      take('dc:creator', '作者');
      take('cp:lastModifiedBy', '最后修改人');
      take('dc:subject', '主题');
      take('cp:keywords', '关键词');
      take('dc:description', '描述');
      take('cp:category', '分类');
    }
    return buffer.toString().trim();
  }

  /// 取单个 XML 标签的文本值（含 CDATA 与实体反转义）。
  static String _xmlTagText(String xml, String tag) {
    final escaped = RegExp.escape(tag);
    final m = RegExp('<$escaped[^>]*>([\\s\\S]*?)</$escaped>').firstMatch(xml);
    if (m == null) return '';
    var v = m.group(1) ?? '';
    v = v.replaceAll(RegExp(r'<!\[CDATA\['), '');
    v = v.replaceAll(RegExp(r'\]\]>'), '');
    return _unescapeXml(v).trim();
  }

  /// 提取 Office 图表文本：标题、系列名、轴标题。
  static String _officeChartText(String xml) {
    final parts = <String>[];
    // c:v 中的标题/系列名；a:t 中的富文本标题。
    for (final m in RegExp(r'<c:v[^>]*>([^<]*)</c:v>').allMatches(xml)) {
      final v = _unescapeXml(m.group(1) ?? '').trim();
      if (v.isNotEmpty && !parts.contains(v)) parts.add(v);
    }
    for (final m in RegExp(r'<a:t[^>]*>([^<]*)</a:t>').allMatches(xml)) {
      final v = _unescapeXml(m.group(1) ?? '').trim();
      if (v.isNotEmpty && !parts.contains(v)) parts.add(v);
    }
    return parts.join(' · ');
  }

  /// 提取 Excel/Word 公式：f 标签内容（xlsx）与 OMML 中的 m:t。
  static List<String> _officeFormulas(String xml) {
    final out = <String>[];
    for (final m in RegExp(r'<f[^>]*>([^<]+)</f>').allMatches(xml)) {
      final v = _unescapeXml(m.group(1) ?? '').trim();
      if (v.isNotEmpty && !out.contains(v)) out.add(v);
    }
    for (final m in RegExp(r'<m:t[^>]*>([^<]+)</m:t>').allMatches(xml)) {
      final v = _unescapeXml(m.group(1) ?? '').trim();
      if (v.isNotEmpty && !out.contains(v)) out.add(v);
    }
    return out;
  }

  static String _unescapeXml(String s) => s
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&apos;', "'")
      .replaceAll('&amp;', '&');

  /// 读取嵌入图片的格式与像素尺寸（不解码像素数据）。
  static Future<String> _embeddedImageMeta(String path) async {
    try {
      final bytes = await File(path).readAsBytes();
      if (bytes.length < 2) return '';
      // PNG：宽高位于 IHDR，偏移 16..24，大端。
      if (bytes.length >= 24 &&
          bytes[0] == 0x89 &&
          bytes[1] == 0x50 &&
          bytes[2] == 0x4E &&
          bytes[3] == 0x47) {
        final w = (bytes[16] << 24) |
            (bytes[17] << 16) |
            (bytes[18] << 8) |
            bytes[19];
        final h = (bytes[20] << 24) |
            (bytes[21] << 16) |
            (bytes[22] << 8) |
            bytes[23];
        return 'PNG ${w}x$h';
      }
      // JPEG：扫描 SOF0/SOF2 段取宽高。
      if (bytes[0] == 0xFF && bytes[1] == 0xD8) {
        var i = 2;
        while (i + 9 < bytes.length) {
          if (bytes[i] != 0xFF) {
            i++;
            continue;
          }
          final marker = bytes[i + 1];
          if (marker == 0xC0 || marker == 0xC1 || marker == 0xC2) {
            final h = (bytes[i + 5] << 8) | bytes[i + 6];
            final w = (bytes[i + 7] << 8) | bytes[i + 8];
            return 'JPEG ${w}x$h';
          }
          final len = (bytes[i + 2] << 8) | bytes[i + 3];
          if (len <= 0) break;
          i += 2 + len;
        }
        return 'JPEG';
      }
      // GIF：逻辑屏宽高位于偏移 6..10，小端。
      if (bytes.length >= 10 &&
          bytes[0] == 0x47 &&
          bytes[1] == 0x49 &&
          bytes[2] == 0x46) {
        final w = bytes[6] | (bytes[7] << 8);
        final h = bytes[8] | (bytes[9] << 8);
        return 'GIF ${w}x$h';
      }
      return '';
    } catch (_) {
      return '';
    }
  }

  static String _stripXml(String xml) => xml
      .replaceAll(RegExp(r'<[^>]+>'), ' ')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&amp;', '&')
      .replaceAll('&quot;', '"')
      .replaceAll('&apos;', "'");

  static Future<String> _mediaMetadata(String path) async {
    final executable = BundledToolResolver.execute('ffprobe');
    if (executable == null) return '';
    final result = await Process.run(
      executable,
      [
        '-v',
        'quiet',
        '-print_format',
        'json',
        '-show_format',
        '-show_streams',
        path,
      ],
    );
    if (result.exitCode != 0) return '';
    return '${result.stdout}';
  }

  static Future<String?> _resolveSevenZip() async {
    final explicit = Platform.environment['A7_7ZIP_PATH'] ??
        Platform.environment['SEVEN_ZIP_PATH'];
    if (explicit != null && await File(explicit).exists()) return explicit;
    for (final path in const [
      '/usr/bin/7zz',
      '/usr/local/bin/7zz',
      '/usr/bin/7z',
      '/usr/bin/7za',
    ]) {
      if (await File(path).exists()) return path;
    }
    for (final command in const ['7zz', '7z', '7za']) {
      final resolved = BundledToolResolver.execute(command);
      if (resolved != null) return resolved;
      try {
        final result = await Process.run('which', [command]);
        final path = '${result.stdout}'.trim();
        if (result.exitCode == 0 && path.isNotEmpty) return path;
      } catch (_) {}
    }
    return null;
  }
}
