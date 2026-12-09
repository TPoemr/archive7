import 'dart:convert';

import '../crypto/ed25519.dart';

/// 工具包的摘要可信级别。
enum ToolTrust {
  /// 摘要来自上游 PGP 签名验证过的工件（Arch 官方仓库包）。
  ///
  /// 这是最强保证：签名由 Arch buildbot 私钥产生，摘要与签名一一对应。
  pgpVerified,

  /// 首次下载信任（Trust On First Use）。
  ///
  /// 上游不提供签名时（如 rarlab），首次下载后把摘要记录下来，
  /// 之后内容变化即拒绝安装。只能防**后续**篡改，防不住首次劫持。
  tofu,

  /// 无摘要，禁止自动下载。
  none,
}

/// 一个工具工件的摘要锚点。
class ToolPin {
  const ToolPin({
    required this.name,
    required this.version,
    required this.url,
    required this.sha256,
    required this.sizeBytes,
    required this.trust,
    this.note = '',
  });

  /// 工具标识（`arj` / `dpkg-deb` / `lhasa` / `rar`）。
  final String name;

  /// 工件版本，用于判断是否已过期。
  final String version;

  /// 下载地址（必须 HTTPS）。
  final String url;

  /// 小写十六进制 SHA-256。
  final String sha256;

  /// 字节数，用于快速拦截被替换的工件。
  final int sizeBytes;

  final ToolTrust trust;

  /// 信任来源说明，展示给用户。
  final String note;

  bool get isPinned => sha256.length == 64 && sizeBytes > 0;

  Map<String, Object?> toJson() => {
        'name': name,
        'version': version,
        'url': url,
        'sha256': sha256,
        'size': sizeBytes,
        'trust': trust.name,
        'note': note,
      };

  static ToolPin? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final name = raw['name']?.toString() ?? '';
    final url = raw['url']?.toString() ?? '';
    final sha256 = raw['sha256']?.toString().toLowerCase() ?? '';
    final size = int.tryParse(raw['size']?.toString() ?? '') ?? 0;
    if (name.isEmpty || url.isEmpty) return null;
    // 摘要要么是完整 64 位，要么为空（仅 TOFU 允许空）。
    if (sha256.isNotEmpty && sha256.length != 64) return null;
    final trust = ToolTrust.values.firstWhere(
      (t) => t.name == raw['trust']?.toString(),
      orElse: () => ToolTrust.none,
    );
    final hasDigest = sha256.length == 64 && size > 0;
    // 非 TOFU 条目必须有摘要，否则无从校验，直接拒绝。
    if (!hasDigest && trust != ToolTrust.tofu) return null;
    return ToolPin(
      name: name,
      version: raw['version']?.toString() ?? '',
      url: url,
      sha256: sha256,
      sizeBytes: hasDigest ? size : 0,
      trust: trust,
      note: raw['note']?.toString() ?? '',
    );
  }
}

/// 工具摘要清单。
///
/// 为什么要「签名清单」而不是把哈希硬编码进代码：
/// - 上游工件会随版本更新而失效，硬编码需要发新版应用；
/// - 清单可单独更新（本地文件或远程拉取），但**必须 Ed25519 签名**，
///   否则篡改清单就等于绕过全部校验；
/// - 验签复用应用更新链路的同一把公钥（[ReleaseConfig.publicKeyHex]），
///   一套信任根同时保护「应用更新」与「工具下载」。
class ToolPinManifest {
  const ToolPinManifest({
    required this.version,
    required this.pins,
    this.signature = '',
  });

  /// 清单自身版本（不是工具版本）。
  final String version;

  final Map<String, ToolPin> pins;

  /// Ed25519 十六进制签名，覆盖 [canonicalPayload]。
  final String signature;

  /// 参与签名的规范化内容。
  ///
  /// 采用「管道分隔 + 按名称排序」而非 JSON：跨语言（Dart 发布端 / Python
  /// 运维工具）构造签名载荷时不会因 JSON 编码细节（空格、转义、键顺序）
  /// 产生分歧。note 只是展示文案，不参与签名。
  String get canonicalPayload {
    final names = pins.keys.toList()..sort();
    final lines = names.map((n) {
      final p = pins[n]!;
      return '${p.name}|${p.version}|${p.url}|${p.sha256}|'
          '${p.sizeBytes}|${p.trust.name}';
    }).join('\n');
    return 'a7-toolpins-v1\n$version\n$lines';
  }

