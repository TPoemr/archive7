import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;

import '../crypto/a7_digest.dart';
import '../state/models.dart';

/// 在线预设市场的一次加载结果。
class MarketSnapshot {
  const MarketSnapshot({
    required this.entries,
    required this.categories,
    required this.schemaVersion,
    required this.publisher,
    required this.fetchedAt,
    this.signatureStatus = MarketSignatureStatus.unsigned,
    this.warnings = const [],
  });

  final List<MarketEntry> entries;

  /// 分类 id → 显示名。
  final Map<String, String> categories;
  final int schemaVersion;

  /// 发布者标识（市场维护方自述，不等于已验证身份）。
  final String publisher;
  final DateTime fetchedAt;

  /// 索引签名校验结果。
  final MarketSignatureStatus signatureStatus;

  /// 加载过程中的非致命问题（被跳过的条目、未知字段等）。
  final List<String> warnings;

  int get total => entries.length;

  /// 按分类统计条目数。
  Map<String, int> get countsByCategory {
    final out = <String, int>{};
    for (final e in entries) {
      out[e.category] = (out[e.category] ?? 0) + 1;
    }
    return out;
  }

  /// 关键词与分类筛选。关键词匹配名称、描述与标签（不区分大小写）。
  List<MarketEntry> filter({String keyword = '', String category = ''}) {
    final kw = keyword.trim().toLowerCase();
    return entries.where((e) {
      if (category.isNotEmpty && e.category != category) return false;
      if (kw.isEmpty) return true;
      if (e.name.toLowerCase().contains(kw)) return true;
      if (e.description.toLowerCase().contains(kw)) return true;
      return e.tags.any((t) => t.toLowerCase().contains(kw));
    }).toList();
  }
}

/// 索引签名状态。
enum MarketSignatureStatus {
  /// 索引未提供签名。
  unsigned,

  /// 提供了签名且校验通过。
  verified,

  /// 提供了签名但校验失败——此类结果不得自动应用。
  invalid,
}

/// 市场中的一个预设条目。
class MarketEntry {
  const MarketEntry({
    required this.id,
    required this.preset,
    required this.category,
    required this.version,
    this.author = '',
    this.homepage = '',
    this.license = '',
    this.downloads = 0,
    this.rating = 0,
    this.requiresFormats = const [],
  });

  /// 市场内唯一标识；用于去重与安装状态判定。
  final String id;
  final Preset preset;
  final String category;

  /// 条目自身版本，用于「有更新」提示。
  final String version;
  final String author;
  final String homepage;
  final String license;

  /// 市场自述的下载量。**不是**应用本地统计，UI 需如实标注来源。
  final int downloads;

  /// 市场自述的平均评分（0–5）。
  final double rating;

  /// 该预设要求后端支持的格式；为空表示无要求。
  final List<String> requiresFormats;

  /// 展示用转发属性，避免调用方到处写 `entry.preset.name`。
  String get name => preset.name;
  String get description => preset.desc;
  List<String> get tags => preset.tags;

  /// 是否被本机后端支持。
  bool supportedBy(Set<String> availableFormats) {
    if (availableFormats.isEmpty) return true;
    if (!availableFormats.contains(preset.fmt)) return false;
    if (requiresFormats.isEmpty) return true;
    return requiresFormats.every(availableFormats.contains);
  }
}

/// 在线预设市场客户端。
///
/// 支持两种索引格式，自动识别：
/// 1. **扁平数组**（旧格式）：`[{name, format, level, ...}]`
/// 2. **市场对象**（新格式）：`{schema, publisher, categories, presets: [...]}`
///
/// 安全约束：
/// - 只接受 HTTP(S)"；
/// - 条目级校验失败会被跳过并记入 warnings，**不静默丢弃整份索引**；
/// - 若索引带 `signature` 字段，校验失败会把整份快照标记为
///   [MarketSignatureStatus.invalid]，调用方应拒绝应用。
class PresetRepository {
  const PresetRepository({this.client});

  final http.Client? client;

  /// 当前支持的最高索引 schema 版本。
  static const int currentSchema = 2;

  /// 完整索引允许的最大体积，防止恶意超大响应耗尽内存。
  static const int maxIndexBytes = 4 * 1024 * 1024;

  /// 单份索引最多接受的条目数。
  static const int maxEntries = 500;

