import 'dart:convert';
import 'dart:io';

import 'package:archive7/core/archive/archive_models.dart';
import 'package:archive7/core/archive/archive_object_store.dart';
import 'package:archive7/core/archive/archive_platform.dart';
import 'package:archive7/core/archive/archive_process_runner.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

void main() {
  test('内容寻址存储复用相同内容并检测篡改', () async {
    final root = await Directory.systemTemp.createTemp('a7-cas-');
    addTearDown(() => root.delete(recursive: true));
    final source = File('${root.path}/source.bin')..writeAsStringSync('same');
    final store = ArchiveObjectStore(root);

    final first = await store.put(source);
    final second = await store.put(source);
    expect(first.sha256, second.sha256);
    expect(first.objectKey, second.objectKey);
    expect(await store.verify(first), isTrue);

    store.fileFor(first).writeAsStringSync('tampered');
    expect(await store.verify(first), isFalse);
  });

  test('旧版 CAS 双 objects 布局在打开时自动迁移', () async {
    final root = await Directory.systemTemp.createTemp('a7-cas-layout-');
    addTearDown(() => root.delete(recursive: true));
    final source = File('${root.path}/source.bin')..writeAsStringSync('legacy');
    final store = ArchiveObjectStore(root);
    final bitstream = await store.put(source);
    final canonical = store.fileFor(bitstream);
    final legacy = File('${root.path}/objects/${bitstream.objectKey}');
    await legacy.parent.create(recursive: true);
    await canonical.rename(legacy.path);

    final migrated = ArchiveObjectStore(root);
    await migrated.migrateLayout(bitstream);
    expect(canonical.existsSync(), isTrue);
    expect(legacy.existsSync(), isFalse);
    expect(await migrated.verify(bitstream), isTrue);
  });

  test('预检报告重复文件并拒绝符号链接', () async {
    final root = await Directory.systemTemp.createTemp('a7-preflight-');
    addTearDown(() => root.delete(recursive: true));
    final source = Directory('${root.path}/source')..createSync();
    File('${source.path}/a.txt').writeAsStringSync('duplicate');
    File('${source.path}/b.txt').writeAsStringSync('duplicate');
    final platform = await ArchivePlatform.open(
        dataDirectory: Directory('${root.path}/data'));
    addTearDown(platform.close);

    final report = await platform.preflight([source.path]);
    expect(report.files, hasLength(2));
    expect(report.duplicates, hasLength(1));

    final outside = File('${root.path}/outside.txt')
      ..writeAsStringSync('outside');
    await Link('${source.path}/link.txt').create(outside.path);
    await expectLater(
        platform.preflight([source.path]), throwsA(isA<FormatException>()));
  });

  test('入库生成独立 AIP，原始文件不变且可验档', () async {
    final root = await Directory.systemTemp.createTemp('a7-aip-');
    addTearDown(() => root.delete(recursive: true));
    final source = Directory('${root.path}/source')..createSync();
    final original = File('${source.path}/nested/合同.txt')
      ..parent.createSync(recursive: true)
      ..writeAsStringSync('原始合同');
    final platform = await ArchivePlatform.open(
        dataDirectory: Directory('${root.path}/data'));
    addTearDown(platform.close);

    final result = await platform.ingest(_request(root, source.path, '合同归档'));
    expect(result.report.valid, isTrue);
    expect(result.package.type, ArchivePackageType.aip);
    expect(result.objects, hasLength(1));
    expect(original.readAsStringSync(), '原始合同');
    expect(File(result.package.manifestPath).existsSync(), isTrue);
    expect(File('${result.package.rootPath}/validation.json').existsSync(),
        isTrue);
    expect((await platform.verifyPackage(result.package.id)).valid, isTrue);

    final manifest = File(result.package.manifestPath).readAsStringSync();
    final sha =
        RegExp(r'"sha256": "([0-9a-f]{64})"').firstMatch(manifest)!.group(1)!;
    final object = File('${result.package.rootPath}/objects/$sha');
    object.writeAsStringSync('tampered');
    final failed = await platform.verifyPackage(result.package.id);
    expect(failed.valid, isFalse);
    expect(failed.errors.join('\n'), contains('SHA-256 mismatch'));
  });

  test('档号唯一且可按题名检索', () async {
    final root = await Directory.systemTemp.createTemp('a7-numbers-');
    addTearDown(() => root.delete(recursive: true));
    final platform = await ArchivePlatform.open(
        dataDirectory: Directory('${root.path}/data'));
    addTearDown(platform.close);
    final firstSource = Directory('${root.path}/first')..createSync();
    final secondSource = Directory('${root.path}/second')..createSync();
    File('${firstSource.path}/a.txt').writeAsStringSync('a');
    File('${secondSource.path}/b.txt').writeAsStringSync('b');

    final first =
        await platform.ingest(_request(root, firstSource.path, '唯一编号一'));
    final second =
        await platform.ingest(_request(root, secondSource.path, '唯一编号二'));
    final numbers = {
      ...first.units.map((unit) => unit.archiveNumber),
      ...second.units.map((unit) => unit.archiveNumber)
    };
    expect(numbers.length, first.units.length + second.units.length);
    expect((await platform.search('唯一编号二')).map((item) => item.unit.title),
        contains('唯一编号二'));
  });

  test('读者不能入库或生成 DIP，且受限档案不可见', () async {
    final root = await Directory.systemTemp.createTemp('a7-roles-');
    addTearDown(() => root.delete(recursive: true));
    final source = Directory('${root.path}/source')..createSync();
    File('${source.path}/secret.txt').writeAsStringSync('secret');
    final platform = await ArchivePlatform.open(
        dataDirectory: Directory('${root.path}/data'));
    addTearDown(platform.close);
    final result = await platform.ingest(
        _request(root, source.path, '受限合同', access: AccessLevel.restricted));

    await platform.setRole(ArchiveRole.reader);
    expect(await platform.search(''), isEmpty);
    await expectLater(
      platform.ingest(_request(root, source.path, '越权入库')),
      throwsA(isA<ArchiveAccessDeniedException>()),
    );
    await expectLater(
      platform.createDip(result.units.first.id),
      throwsA(isA<ArchiveAccessDeniedException>()),
    );

    await platform.setRole(ArchiveRole.admin);
    expect(await platform.search(''), isNotEmpty);
    final dip = await platform.createDip(result.units.first.id);
    expect(dip.package.type, ArchivePackageType.dip);
    expect(dip.files, isNotEmpty);
    expect(File(dip.package.manifestPath).existsSync(), isTrue);
  });

  test('审计链可验证且能发现数据库篡改', () async {
    final root = await Directory.systemTemp.createTemp('a7-audit-');
    addTearDown(() => root.deleteSync(recursive: true));
    final platform = await ArchivePlatform.open(
        dataDirectory: Directory('${root.path}/data'));
    addTearDown(platform.close);
    expect(await platform.verifyAuditChain(), isTrue);

    final database = sqlite3.open('${root.path}/data/archive.sqlite3');
    database.execute(
      "UPDATE audit_events SET action = 'tampered' WHERE sequence = (SELECT MAX(sequence) FROM audit_events)",
    );
    database.dispose();
    expect(await platform.verifyAuditChain(), isFalse);
  });

  test('取消入库不产生半成品 AIP', () async {
    final root = await Directory.systemTemp.createTemp('a7-cancel-');
    addTearDown(() => root.delete(recursive: true));
    final source = Directory('${root.path}/source')..createSync();
    File('${source.path}/a.txt').writeAsStringSync('a');
    final platform = await ArchivePlatform.open(
        dataDirectory: Directory('${root.path}/data'));
    addTearDown(platform.close);

    await expectLater(
      platform.ingest(_request(root, source.path, '取消归档'),
          shouldCancel: () => true),
      throwsA(isA<ArchiveCancelledException>()),
    );
    final packages = Directory('${root.path}/data/packages');
    expect(packages.existsSync(), isFalse);
    expect(platform.units, isEmpty);
  });

  test('第二副本可修复被篡改的 CAS 对象并保留隔离件', () async {
    final root = await Directory.systemTemp.createTemp('a7-repair-');
    addTearDown(() => root.delete(recursive: true));
    final source = Directory('${root.path}/source')..createSync();
    File('${source.path}/a.txt').writeAsStringSync('preserve me');
    final data = Directory('${root.path}/data');
    final platform = await ArchivePlatform.open(dataDirectory: data);
    addTearDown(platform.close);
    final result = await platform.ingest(_request(root, source.path, '副本修复'));
    final sha = result.objects.single.sha256;
    final primary = File(
        '${data.path}/objects/${sha.substring(0, 2)}/${sha.substring(2, 4)}/$sha');
    final replica = Directory('${root.path}/replica');
    await platform.addReplica('第二副本', replica);
    expect(
        File('${replica.path}/objects/${sha.substring(0, 2)}/${sha.substring(2, 4)}/$sha')
            .existsSync(),
        isTrue);

    primary.writeAsStringSync('tampered');
    final run = await platform.runFixity(force: true);
    expect(run.status, ArchiveJobStatus.completed);
    expect(run.damaged, 1);
    expect(run.repaired, 1);
    expect(primary.readAsStringSync(), 'preserve me');
    expect(Directory('${data.path}/quarantine/objects').listSync(), isNotEmpty);
    expect((await platform.maintenanceStatus()).replicas, hasLength(1));
  });

  test('没有有效副本时验档报告未修复且不伪装成功', () async {
    final root = await Directory.systemTemp.createTemp('a7-unrepaired-');
    addTearDown(() => root.delete(recursive: true));
    final source = Directory('${root.path}/source')..createSync();
    File('${source.path}/a.txt').writeAsStringSync('original');
    final data = Directory('${root.path}/data');
    final platform = await ArchivePlatform.open(dataDirectory: data);
    addTearDown(platform.close);
    final result = await platform.ingest(_request(root, source.path, '损坏对象'));
    final sha = result.objects.single.sha256;
    File('${data.path}/objects/${sha.substring(0, 2)}/${sha.substring(2, 4)}/$sha')
        .writeAsStringSync('tampered');

    final run = await platform.runFixity(force: true);
    expect(run.status, ArchiveJobStatus.failed);
    expect(run.repaired, 0);
    expect(run.failed, 1);
  });

  test('档案库备份可恢复到新目录并通过验档与审计链', () async {
    final root = await Directory.systemTemp.createTemp('a7-platform-backup-');
    addTearDown(() => root.delete(recursive: true));
    final source = Directory('${root.path}/source')..createSync();
    File('${source.path}/a.txt').writeAsStringSync('backup content');
    final data = Directory('${root.path}/data');
    final platform = await ArchivePlatform.open(dataDirectory: data);
    addTearDown(platform.close);
    final result = await platform.ingest(_request(root, source.path, '备份恢复'));
    final backups = Directory('${root.path}/backups')..createSync();
    final backup = await platform.createArchiveBackup(backups);
    expect(backup.fileCount, greaterThan(2));

    final restoredRoot = Directory('${root.path}/restored');
    final restored =
        await platform.restoreArchiveBackup(backup.bundle, restoredRoot);
    expect(p.equals(restored.rootPath, restoredRoot.path), isTrue);
    final restoredPlatform =
        await ArchivePlatform.open(dataDirectory: restoredRoot);
    addTearDown(restoredPlatform.close);
    expect((await restoredPlatform.search('备份恢复')), isNotEmpty);
    expect((await restoredPlatform.verifyPackage(result.package.id)).valid,
        isTrue);
    expect(await restoredPlatform.verifyAuditChain(), isTrue);
  });

  test('验档任务可按游标断点恢复且不会提前完成', () async {
    final root = await Directory.systemTemp.createTemp('a7-fixity-resume-');
    addTearDown(() => root.delete(recursive: true));
    final source = Directory('${root.path}/source')..createSync();
    File('${source.path}/a.txt').writeAsStringSync('a');
    File('${source.path}/b.txt').writeAsStringSync('b');
    final platform = await ArchivePlatform.open(
        dataDirectory: Directory('${root.path}/data'));
    addTearDown(platform.close);
    await platform.ingest(_request(root, source.path, '断点验档'));

    final first = await platform.runFixity(limit: 1);
    expect(first.status, ArchiveJobStatus.running);
    expect(first.checked, 1);
    expect(first.total, 2);
    final resumed = await platform.runFixity(resumeRunId: first.id, limit: 1);
    expect(resumed.status, ArchiveJobStatus.completed);
    expect(resumed.checked, 2);
  });

  test('可信入库要求降级确认并强制病毒扫描诚实失败', () async {
    final root = await Directory.systemTemp.createTemp('a7-trust-');
    addTearDown(() => root.delete(recursive: true));
    final source = Directory('${root.path}/source')..createSync();
    File('${source.path}/a.txt').writeAsStringSync('trusted ingest');
    final platform = await ArchivePlatform.open(
        dataDirectory: Directory('${root.path}/data'));
    addTearDown(platform.close);
    final preflight = await platform.preflight([source.path]);
    expect(preflight.assessments, hasLength(1));
    expect(preflight.antivirusScanned, isFalse);
    expect(preflight.trustState, ArchiveTrustState.degraded);

    await expectLater(
      platform.ingest(
          _request(root, source.path, '未确认降级', acknowledgeDegraded: false)),
      throwsA(isA<StateError>()),
    );
    await expectLater(
      platform.ingest(
          _request(root, source.path, '强制病毒扫描', requireAntivirus: true)),
      throwsA(isA<StateError>()),
    );
    expect(platform.units, isEmpty);
  });

  test('PDF 入库生成保存表示并写入 AIP v2 清单', () async {
    final runner = BundledArchiveProcessRunner();
    if (await runner.resolveExecutable(['gs']) == null) {
      markTestSkipped('Ghostscript is not installed');
      return;
    }
    final root = await Directory.systemTemp.createTemp('a7-pdf-preserve-');
    addTearDown(() => root.delete(recursive: true));
    final source = Directory('${root.path}/source')..createSync();
    File('${source.path}/sample.pdf')
        .writeAsStringSync('%PDF-1.7\n1 0 obj\n<<>>\nendobj\n%%EOF\n');
    final platform = await ArchivePlatform.open(
        dataDirectory: Directory('${root.path}/data'));
    addTearDown(platform.close);
    final result = await platform.ingest(_request(root, source.path, 'PDF 保存'));
    expect(result.report.valid, isTrue);
    expect(result.trustState, ArchiveTrustState.degraded);
    final manifest =
        jsonDecode(File(result.package.manifestPath).readAsStringSync())
            as Map<String, dynamic>;
    expect(manifest['schemaVersion'], 2);
    expect(manifest['objects'], hasLength(greaterThan(1)));
    expect(File('${result.package.rootPath}/reports/ingest.json').existsSync(),
        isTrue);

    final detail = await platform.getUnitDetail(result.units.last.id);
    expect(
        detail.representations.map((item) => item.role),
        containsAll(
            [RepresentationRole.original, RepresentationRole.preservation]));
    expect(detail.reports, isNotEmpty);
    expect((await platform.verifyPackage(result.package.id)).valid, isTrue);
  });

  test('读者不能执行验档维护、副本和备份操作', () async {
    final root = await Directory.systemTemp.createTemp('a7-maintenance-ro-');
    addTearDown(() => root.delete(recursive: true));
    final platform = await ArchivePlatform.open(
        dataDirectory: Directory('${root.path}/data'));
    addTearDown(platform.close);
    await platform.setRole(ArchiveRole.reader);
    await expectLater(
        platform.runFixity(), throwsA(isA<ArchiveAccessDeniedException>()));
    await expectLater(
        platform.addReplica('越权', Directory('${root.path}/replica')),
        throwsA(isA<ArchiveAccessDeniedException>()));
    await expectLater(
        platform.createArchiveBackup(Directory('${root.path}/backups')),
        throwsA(isA<ArchiveAccessDeniedException>()));
  });
}

ArchiveIngestRequest _request(
  Directory root,
  String source,
  String title, {
  AccessLevel access = AccessLevel.internal,
  bool acknowledgeDegraded = true,
  bool requireAntivirus = false,
}) =>
    ArchiveIngestRequest(
      repositoryId: 'repository-local',
      accessionTitle: title,
      source: source,
      category: '合同',
      fondsCode: 'F0001',
      seriesCode: 'S001',
      title: title,
      description: '测试档案',
      creator: '测试部门',
      date: '2026',
      keywords: '合同,测试',
      accessLevel: access,
      actor: 'admin',
      acknowledgeDegraded: acknowledgeDegraded,
      requireAntivirus: requireAntivirus,
    );
