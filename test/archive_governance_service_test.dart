import 'dart:io';

import 'package:archive7/core/archive/archive_models.dart';
import 'package:archive7/core/archive/archive_platform.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('保管期限按触发日期计算，永久保管不进入处置候选', () async {
    final root = await Directory.systemTemp.createTemp('a7-governance-due-');
    addTearDown(() => root.delete(recursive: true));
    final platform = await ArchivePlatform.open(
        dataDirectory: Directory('${root.path}/data'));
    addTearDown(platform.close);
    final ingested = await _ingest(platform, root, '期限计算');
    final policy = await platform.createRetentionPolicy(
      code: 'Y1',
      name: '一年',
      trigger: RetentionTrigger.creation,
      years: 1,
      permanent: false,
    );
    final assignment = await platform.assignRetentionPolicy(
      ingested.units.first.id,
      policy.id,
      triggerDate: DateTime.utc(2020, 1, 1),
    );
    expect(assignment.dueAt, DateTime.utc(2021, 1, 1));
    expect(assignment.status, RetentionStatus.eligible);
    expect(platform.governanceCandidates().single.unit.id,
        ingested.units.first.id);

    final permanent = await platform.createRetentionPolicy(
      code: 'P',
      name: '永久',
      trigger: RetentionTrigger.permanent,
      years: 0,
      permanent: true,
    );
    await platform.assignRetentionPolicy(ingested.units.first.id, permanent.id);
    expect(platform.governanceCandidates(), isEmpty);
  });

  test('入库保管期限建议会生成真实指派', () async {
    final root =
        await Directory.systemTemp.createTemp('a7-governance-suggestion-');
    addTearDown(() => root.delete(recursive: true));
    final platform = await ArchivePlatform.open(
        dataDirectory: Directory('${root.path}/data'));
    addTearDown(platform.close);
    final ingested = await _ingest(platform, root, '期限建议', retention: '1 年');
    final assignment =
        platform.retentionAssignmentForUnit(ingested.units.first.id);
    expect(assignment, isNotNull);
    final created = ingested.units.first.createdAt;
    final expected = DateTime.utc(
        created.year + 1,
        created.month,
        created.day,
        created.hour,
        created.minute,
        created.second,
        created.millisecond,
        created.microsecond);
    expect(assignment!.dueAt!.difference(expected).inMilliseconds.abs(),
        lessThanOrEqualTo(1));
  });

  test('Legal Hold 阻断处置，解除后必须重新申请', () async {
    final root = await Directory.systemTemp.createTemp('a7-governance-hold-');
    addTearDown(() => root.delete(recursive: true));
    final platform = await ArchivePlatform.open(
        dataDirectory: Directory('${root.path}/data'));
    addTearDown(platform.close);
    final ingested = await _ingest(platform, root, '留置测试');
    final policy = await _expiredPolicy(platform);
    await platform.assignRetentionPolicy(ingested.units.first.id, policy.id,
        triggerDate: DateTime.utc(2020));
    final hold = await platform.createLegalHold(ingested.units.first.id, '诉讼中');
    expect(platform.governanceCandidates().single.blockers,
        contains('Active legal hold'));
    await expectLater(
      platform.requestDisposition(ingested.units.first.id),
      throwsA(isA<StateError>()),
    );
    await platform.releaseLegalHold(hold.id, '诉讼结束');
    final request = await platform.requestDisposition(ingested.units.first.id);
    expect(request.status, DispositionStatus.requested);
  });

  test('双操作员审批后逻辑封存并生成可验证证书，源文件不变', () async {
    final root =
        await Directory.systemTemp.createTemp('a7-governance-execute-');
    addTearDown(() => root.delete(recursive: true));
    final platform = await ArchivePlatform.open(
        dataDirectory: Directory('${root.path}/data'));
    addTearDown(platform.close);
    final ingested = await _ingest(platform, root, '处置证书');
    final original = File('${root.path}/source/evidence.txt');
    final policy = await _expiredPolicy(platform);
    await platform.assignRetentionPolicy(ingested.units.first.id, policy.id,
        triggerDate: DateTime.utc(2020));
    final admin =
        platform.governanceOperators().firstWhere((item) => item.name == '管理员');
    final archivist =
        platform.governanceOperators().firstWhere((item) => item.name == '档案员');
    final secondAdmin =
        await platform.createGovernanceOperator('二级管理员', ArchiveRole.admin);
    final request = await platform.requestDisposition(ingested.units.first.id);
    await expectLater(
      platform.approveDisposition(request.id),
      throwsA(isA<StateError>()),
      reason: '申请人不能审批自己的处置',
    );
    await platform.selectGovernanceOperator(archivist.id);
    final first = await platform.approveDisposition(request.id);
    expect(first.status, DispositionStatus.partiallyApproved);
    await expectLater(
      platform.approveDisposition(request.id),
      throwsA(isA<StateError>()),
      reason: '同一操作员不能重复审批',
    );
    await platform.selectGovernanceOperator(secondAdmin.id);
    final approved = await platform.approveDisposition(request.id);
    expect(approved.status, DispositionStatus.approved);
    final executed = await platform.executeDisposition(request.id);
    expect(executed.status, DispositionStatus.executed);
    expect(executed.certificatePath, isNotEmpty);
    expect(await platform.verifyDispositionCertificate(request.id), isTrue);
    expect(await platform.search('处置证书'), isEmpty);
    expect(original.readAsStringSync(), 'evidence');
    expect(await platform.verifyAuditChain(), isTrue);

    final backups = Directory('${root.path}/backups')..createSync();
    final backup = await platform.createArchiveBackup(backups);
    final restored = await platform.restoreArchiveBackup(
        backup.bundle, Directory('${root.path}/restored'));
    final restoredPlatform =
        await ArchivePlatform.open(dataDirectory: restored.root);
    addTearDown(restoredPlatform.close);
    expect(await restoredPlatform.verifyDispositionCertificate(request.id),
        isTrue);
    expect(await restoredPlatform.search('处置证书'), isEmpty);

    final snapshot = File('${root.path}/data/${executed.snapshotPath}');
    snapshot.writeAsStringSync('tampered snapshot');
    expect(await platform.verifyDispositionCertificate(request.id), isFalse);

    final certificate = File('${root.path}/data/${executed.certificatePath}');
    certificate.writeAsStringSync('tampered');
    expect(await platform.verifyDispositionCertificate(request.id), isFalse);
    expect(admin.id, isNot(archivist.id));
  });

  test('审批后新增 Hold 仍会阻止执行', () async {
    final root =
        await Directory.systemTemp.createTemp('a7-governance-late-hold-');
    addTearDown(() => root.delete(recursive: true));
    final platform = await ArchivePlatform.open(
        dataDirectory: Directory('${root.path}/data'));
    addTearDown(platform.close);
    final ingested = await _ingest(platform, root, '事后留置');
    final policy = await _expiredPolicy(platform);
    await platform.assignRetentionPolicy(ingested.units.first.id, policy.id,
        triggerDate: DateTime.utc(2020));
    final archivist =
        platform.governanceOperators().firstWhere((item) => item.name == '档案员');
    final secondAdmin =
        await platform.createGovernanceOperator('二级管理员', ArchiveRole.admin);
    final request = await platform.requestDisposition(ingested.units.first.id);
    await platform.selectGovernanceOperator(archivist.id);
    await platform.approveDisposition(request.id);
    await platform.selectGovernanceOperator(secondAdmin.id);
    await platform.approveDisposition(request.id);
    await platform.createLegalHold(ingested.units.first.id, '新的调查');
    await expectLater(
      platform.executeDisposition(request.id),
      throwsA(isA<StateError>()),
    );
  });

  test('关闭事件会触发关闭型保管期限', () async {
    final root =
        await Directory.systemTemp.createTemp('a7-governance-closure-');
    addTearDown(() => root.delete(recursive: true));
    final platform = await ArchivePlatform.open(
        dataDirectory: Directory('${root.path}/data'));
    addTearDown(platform.close);
    final ingested = await _ingest(platform, root, '关闭触发');
    final policy = await platform.createRetentionPolicy(
      code: 'CLOSE',
      name: '关闭后一年',
      trigger: RetentionTrigger.closure,
      years: 1,
      permanent: false,
    );
    final pending = await platform.assignRetentionPolicy(
        ingested.units.first.id, policy.id);
    expect(pending.status, RetentionStatus.pendingTrigger);
    await platform.recordRetentionEvent(
        ingested.units.first.id, 'closure', DateTime.utc(2024, 2, 29));
    final assignment =
        platform.retentionAssignmentForUnit(ingested.units.first.id)!;
    expect(assignment.dueAt, DateTime.utc(2025, 2, 28));
    expect(assignment.status, RetentionStatus.eligible);
  });

  test('父子档案不能同时存在重叠处置申请', () async {
    final root =
        await Directory.systemTemp.createTemp('a7-governance-overlap-');
    addTearDown(() => root.delete(recursive: true));
    final platform = await ArchivePlatform.open(
        dataDirectory: Directory('${root.path}/data'));
    addTearDown(platform.close);
    final ingested = await _ingest(platform, root, '父子处置');
    final policy = await _expiredPolicy(platform);
    await platform.assignRetentionPolicy(ingested.units.first.id, policy.id,
        triggerDate: DateTime.utc(2020));
    await platform.assignRetentionPolicy(ingested.units.last.id, policy.id,
        triggerDate: DateTime.utc(2020));
    await platform.requestDisposition(ingested.units.first.id);
    await expectLater(
      platform.requestDisposition(ingested.units.last.id),
      throwsA(isA<StateError>()),
    );
  });

  test('归档员不能创建或选择管理员治理操作员', () async {
    final root =
        await Directory.systemTemp.createTemp('a7-governance-operator-');
    addTearDown(() => root.delete(recursive: true));
    final platform = await ArchivePlatform.open(
        dataDirectory: Directory('${root.path}/data'));
    addTearDown(platform.close);
    final admin = platform
        .governanceOperators()
        .firstWhere((item) => item.role == ArchiveRole.admin);
    await platform.setRole(ArchiveRole.archivist);
    await expectLater(
      platform.createGovernanceOperator('越权管理员', ArchiveRole.admin),
      throwsA(isA<ArchiveAccessDeniedException>()),
    );
    await expectLater(
      platform.selectGovernanceOperator(admin.id),
      throwsA(isA<ArchiveAccessDeniedException>()),
    );
  });

  test('读者不能读取受限档案的治理候选和留置详情', () async {
    final root =
        await Directory.systemTemp.createTemp('a7-governance-visibility-');
    addTearDown(() => root.delete(recursive: true));
    final platform = await ArchivePlatform.open(
        dataDirectory: Directory('${root.path}/data'));
    addTearDown(platform.close);
    final source = Directory('${root.path}/source')..createSync();
    File('${source.path}/secret.txt').writeAsStringSync('secret');
    final ingested = await platform.ingest(ArchiveIngestRequest(
      repositoryId: 'repository-local',
      accessionTitle: '受限治理',
      source: source.path,
      category: '治理测试',
      fondsCode: 'F0001',
      seriesCode: 'S001',
      title: '受限治理',
      description: '',
      creator: '测试',
      date: '2020',
      keywords: '',
      accessLevel: AccessLevel.restricted,
      actor: 'admin',
      acknowledgeDegraded: true,
    ));
    final policy = await _expiredPolicy(platform);
    await platform.assignRetentionPolicy(ingested.units.first.id, policy.id,
        triggerDate: DateTime.utc(2020));
    await platform.createLegalHold(ingested.units.first.id, '敏感调查');
    await platform.setRole(ArchiveRole.reader);
    expect(platform.governanceCandidates(), isEmpty);
    expect(platform.dispositionRequests(includeExecuted: true), isEmpty);
    expect(() => platform.legalHoldsForUnit(ingested.units.first.id),
        throwsA(isA<StateError>()));
  });

  test('读者不能创建策略、留置或处置', () async {
    final root = await Directory.systemTemp.createTemp('a7-governance-reader-');
    addTearDown(() => root.delete(recursive: true));
    final platform = await ArchivePlatform.open(
        dataDirectory: Directory('${root.path}/data'));
    addTearDown(platform.close);
    final ingested = await _ingest(platform, root, '读者治理');
    await platform.setRole(ArchiveRole.reader);
    await expectLater(
      platform.createLegalHold(ingested.units.first.id, '越权'),
      throwsA(isA<ArchiveAccessDeniedException>()),
    );
    await expectLater(
      platform.createRetentionPolicy(
        code: 'X',
        name: '越权',
        trigger: RetentionTrigger.creation,
        years: 1,
        permanent: false,
      ),
      throwsA(isA<ArchiveAccessDeniedException>()),
    );
  });
}

Future<ArchiveIngestResult> _ingest(
  ArchivePlatform platform,
  Directory root,
  String title, {
  String retention = '',
}) async {
  final source = Directory('${root.path}/source')..createSync();
  File('${source.path}/evidence.txt').writeAsStringSync('evidence');
  return platform.ingest(ArchiveIngestRequest(
    repositoryId: 'repository-local',
    accessionTitle: title,
    source: source.path,
    category: '治理测试',
    fondsCode: 'F0001',
    seriesCode: 'S001',
    title: title,
    description: '',
    creator: '测试',
    date: '2020',
    keywords: '',
    accessLevel: AccessLevel.internal,
    actor: 'admin',
    retention: retention,
    acknowledgeDegraded: true,
  ));
}

Future<RetentionPolicy> _expiredPolicy(ArchivePlatform platform) =>
    platform.createRetentionPolicy(
      code: 'EXPIRED-${DateTime.now().microsecondsSinceEpoch}',
      name: '已到期',
      trigger: RetentionTrigger.creation,
      years: 1,
      permanent: false,
    );
