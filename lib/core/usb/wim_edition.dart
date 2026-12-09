import 'package:xml/xml.dart';

/// WIM/ESD 中的一个镜像版本（edition）。
class WimEdition {
  const WimEdition({
    required this.index,
    required this.name,
    this.displayName,
  });

  /// `wimlib-imagex info --xml` 里的 1-based IMAGE INDEX。
  final int index;

  /// `<NAME>`，例如 `Windows 11 Pro`。
  final String name;

  /// `<DISPLAYNAME>`；缺失时由解析函数回退到 `<DESCRIPTION>`。
  final String? displayName;

  String get label => (displayName ?? name).trim().isEmpty ? name : displayName!;
}

/// 解析 WIM 自带的 XML 清单（Rufus 同样直接读 WIM XML，而非解析 CLI 文本）。
List<WimEdition> parseWimEditions(String xmlText) {
  final doc = XmlDocument.parse(xmlText);
  final out = <WimEdition>[];
  for (final image in doc.findAllElements('IMAGE')) {
    final index = int.tryParse(image.getAttribute('INDEX') ?? '');
    if (index == null || index < 1) continue;
    final nameElement = _firstChild(image, 'NAME');
    final name = nameElement?.innerText.trim() ?? '';
    if (name.isEmpty) continue;
    final display = _firstChild(image, 'DISPLAYNAME')?.innerText.trim();
    final desc = _firstChild(image, 'DESCRIPTION')?.innerText.trim();
    out.add(WimEdition(
      index: index,
      name: name,
      displayName: (display ?? '').isNotEmpty ? display : desc,
    ));
  }
  out.sort((a, b) => a.index.compareTo(b.index));
  return out;
}

XmlElement? _firstChild(XmlElement node, String name) {
  for (final element in node.findElements(name)) {
    return element;
  }
  return null;
}
