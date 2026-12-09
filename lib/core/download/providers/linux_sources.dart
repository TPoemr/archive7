import 'dart:convert';

import 'package:http/http.dart' as http;

import '../iso_download_service.dart';
import '../iso_source.dart';

abstract class _CatalogSource extends IsoSource {
  _CatalogSource({http.Client? client}) : _client = client;

  final http.Client? _client;

  Future<String> getText(String url) async {
    final uri = Uri.parse(url);
    if (uri.scheme != 'https' || !IsoDownloadService.isAllowedHost(uri.host)) {
      throw FormatException('元数据域名不在白名单内：$url');
    }
    final client = _client ?? http.Client();
    final own = _client == null;
    try {
      final response = await client
          .get(uri, headers: const {'User-Agent': 'archive7-iso-catalog'});
      if (response.statusCode != 200) {
        throw HttpException('元数据 HTTP ${response.statusCode}', uri: uri);
      }
      return response.body;
    } finally {
      if (own) client.close();
    }
  }

  static List<({String hash, String file})> parseSums(String text) {
    final out = <({String hash, String file})>[];
    final re = RegExp(r'^([0-9a-fA-F]{64})\s+\*?(.+)$');
    for (final line in text.split('\n')) {
      final m = re.firstMatch(line.trim());
      if (m != null) out.add((hash: m.group(1)!, file: m.group(2)!.trim()));
    }
    return out;
  }

  static List<({String file, String hash})> parseFedora(String text) {
    final out = <({String file, String hash})>[];
    final re =
        RegExp(r'SHA256 \(([^)]+)\) = ([0-9a-fA-F]{64})', multiLine: true);
    for (final m in re.allMatches(text)) {
      out.add((file: m.group(1)!, hash: m.group(2)!));
    }
    return out;
  }
}

class HttpException implements Exception {
  const HttpException(this.message, {this.uri});

  final String message;
  final Uri? uri;

  @override
  String toString() => uri == null ? message : '$message ($uri)';
}

/// Ubuntu LTS 官方 SHA256SUMS 目录。
class UbuntuIsoSource extends _CatalogSource {
  UbuntuIsoSource({this.versions = const ['24.04', '22.04'], super.client});

  final List<String> versions;

  @override
  String get label => 'Ubuntu 官方';

  @override
  Future<List<IsoCandidate>> fetch() async {
    final out = <IsoCandidate>[];
    for (final version in versions) {
      final base = 'https://releases.ubuntu.com/$version/';
      try {
        final rows = _CatalogSource.parseSums(await getText('${base}SHA256SUMS'));
        for (final row in rows) {
          final f = row.file;
          if (!f.endsWith('.iso') ||
              (!f.contains('live-server-amd64') &&
                  !f.contains('desktop-amd64'))) {
            continue;
          }
          out.add(IsoCandidate(
            name: f,
            url: '$base$f',
            source: IsoSourceKind.ubuntu,
            version: version,
            arch: 'amd64',
            sha256: row.hash.toLowerCase(),
            notes: '校验值来自 releases.ubuntu.com/SHA256SUMS',
          ));
        }
      } on Object {
        // 单个版本目录不可用时继续其他版本；UI 会显示空列表并提示。
      }
    }
    return out;
  }
}

/// Debian 官方 cdimage SHA256SUMS 目录。
class DebianIsoSource extends _CatalogSource {
  DebianIsoSource({super.client});

  @override
  String get label => 'Debian 官方';

  @override
  Future<List<IsoCandidate>> fetch() async {
    const base = 'https://cdimage.debian.org/debian-cd/current/amd64/iso-cd/';
    final rows = _CatalogSource.parseSums(await getText('${base}SHA256SUMS'));
    final out = <IsoCandidate>[];
    for (final row in rows) {
      final f = row.file;
      if (!f.endsWith('-amd64-netinst.iso') ||
          f.startsWith('debian-edu-') ||
          f.startsWith('debian-mac-')) {
        continue;
      }
      out.add(IsoCandidate(
        name: f,
        url: '$base$f',
        source: IsoSourceKind.debian,
        arch: 'amd64',
        sha256: row.hash.toLowerCase(),
        notes: '校验值来自 cdimage.debian.org/SHA256SUMS',
      ));
    }
    return out;
  }
}

