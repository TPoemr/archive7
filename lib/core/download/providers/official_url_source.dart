import '../iso_source.dart';

/// P0：用户从官方页面复制的直链与校验值。
///
/// 不做任何目录抓取，因此不会因上游页面改版而失效；
/// 域名与 HTTPS 仍由 IsoDownloadService 统一校验。
class OfficialUrlIsoSource extends IsoSource {
  const OfficialUrlIsoSource({
    required this.url,
    required this.sha256,
    this.name = '官方 ISO',
    this.sha1 = '',
    this.version = '',
  });

  final String url;
  final String sha256;
  final String name;
  final String sha1;
  final String version;

  @override
  String get label => '官方直链';

  @override
  Future<List<IsoCandidate>> fetch() async {
    return [
      IsoCandidate(
        name: name,
        url: url.trim(),
        source: IsoSourceKind.officialUrl,
        version: version,
        sha256: sha256.trim().toLowerCase(),
        sha1: sha1.trim().toLowerCase(),
        notes: '来自官方下载页，校验值由用户提供',
      ),
    ];
  }
}
