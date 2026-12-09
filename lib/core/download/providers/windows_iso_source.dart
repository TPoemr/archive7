import '../iso_source.dart';

/// Windows 官方 ISO 的半自动来源。
///
/// 微软下载页会频繁改版，硬编码抓取接口极易失效。这里不抓取第三方哈希服务，
/// 而是提供：
/// 1. 官方下载页入口，由用户选择版本/语言/架构；
/// 2. 将官方页面给出的直链 + SHA-256 回填给同一套校验下载链路；
/// 3. 任何不在 microsoft.com 官方域名下的链接都直接拒绝。
class WindowsIsoSource extends IsoSource {
  const WindowsIsoSource._();

  static const windows11Page = 'https://www.microsoft.com/software-download/windows11';
  static const windows10Page = 'https://www.microsoft.com/software-download/windows10';

  static const _officialSuffix = 'microsoft.com';

  @override
  String get label => 'Windows 官方（半自动）';

  @override
  Future<List<IsoCandidate>> fetch() => Future.value(const []);

  static bool isOfficialUrl(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null || uri.scheme != 'https') return false;
    final host = uri.host.toLowerCase();
    return host == _officialSuffix || host.endsWith('.$_officialSuffix');
  }

  static IsoCandidate? candidate({
    required String url,
    required String sha256,
    String name = 'Win11_ISO.iso',
    String version = 'Windows 11',
  }) {
    if (!isOfficialUrl(url)) return null;
    final sha = sha256.trim().toLowerCase();
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(sha)) return null;
    return IsoCandidate(
      name: name,
      url: url.trim(),
      source: IsoSourceKind.windows,
      version: version,
      sha256: sha,
      notes: '官方下载页链接 + 官方校验值；不使用第三方哈希查询服务',
    );
  }
}