/// Arch Linux 官方校验清单 + 官方镜像 ISO。
class ArchIsoSource extends _CatalogSource {
  ArchIsoSource({super.client});

  @override
  String get label => 'Arch Linux 官方';

  @override
  Future<List<IsoCandidate>> fetch() async {
    final page = await getText('https://archlinux.org/download/');
    final dateMatch = RegExp(r'archlinux\.org/iso/(\d{4}\.\d{2}\.\d{2})/')
        .firstMatch(page);
    if (dateMatch == null) return const [];
    final date = dateMatch.group(1)!;
    final sums = await getText('https://archlinux.org/iso/$date/sha256sums.txt');
    final mirrorHosts = RegExp(r'https://([a-z0-9.-]+)/iso/' + RegExp.escape(date))
        .allMatches(page)
        .map((m) => m.group(1)!)
        .where((host) => host != 'archlinux.org')
        .toList();
    final mirrorHost =
        mirrorHosts.isEmpty ? 'fastly.mirror.pkgbuild.com' : mirrorHosts.first;
    final mirror = 'https://$mirrorHost/iso/$date/';
    final out = <IsoCandidate>[];
    for (final row in _CatalogSource.parseSums(sums)) {
      final f = row.file;
      if (!f.startsWith('archlinux-') ||
          !f.contains('-x86_64.iso') ||
          f.contains('bootstrap')) {
        continue;
      }
      out.add(IsoCandidate(
        name: f,
        url: '$mirror$f',
        source: IsoSourceKind.arch,
        version: date,
        arch: 'x86_64',
        sha256: row.hash.toLowerCase(),
        notes: '校验值来自 archlinux.org；ISO 来自官方镜像',
      ));
    }
    return out;
  }
}

/// Fedora Server 官方 CHECKSUM 目录。
class FedoraIsoSource extends _CatalogSource {
  FedoraIsoSource({this.versions = const ['43'], super.client});

  final List<String> versions;

  @override
  String get label => 'Fedora 官方';

  @override
  Future<List<IsoCandidate>> fetch() async {
    final out = <IsoCandidate>[];
    for (final version in versions) {
      final base =
          'https://download.fedoraproject.org/pub/fedora/linux/releases/$version/Server/x86_64/iso/';
      try {
        final page = await getText(base);
        final checksum = RegExp(r'href="([^"]+-x86_64-CHECKSUM)"')
            .firstMatch(page)
            ?.group(1);
        if (checksum == null) continue;
        final rows = _CatalogSource.parseFedora(await getText('$base$checksum'));
        for (final row in rows) {
          if (!row.file.endsWith('.iso')) continue;
          out.add(IsoCandidate(
            name: row.file,
            url: '$base${row.file}',
            source: IsoSourceKind.fedora,
            version: version,
            arch: 'x86_64',
            sha256: row.hash.toLowerCase(),
            notes: '校验值来自 Fedora 官方 PGP 签名 CHECKSUM 文本',
          ));
        }
      } on Object {
        // 版本目录不可用时跳过。
      }
    }
    return out;
  }
}

/// UEFI Shell 官方 GitHub Release（资产 digest 为 SHA-256）。
class UefiShellIsoSource extends _CatalogSource {
  UefiShellIsoSource({super.client});

  @override
  String get label => 'UEFI Shell 官方';

  @override
  Future<List<IsoCandidate>> fetch() async {
    final raw = await getText(
      'https://api.github.com/repos/pbatard/UEFI-Shell/releases/latest',
    );
    final decoded = jsonDecode(raw);
    if (decoded is! Map) return const [];
    final assets = decoded['assets'];
    if (assets is! List) return const [];
    final out = <IsoCandidate>[];
    for (final asset in assets) {
      if (asset is! Map) continue;
      final name = asset['name']?.toString() ?? '';
      if (!name.endsWith('.iso') || name.contains('DEBUG')) continue;
      final digest = asset['digest']?.toString() ?? '';
      if (!digest.startsWith('sha256:')) continue;
      final url = asset['browser_download_url']?.toString() ?? '';
      if (url.isEmpty) continue;
      out.add(IsoCandidate(
        name: name,
        url: url,
        source: IsoSourceKind.uefiShell,
        version: decoded['tag_name']?.toString() ?? '',
        sha256: digest.substring(7).toLowerCase(),
        notes: '校验值来自 GitHub Release asset digest',
      ));
    }
    return out;
  }
}
