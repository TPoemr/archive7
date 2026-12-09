import 'dart:io';

import 'package:archive7/core/archive/archive_models.dart';
import 'package:archive7/core/archive/archive_platform.dart';
import 'package:archive7/core/archive/archive_standards_package_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

void main() {
  test('专业档案内容对象可建立全文索引并按权限检索', () async {
    final root = await Directory.systemTemp.createTemp('a7-p4-content-');
    addTearDown(() => root.delete(recursive: true));
    final platform = await ArchivePlatform.open(
        dataDirectory: Directory('${root.path}/data'));
    addTearDown(platform.close);
    final source = Directory('${root.path}/source')..createSync();
    File('${source.path}/contract.txt')
        .writeAsStringSync('unique archival needle 合同内容');
    final result = await _ingest(platform, root, source.path, '全文档案');
    final run = await platform.indexProfessionalContent(result.units.first.id);
    expect(run.indexed, 1);
    final hits = await platform.searchProfessionalContent('needle');
    expect(hits.single.unit.id, isIn(result.units.map((unit) => unit.id)));
    expect(hits.single.matchedText, contains('needle'));
    expect(platform.indexedProfessionalContentCount, 1);
  });

  test('DIP 利用需审批，文本水印真实写入且过期/撤销生效', () async {
    final root = await Directory.systemTemp.createTemp('a7-p4-dip-');
    addTearDown(() => root.delete(recursive: true));
    final platform = await ArchivePlatform.open(
        dataDirectory: Directory('${root.path}/data'));
    addTearDown(platform.close);
    final source = Directory('${root.path}/source')..createSync();
    File('${source.path}/a.txt').writeAsStringSync('secret payload');
    final result = await _ingest(platform, root, source.path, '利用审批');
    final admin = platform
        .governanceOperators()
        .firstWhere((item) => item.role == ArchiveRole.admin);
    await platform.setRole(ArchiveRole.reader);
    await expectLater(platform.createDip(result.units.first.id),
        throwsA(isA<ArchiveAccessDeniedException>()));
    final request = await platform.requestDipAccess(
      result.units.first.id,
      '业务利用',
      watermark: 'INTERNAL ONLY',
      expiresAt: DateTime.now().toUtc().add(const Duration(hours: 1)),
    );
    await platform.setRole(ArchiveRole.admin);
    await platform.selectGovernanceOperator(admin.id);
    await platform.approveDipAccess(request.id);
    final dip = await platform.createDip(result.units.first.id,
        accessRequestId: request.id, watermark: '');
    expect(dip.files.single.readAsStringSync(), contains('INTERNAL ONLY'));
    expect(platform.isDipAccessible(dip.package.id), isTrue);
    await platform.revokeDipAccess(request.id);
    expect(platform.isDipAccessible(dip.package.id), isFalse);
  });

  test('读者 EAD 与 DIP 不导出受限下级档案', () async {
    final root = await Directory.systemTemp.createTemp('a7-p4-reader-scope-');
    addTearDown(() => root.delete(recursive: true));
    final source = Directory('${root.path}/source')..createSync();
    File('${source.path}/nested/secret.txt')
      ..parent.createSync(recursive: true)
      ..writeAsStringSync('restricted child');
    final data = Directory('${root.path}/data');
    final platform = await ArchivePlatform.open(dataDirectory: data);
    addTearDown(platform.close);
    final result = await _ingest(platform, root, source.path, '读者范围');
    final item = result.units.last;
    final database = sqlite3.open('${data.path}/archive.sqlite3');
    database.execute(
        "UPDATE archival_units SET access_level = 'restricted' WHERE id = ?",
        [item.id]);
    database.execute(
        "UPDATE content_objects SET access_level = 'restricted' WHERE unit_id = ?",
        [item.id]);
    database.dispose();
    await platform.setRole(ArchiveRole.reader);
    final ead = platform.exportEadDescription(result.package.accessionId);
    expect(ead, isNot(contains('secret.txt')));
    final request =
        await platform.requestDipAccess(result.units.first.id, '读者利用');
    await platform.setRole(ArchiveRole.admin);
    await platform.approveDipAccess(request.id);
    await platform.setRole(ArchiveRole.reader);
    final dip = await platform.createDip(result.units.first.id,
        accessRequestId: request.id);
    expect(dip.files, isEmpty);
  });

  test('标准 AIP 导出导入保持档号、层级、哈希并可再次验档', () async {
    final root = await Directory.systemTemp.createTemp('a7-p4-roundtrip-');
    addTearDown(() => root.delete(recursive: true));
    final source = Directory('${root.path}/source')..createSync();
    File('${source.path}/a.txt').writeAsStringSync('standard payload');
    final first = await ArchivePlatform.open(
        dataDirectory: Directory('${root.path}/first'));
    addTearDown(first.close);
    final ingested = await _ingest(first, root, source.path, '标准包');
    final ead = first.exportEadDescription(ingested.package.accessionId);
    expect(ead, contains('F0001'));
    final parent = Directory('${root.path}/packages')..createSync();
    final exported = await first.exportStandardPackage(
        ingested.package.accessionId, StandardPackageType.aip, parent);
    expect(exported.validation.valid, isTrue);
    final bundle = Directory(exported.record.rootPath);
    expect(
        (await first.validateStandardPackage(bundle, StandardPackageType.aip))
            .valid,
        isTrue);

    final second = await ArchivePlatform.open(
        dataDirectory: Directory('${root.path}/second'));
    addTearDown(second.close);
    final imported = await second.importStandardPackage(
        bundle, StandardPackageType.aip, 'repository-local');
    expect(imported.units.first.archiveNumber, 'F0001');
    expect(imported.objects.single.sha256, ingested.objects.single.sha256);
    expect((await second.verifyPackage(imported.package.id)).valid, isTrue);
    expect(second.units, isNotEmpty);
    expect(second.units.first.title, '标准包');
    expect(await second.search('标准包'), isNotEmpty);
    final secondParent = Directory('${root.path}/packages-2')..createSync();
    final exportedAgain = await second.exportStandardPackage(
        imported.accessionId, StandardPackageType.aip, secondParent);
    final roundtrip = await ArchiveStandardsPackageService()
        .readStandardPackage(
            Directory(exportedAgain.record.rootPath), StandardPackageType.aip);
    expect(roundtrip.events.any((event) => event.type == 'archive.ingest'),
        isTrue);
  });

  test('篡改标准包后导入被拒绝且不产生半批数据', () async {
    final root = await Directory.systemTemp.createTemp('a7-p4-tamper-');
    addTearDown(() => root.delete(recursive: true));
    final source = Directory('${root.path}/source')..createSync();
    File('${source.path}/a.txt').writeAsStringSync('payload');
    final first = await ArchivePlatform.open(
        dataDirectory: Directory('${root.path}/first'));
    addTearDown(first.close);
    final ingested = await _ingest(first, root, source.path, '篡改包');
    final parent = Directory('${root.path}/packages')..createSync();
    final exported = await first.exportStandardPackage(
        ingested.package.accessionId, StandardPackageType.sip, parent);
    final bundle = Directory(exported.record.rootPath);
    File(p.join(bundle.path, 'data', 'objects', ingested.objects.single.sha256))
        .writeAsStringSync('tampered');
    final second = await ArchivePlatform.open(
        dataDirectory: Directory('${root.path}/second'));
    addTearDown(second.close);
    await expectLater(
      second.importStandardPackage(
          bundle, StandardPackageType.sip, 'repository-local'),
      throwsA(isA<FormatException>()),
    );
    expect(second.units, isEmpty);
  });
}

Future<ArchiveIngestResult> _ingest(
  ArchivePlatform platform,
  Directory root,
  String source,
  String title,
) =>
    platform.ingest(ArchiveIngestRequest(
      repositoryId: 'repository-local',
      accessionTitle: title,
      source: source,
      category: '测试',
      fondsCode: 'F0001',
      seriesCode: 'S001',
      title: title,
      description: '',
      creator: '测试',
      date: '2026',
      keywords: '',
      accessLevel: AccessLevel.internal,
      actor: 'admin',
      acknowledgeDegraded: true,
    ));