  Map<String, Object?> toJson() => {
        'version': version,
        'pins': (pins.keys.toList()..sort()).map((k) => pins[k]!.toJson()).toList(),
        'signature': signature,
      };

  /// 从 JSON 解析；结构不合法返回 null（不抛异常）。
  static ToolPinManifest? parse(Object? raw) {
    if (raw is! Map) return null;
    final version = raw['version']?.toString() ?? '';
    final list = raw['pins'];
    if (version.isEmpty || list is! List) return null;
    final pins = <String, ToolPin>{};
    for (final item in list) {
      final pin = ToolPin.fromJson(item);
      if (pin != null) pins[pin.name] = pin;
    }
    if (pins.isEmpty) return null;
    return ToolPinManifest(
      version: version,
      pins: pins,
      signature: raw['signature']?.toString() ?? '',
    );
  }

  /// 验签。签名覆盖 [canonicalPayload]，公钥为 64 位十六进制。
  bool verify(String publicKeyHex, {String? signatureOverride}) {
    final sig = (signatureOverride ?? signature).trim();
    if (sig.isEmpty || publicKeyHex.length != 64) return false;
    final result = Ed25519.verifyEncoded(
      message: utf8.encode(canonicalPayload),
      signature: sig,
      publicKey: publicKeyHex,
    );
    return result.ok;
  }
}

/// 内置工具摘要表。
///
/// 三个 Arch 官方包的摘要均来自 **PGP 签名验证通过** 的工件
/// （`gpg --verify <pkg>.sig` 退出码 0，签名者为 Arch buildbot
/// `E240 B57E 2C46 30BA 768E 2F26 FC1B 547C 8D81 72C8`），
/// 不是自行散列后填入的「看起来像」的值。
///
/// rarlab 不提供签名，Arch 官方仓库也没有 rar 包，因此 rar 只能是
/// [ToolTrust.tofu]：首次下载后记录摘要，之后变化即拒绝。
class ToolPins {
  ToolPins._();

  static const String archMirror =
      'https://mirrors.ustc.edu.cn/archlinux/extra/os/x86_64';

  /// 清单版本标识，与 [tool/pin_tools.dart] 生成的一致。
  static const String manifestVersion = '2026-11-22';

  static const Map<String, ToolPin> builtin = {
    'arj': ToolPin(
      name: 'arj',
      version: '3.10.22-14',
      url: '$archMirror/arj-3.10.22-14-x86_64.pkg.tar.zst',
      sha256: 'd1a3cbcbcee984ab298da493e1ead189fabe8d94f3459fac5be9738a926e68ce',
      sizeBytes: 138407,
      trust: ToolTrust.pgpVerified,
      note: 'Arch 官方仓库包，PGP 签名已验证',
    ),
    'dpkg-deb': ToolPin(
      name: 'dpkg-deb',
      version: '1.23.11-1',
      url: '$archMirror/dpkg-1.23.11-1-x86_64.pkg.tar.zst',
      sha256: '47780df7542be2198013106a79d821b62e082462d4ebb8fdc9b527519cc2a63c',
      sizeBytes: 1747254,
      trust: ToolTrust.pgpVerified,
      note: 'Arch 官方仓库包，PGP 签名已验证',
    ),
    'lha': ToolPin(
      name: 'lha',
      version: '0.6.0-1',
      url: '$archMirror/lhasa-0.6.0-1-x86_64.pkg.tar.zst',
      sha256: 'b199cf56cad316ea517c223a80265097102cfcdf282b5f38511faabc528cee96',
      sizeBytes: 46478,
      trust: ToolTrust.pgpVerified,
      note: 'Arch 官方仓库包，PGP 签名已验证',
    ),
    'rar': ToolPin(
      name: 'rar',
      version: '7.2.3',
      url: 'https://www.rarlab.com/rar/rarlinux-x64-723.tar.gz',
      // 上游无签名，摘要为空表示 TOFU：首次下载后写入本地清单。
      sha256: '',
      sizeBytes: 0,
      trust: ToolTrust.tofu,
      note: '上游未提供签名，采用首次下载信任（TOFU）',
    ),
  };

  static ToolPin? lookup(String name, {ToolPinManifest? manifest}) {
    final fromManifest = manifest?.pins[name];
    if (fromManifest != null) return fromManifest;
    return builtin[name];
  }
}
