/// UEFI Secure Boot 撤销列表（dbx）数据模型与解析。
///
/// 数据源为 Microsoft 官方 `secureboot_objects` 仓库公开的
/// `dbx_info_msft_latest.json`。本文件不联网、不读文件，便于在 Web 端与
/// 单元测试中复用；实际抓取与缓存由 `uefi_media_validator.dart` 负责。
library;

/// dbx 中被撤销的单个引导镜像。
class DbxRevokedImage {
  const DbxRevokedImage({
    required this.authenticodeHash,
    required this.flatHash,
    required this.filename,
    required this.description,
    required this.dateOfAddition,
    required this.signingAuthority,
  });

  /// PE 映像的 Authenticode SHA-256（排除 CheckSum 与证书表）。
  final String authenticodeHash;

  /// 整文件 SHA-256；部分历史条目只提供此值。
  final String flatHash;

  final String filename;
  final String description;
  final String dateOfAddition;
  final String signingAuthority;

  bool get hasAuthenticode => authenticodeHash.isNotEmpty;
  bool get hasFlat => flatHash.isNotEmpty;
}

/// 基于 SVN（版本号）的撤销项。
class DbxSvnRevocation {
  const DbxSvnRevocation({
    required this.value,
    required this.version,
    required this.filename,
    required this.guid,
    required this.description,
    required this.dateOfLastChange,
  });

  final String value;
  final String version;
  final String filename;
  final String guid;
  final String description;
  final String dateOfLastChange;

  /// `value` 的二进制形式：1 字节类型 + 16 字节 GUID + 8 字节版本域。
  List<int>? get bytes {
    try {
      return _hexBytes(value);
    } catch (_) {
      return null;
    }
  }

  /// 撤销项要求的最低版本（按 8 字节小端整数解析）。
  int? get minimumVersion {
    final b = bytes;
    if (b == null || b.length < 25) return null;
    return _u64le(b, 17);
  }
}

/// 被撤销的签名证书（只做 subjectName 启发式匹配）。
class DbxRevokedCertificate {
  const DbxRevokedCertificate({
    required this.value,
    required this.subjectName,
    required this.issuerName,
    required this.thumbprint,
    required this.description,
  });

  final String value;
  final String subjectName;
  final String issuerName;
  final String thumbprint;
  final String description;
}

/// 一份可用的 dbx 快照。
class DbxSnapshot {
  const DbxSnapshot({
    required this.arch,
    required this.images,
    required this.certificates,
    required this.svns,
    required this.source,
    this.fetchedAt,
  });

  final String arch;
  final List<DbxRevokedImage> images;
  final List<DbxRevokedCertificate> certificates;
  final List<DbxSvnRevocation> svns;
  final String source;
  final DateTime? fetchedAt;

  Set<String> authenticodeHashes({bool upperCase = true}) {
    return images
        .where((e) => e.hasAuthenticode)
        .map((e) => upperCase ? e.authenticodeHash.toUpperCase() : e.authenticodeHash.toLowerCase())
        .toSet();
  }

  Set<String> flatHashes({bool upperCase = true}) {
    return images
        .where((e) => e.hasFlat)
        .map((e) => upperCase ? e.flatHash.toUpperCase() : e.flatHash.toLowerCase())
        .toSet();
  }

  Map<String, dynamic> toJson() => {
        'arch': arch,
        'source': source,
        'fetchedAt': fetchedAt?.toIso8601String(),
        'images': images
            .map((e) => {
                  'authenticodeHash': e.authenticodeHash,
                  'flatHash': e.flatHash,
                  'filename': e.filename,
                  'description': e.description,
                  'dateOfAddition': e.dateOfAddition,
                  'signingAuthority': e.signingAuthority,
                })
            .toList(),
        'certificates': certificates
            .map((e) => {
                  'value': e.value,
                  'subjectName': e.subjectName,
                  'issuerName': e.issuerName,
                  'thumbprint': e.thumbprint,
                  'description': e.description,
                })
            .toList(),
        'svns': svns
            .map((e) => {
                  'value': e.value,
                  'version': e.version,
                  'filename': e.filename,
                  'guid': e.guid,
                  'description': e.description,
                  'dateOfLastChange': e.dateOfLastChange,
                })
            .toList(),
      };

  /// 解析官方 JSON（原始格式）或本类 `toJson()` 产出的紧凑格式。
  factory DbxSnapshot.fromJson(
    Map<String, dynamic> json, {
    String arch = 'x64',
    String source = 'bundled',
  }) {
    final rawImages = json['images'];
    List<dynamic> imageList;
    if (rawImages is List) {
      imageList = rawImages;
    } else if (rawImages is Map) {
      imageList = (rawImages[arch] as List?) ?? const <dynamic>[];
      if (imageList.isEmpty && arch != 'all') {
        final all = <dynamic>[];
        rawImages.forEach((_, v) {
          if (v is List) all.addAll(v);
        });
        imageList = all;
      }
    } else {
      throw const FormatException('dbx JSON 缺少 images 字段');
    }

    final images = imageList.whereType<Map<dynamic, dynamic>>().map((m) {
      return DbxRevokedImage(
        authenticodeHash: '${m['authenticodeHash'] ?? ''}',
        flatHash: '${m['flatHash'] ?? ''}',
        filename: '${m['filename'] ?? ''}',
        description: '${m['description'] ?? ''}',
        dateOfAddition: '${m['dateOfAddition'] ?? ''}',
        signingAuthority: '${m['signingAuthority'] ?? ''}',
      );
    }).toList();

    final certs = (json['certificates'] as List? ?? const <dynamic>[])
        .whereType<Map<dynamic, dynamic>>()
        .map((m) {
      return DbxRevokedCertificate(
        value: '${m['value'] ?? ''}',
        subjectName: '${m['subjectName'] ?? ''}',
        issuerName: '${m['issuerName'] ?? ''}',
        thumbprint: '${m['thumbprint'] ?? ''}',
        description: '${m['description'] ?? ''}',
      );
    }).toList();

    final svns = (json['svns'] as List? ?? const <dynamic>[])
        .whereType<Map<dynamic, dynamic>>()
        .map((m) {
      return DbxSvnRevocation(
        value: '${m['value'] ?? ''}',
        version: '${m['version'] ?? ''}',
        filename: '${m['filename'] ?? ''}',
        guid: '${m['guid'] ?? ''}',
        description: '${m['description'] ?? ''}',
        dateOfLastChange: '${m['dateOfLastChange'] ?? ''}',
      );
    }).toList();

    if (images.isEmpty) {
      throw FormatException('dbx JSON 中没有架构 $arch 的撤销项');
    }

    DateTime? fetchedAt;
    final fetched = json['fetchedAt'];
    if (fetched is String) {
      fetchedAt = DateTime.tryParse(fetched);
    }

    return DbxSnapshot(
      arch: '${json['arch'] ?? arch}',
      images: images,
      certificates: certs,
      svns: svns,
      source: '${json['source'] ?? source}',
      fetchedAt: fetchedAt,
    );
  }
}

List<int> _hexBytes(String hex) {
  final s = hex.length.isOdd ? '0$hex' : hex;
  final out = <int>[];
  for (var i = 0; i < s.length; i += 2) {
    out.add(int.parse(s.substring(i, i + 2), radix: 16));
  }
  return out;
}

int _u64le(List<int> b, int offset) {
  var v = 0;
  for (var i = 7; i >= 0; i--) {
    v = (v << 8) | b[offset + i];
  }
  return v;
}
