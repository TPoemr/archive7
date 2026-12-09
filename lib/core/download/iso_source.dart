/// ISO 下载来源的类型。
enum IsoSourceKind {
  officialUrl,
  ubuntu,
  arch,
  fedora,
  debian,
  uefiShell,
  windows,
}

/// 一个可下载的 ISO 候选版本。
class IsoCandidate {
  const IsoCandidate({
    required this.name,
    required this.url,
    required this.source,
    this.version = '',
    this.arch = '',
    this.size = 0,
    this.sha256 = '',
    this.sha1 = '',
    this.signatureUrl = '',
    this.notes = '',
  });

  final String name;
  final String url;
  final IsoSourceKind source;
  final String version;
  final String arch;
  final int size;
  final String sha256;
  final String sha1;
  final String signatureUrl;
  final String notes;

  String get displayName => version.isEmpty ? name : '$name $version';

  bool get hasStrongChecksum => RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(sha256);

  bool get hasChecksum =>
      hasStrongChecksum || RegExp(r'^[0-9a-fA-F]{40}$').hasMatch(sha1);
}

/// 目录型来源：拉取官方元数据并列出候选 ISO。
abstract class IsoSource {
  const IsoSource();

  String get label;

  Future<List<IsoCandidate>> fetch();
}
