import 'package:xml/xml.dart';

import 'archive_standards_models.dart';

const _eadNamespace = 'urn:isbn:1-931666-22-9';

String exportEad(StandardArchiveDocument document) {
  final roots = document.units.where((unit) => unit.parentId == null).toList();
  final out = StringBuffer()
    ..writeln('<?xml version="1.0" encoding="UTF-8"?>')
    ..writeln('<ead xmlns="$_eadNamespace">')
    ..writeln('<eadheader>')
    ..writeln('<eadid>archive7-standard-package</eadid>')
    ..writeln('<filedesc><titlestmt>')
    ..writeln(
        '<titleproper>${_escape(document.metadata['title'] ?? 'ARCHIVE 7 archival description')}</titleproper>')
    ..writeln('</titlestmt></filedesc>')
    ..writeln('</eadheader>')
    ..writeln('<archdesc level="fonds">')
    ..writeln(
        '<did><unittitle>ARCHIVE 7 archival description</unittitle></did>')
    ..writeln('<dsc>');
  for (final root in roots) {
    out.write(_unitXml(document, root));
  }
  out
    ..writeln('</dsc>')
    ..writeln('</archdesc>')
    ..writeln('</ead>');
  return out.toString();
}

String _unitXml(StandardArchiveDocument document, StandardArchiveUnit unit,
    [int depth = 0]) {
  if (depth > 128) throw const FormatException('EAD hierarchy is too deep');
  final children = document.units.where((item) => item.parentId == unit.id);
  final out = StringBuffer()
    ..writeln('<c level="${_escape(unit.level)}">')
    ..writeln('<did>')
    ..writeln('<unitid>${_escape(unit.archiveNumber)}</unitid>')
    ..writeln('<unittitle>${_escape(unit.title)}</unittitle>')
    ..writeln(
        '<unitdate>${unit.createdAt.toUtc().toIso8601String()}</unitdate>')
    ..writeln('<abstract>${_escape(unit.description)}</abstract>')
    ..writeln('</did>')
    ..writeln('<odd><p><emph altrender="a7:id">${_escape(unit.id)}</emph></p>');
  for (final entry in unit.metadata.entries) {
    out.writeln(
        '<p><emph altrender="${_escape('a7:${entry.key}')}">${_escape(entry.value)}</emph></p>');
  }
  out
    ..writeln('</odd>')
    ..writeln(
        '<accessrestrict><p>${_escape(unit.accessLevel)}</p></accessrestrict>');
  for (final child in children) {
    out.write(_unitXml(document, child, depth + 1));
  }
  out.writeln('</c>');
  return out.toString();
}

StandardArchiveDocument parseEad(String xml) {
  if (xml.length > 4 * 1024 * 1024) {
    throw const FormatException('EAD document exceeds 4 MiB');
  }
  final document = XmlDocument.parse(xml);
  final root = document.rootElement;
  if (root.name.local != 'ead' || root.namespaceUri != _eadNamespace) {
    throw const FormatException('Expected EAD2002 root and namespace');
  }
  final dsc = root
      .findAllElements('archdesc', namespace: _eadNamespace)
      .expand(
          (element) => element.findElements('dsc', namespace: _eadNamespace))
      .firstOrNull;
  if (dsc == null) throw const FormatException('EAD dsc is missing');
  final units = <StandardArchiveUnit>[];
  final ids = <String>{};
  for (final component in dsc.findElements('c', namespace: _eadNamespace)) {
    _parseUnit(component, null, units, ids);
  }
  if (units.isEmpty) {
    throw const FormatException('EAD contains no archival units');
  }
  final unitIds = units.map((unit) => unit.id).toSet();
  for (final unit in units) {
    if (unit.parentId != null && !unitIds.contains(unit.parentId)) {
      throw const FormatException('EAD contains an orphan parent reference');
    }
  }
  return StandardArchiveDocument(units: units);
}

void _parseUnit(
  XmlElement component,
  String? parentId,
  List<StandardArchiveUnit> units,
  Set<String> ids, [
  int depth = 0,
]) {
  if (depth > 128) throw const FormatException('EAD hierarchy is too deep');
  final did =
      component.findElements('did', namespace: _eadNamespace).firstOrNull;
  if (did == null) throw const FormatException('EAD component is missing did');
  String text(String name) =>
      did
          .findElements(name, namespace: _eadNamespace)
          .firstOrNull
          ?.innerText
          .trim() ??
      '';
  final metadata = <String, String>{};
  String? id;
  for (final odd in component.findElements('odd', namespace: _eadNamespace)) {
    for (final paragraph in odd.findElements('p', namespace: _eadNamespace)) {
      for (final emph
          in paragraph.findElements('emph', namespace: _eadNamespace)) {
        final label =
            (emph.getAttribute('altrender') ?? emph.getAttribute('label') ?? '')
                .trim();
        final value = emph.innerText.trim();
        if (label == 'a7:id') {
          id = value;
        } else if (label.startsWith('a7:') &&
            label.length > 3 &&
            value.isNotEmpty) {
          metadata[label.substring(3)] = value;
        }
      }
    }
  }
  id ??= text('unitid');
  if (id.isEmpty || !ids.add(id)) {
    throw const FormatException('EAD unit id is empty or duplicated');
  }
  final createdAt =
      DateTime.tryParse(text('unitdate'))?.toUtc() ?? DateTime.utc(1970, 1, 1);
  final access = component
      .findElements('accessrestrict', namespace: _eadNamespace)
      .firstOrNull
      ?.innerText
      .trim();
  final unit = StandardArchiveUnit(
    id: id,
    parentId: parentId,
    archiveNumber: text('unitid'),
    title: text('unittitle'),
    description: text('abstract'),
    level: component.getAttribute('level')?.trim() ?? 'item',
    accessLevel: access == null || access.isEmpty ? 'internal' : access,
    createdAt: createdAt,
    metadata: Map.unmodifiable(metadata),
  );
  units.add(unit);
  for (final child in component.findElements('c', namespace: _eadNamespace)) {
    _parseUnit(child, unit.id, units, ids, depth + 1);
  }
}

String _escape(String value) => value
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;')
    .replaceAll("'", '&apos;');