  Future<MarketSnapshot> fetchSnapshot(String rawUrl) async {
    final uri = Uri.tryParse(rawUrl.trim());
    if (uri == null || !uri.hasScheme || !uri.hasAuthority) {
      throw const FormatException('请输入完整的 HTTP(S) 预设市场地址');
    }
    if (uri.scheme != 'https' && uri.scheme != 'http') {
      throw const FormatException('预设市场地址必须使用 HTTP(S)');
    }
    final c = client ?? http.Client();
    try {
      final response = await c.get(uri).timeout(const Duration(seconds: 15));
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw FormatException('预设市场返回 HTTP ${response.statusCode}');
      }
      final bodyBytes = response.bodyBytes;
      if (bodyBytes.length > maxIndexBytes) {
        throw FormatException(
          '预设市场索引过大（${bodyBytes.length} 字节，上限 $maxIndexBytes）',
        );
      }
      return decodeSnapshot(response.body);
    } finally {
      if (client == null) c.close();
    }
  }

  /// 旧接口：只返回预设列表，便于既有调用点平滑过渡。
  Future<List<Preset>> fetch(String rawUrl) async {
    final snapshot = await fetchSnapshot(rawUrl);
    return snapshot.entries.map((e) => e.preset).toList();
  }

  static MarketSnapshot decodeSnapshot(String raw) {
    final data = jsonDecode(raw);
    final warnings = <String>[];

    // 扁平数组：旧格式，按「未分类」处理。
    if (data is List) {
      final entries = _entriesFromList(data, warnings);
      if (entries.isEmpty) {
        throw const FormatException('预设市场中没有有效条目');
      }
      return MarketSnapshot(
        entries: entries,
        categories: const {},
        schemaVersion: 1,
        publisher: '',
        fetchedAt: DateTime.now(),
        warnings: warnings,
      );
    }

    if (data is! Map) {
      throw const FormatException('预设市场索引必须是 JSON 对象或数组');
    }

    final schema = int.tryParse('${data['schema'] ?? 1}') ?? 1;
    if (schema > currentSchema) {
      throw FormatException(
        '索引 schema 版本 $schema 高于本应用支持的 $currentSchema，请升级应用',
      );
    }

    final rawCategories = data['categories'];
    final categories = <String, String>{};
    if (rawCategories is Map) {
      for (final e in rawCategories.entries) {
        final label = e.value?.toString().trim() ?? '';
        if (label.isNotEmpty) categories[e.key.toString()] = label;
      }
    } else if (rawCategories is List) {
      for (final item in rawCategories) {
        if (item is Map) {
          final id = item['id']?.toString().trim() ?? '';
          final label = item['name']?.toString().trim() ?? id;
          if (id.isNotEmpty) categories[id] = label;
        }
      }
    }

    final rawPresets = data['presets'];
    if (rawPresets is! List) {
      throw const FormatException('预设市场索引缺少 presets 数组');
    }
    final entries = _entriesFromList(rawPresets, warnings);
    if (entries.isEmpty) {
      throw const FormatException('预设市场中没有有效条目');
    }

    final signatureStatus = _verifyIndexSignature(data, warnings);

    return MarketSnapshot(
      entries: entries,
      categories: categories,
      schemaVersion: schema,
      publisher: data['publisher']?.toString() ?? '',
      fetchedAt: DateTime.now(),
      signatureStatus: signatureStatus,
      warnings: warnings,
    );
  }

  /// 若索引带 `signature` + `keyId`，校验其对规范化 presets 内容的 SHA-256。
  ///
  /// 说明：这只是**内容完整性**校验（防止 CDN/中间人篡改索引），
  /// 不是身份认证——真正的签名验证用于更新包（见 update_service）。
  static MarketSignatureStatus _verifyIndexSignature(
    Map data,
    List<String> warnings,
  ) {
    final signature = data['signature']?.toString().trim() ?? '';
    if (signature.isEmpty) return MarketSignatureStatus.unsigned;
    final presets = data['presets'];
    if (presets is! List) {
      warnings.add('索引声明了签名但缺少 presets，签名无法校验');
      return MarketSignatureStatus.invalid;
    }
    // 规范化：按 id 排序后逐条序列化，避免数组顺序影响摘要。
    final normalized = <String>[];
    for (final item in presets) {
      if (item is Map) {
        final sortedKeys = item.keys.map((k) => k.toString()).toList()..sort();
        final id = item['id']?.toString() ?? item['name']?.toString() ?? '';
        final buf = StringBuffer('$id{');
        for (final k in sortedKeys) {
          buf.write('$k=${item[k]};');
        }
        buf.write('}');
        normalized.add(buf.toString());
      }
    }
    normalized.sort();
    final digest = A7Digest.sha256(utf8.encode(normalized.join('\n')));
    if (digest.toLowerCase() == signature.toLowerCase()) {
      return MarketSignatureStatus.verified;
    }
    warnings.add('索引签名校验失败：内容可能被篡改');
    return MarketSignatureStatus.invalid;
  }

  static List<MarketEntry> _entriesFromList(
    List<dynamic> items,
    List<String> warnings,
  ) {
    final out = <MarketEntry>[];
    final seenIds = <String>{};
    var index = 0;
    for (final item in items) {
      if (item is! Map) {
        warnings.add('第 ${index + 1} 项不是对象，已跳过');
        index++;
        continue;
      }
      final preset = _presetFromMap(item);
      if (preset == null) {
        final name = item['name']?.toString() ?? '（未命名）';
        warnings.add('「$name」参数不合法（格式或级别无效），已跳过');
        index++;
        continue;
      }
      final id = _idOf(item, preset, index);
      if (!seenIds.add(id)) {
        warnings.add('条目 id 重复：$id，已跳过后续重复项');
        index++;
        continue;
      }
      out.add(MarketEntry(
        id: id,
        preset: preset,
        category: item['category']?.toString().trim() ?? '',
        version: item['version']?.toString().trim() ?? '1.0.0',
        author: item['author']?.toString() ?? '',
        homepage: item['homepage']?.toString() ?? '',
        license: item['license']?.toString() ?? '',
        downloads: int.tryParse('${item['downloads'] ?? 0}') ?? 0,
        rating: (double.tryParse('${item['rating'] ?? 0}') ?? 0).clamp(0, 5),
        requiresFormats: item['requires'] is List
            ? (item['requires'] as List)
                .map((e) => e.toString().trim().toLowerCase())
                .where((e) => e.isNotEmpty)
                .toList()
            : const [],
      ));
      if (out.length >= maxEntries) {
        warnings.add('条目数超过上限 $maxEntries，其余已忽略');
        break;
      }
      index++;
    }
    return out;
  }

  static String _idOf(Map item, Preset preset, int index) {
    final raw = item['id']?.toString().trim() ?? '';
    if (raw.isNotEmpty) return raw;
    // 没有 id 时用「格式+名称」生成稳定标识，避免依赖数组位置。
    final seed = '${preset.fmt}:${preset.name}';
    return 'gen-${A7Digest.sha256(utf8.encode(seed)).substring(0, 12)}';
  }

  static Preset? _presetFromMap(Map item) {
    final name = item['name']?.toString().trim() ?? '';
    final format = item['format']?.toString().trim().toLowerCase() ?? '';
    final level = int.tryParse(item['level']?.toString() ?? '');
    if (name.isEmpty || format.isEmpty || level == null) return null;
    if (level < 1 || level > 9) return null;
    final tags = item['tags'] is List
        ? (item['tags'] as List)
            .map((e) => e.toString())
            .where((e) => e.isNotEmpty)
            .take(6)
            .toList()
        : <String>[];
    final volumeMb = int.tryParse(item['volumeMb']?.toString() ?? '');
    if (volumeMb != null && (volumeMb <= 0 || volumeMb > 1024 * 1024)) {
      return null;
    }
    return Preset(
      name: name,
      icon: item['icon']?.toString() ?? 'star',
      color: _color(item['color']?.toString()),
      desc: item['description']?.toString() ?? '远程压缩预设',
      fmt: format,
      lvl: level,
      tags: tags,
      encryptContent: item['encryptContent'] == true,
      encryptNames: item['encryptNames'] == true,
      volumeMb: volumeMb,
    );
  }

  /// 兼容旧调用点：只解码预设列表。
  static List<Preset> decode(String raw) {
    final snapshot = decodeSnapshot(raw);
    return snapshot.entries.map((e) => e.preset).toList();
  }

  static String encode(List<Preset> presets) => jsonEncode([
        for (final p in presets)
          {
            'name': p.name,
            'icon': p.icon,
            'color': _hex(p.color),
            'description': p.desc,
            'format': p.fmt,
            'level': p.lvl,
            'tags': p.tags,
            'encryptContent': p.encryptContent,
            'encryptNames': p.encryptNames,
            if (p.volumeMb != null) 'volumeMb': p.volumeMb,
          },
      ]);

  /// 生成符合 schema 2 的市场索引，供市场维护方与测试使用。
  static String encodeSnapshot(MarketSnapshot snapshot) => jsonEncode({
        'schema': currentSchema,
        'publisher': snapshot.publisher,
        if (snapshot.categories.isNotEmpty) 'categories': snapshot.categories,
        'presets': [
          for (final e in snapshot.entries)
            {
              'id': e.id,
              'name': e.preset.name,
              'icon': e.preset.icon,
              'color': _hex(e.preset.color),
              'description': e.preset.desc,
              'format': e.preset.fmt,
              'level': e.preset.lvl,
              'tags': e.preset.tags,
              'encryptContent': e.preset.encryptContent,
              'encryptNames': e.preset.encryptNames,
              if (e.preset.volumeMb != null) 'volumeMb': e.preset.volumeMb,
              if (e.category.isNotEmpty) 'category': e.category,
              'version': e.version,
              if (e.author.isNotEmpty) 'author': e.author,
              if (e.homepage.isNotEmpty) 'homepage': e.homepage,
              if (e.license.isNotEmpty) 'license': e.license,
              if (e.downloads > 0) 'downloads': e.downloads,
              if (e.rating > 0) 'rating': e.rating,
              if (e.requiresFormats.isNotEmpty) 'requires': e.requiresFormats,
            },
        ],
      });

  static Color _color(String? raw) {
    final value = raw?.replaceFirst('#', '');
    final parsed = int.tryParse(value ?? '', radix: 16);
    return parsed == null
        ? const Color(0xFF5B6CFF)
        : Color(0xFF000000 | parsed);
  }

  static String _hex(Color color) {
    final channels = [color.r, color.g, color.b]
        .map((channel) => (channel * 255)
            .round()
            .clamp(0, 255)
            .toRadixString(16)
            .padLeft(2, '0'))
        .join();
    return '#$channels';
  }
}
