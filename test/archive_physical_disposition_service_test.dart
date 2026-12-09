import 'dart:io';

import 'package:archive7/core/archive/archive_audit_key_store.dart';
import 'package:archive7/core/archive/archive_models.dart';
import 'package:archive7/core/archive/archive_platform.dart';
import 'package:archive7/core/archive/archive_physical_disposition_service.dart';
import 'package:archive7/core/archive/archive_recovery_vault.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

void main() {
  late Directory root;
  late ArchivePlatform platform;
  late _MemorySecrets auditSecrets;
  late _MemorySecrets recoverySecrets;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('a7-physical-');
    auditSecrets = _MemorySecrets();
    recoverySecrets = _MemorySecrets();
    platform = await ArchivePlatform.open(
      dataDirectory: Directory(p.join(root.path, 'archive', 'data')),
      auditKeyStore: ArchiveAuditKeyStore(
        Directory(p.join(root.path, 'archive', 'data')),
        secrets: auditSecrets,
      ),
      recoveryVault: ArchiveRecoveryVault(secrets: recoverySecrets),
    );
  });

  tearDown(() async {
    await platform.close();
    await root.delete(recursive: true);
  });

  test('physical disposition requires two distinct admins and can recover',
      () async {
    final item = await _ingestSingle(platform, root);
    final record = await _request(platform, item.id);
    final requester = platform.currentGovernanceOperator();
    await expectLater(platform.approvePhysicalDisposition(record.id),
        throwsA(isA<StateError>()));

    final second =
        await platform.createGovernanceOperator('二级管理员', ArchiveRole.admin);
    final third =
        await platform.createGovernanceOperator('三级管理员', ArchiveRole.admin);
    await platform.selectGovernanceOperator(second.id);
    final firstApproval = await platform.approvePhysicalDisposition(record.id);
    expect(firstApproval.status, PhysicalDispositionStatus.partiallyApproved);
    await platform.selectGovernanceOperator(third.id);
    final approved = await platform.approvePhysicalDisposition(record.id);
    expect(approved.status, PhysicalDispositionStatus.approved);
    expect(approved.approval1By, isNot(requester.id));
    expect(approved.approval2By, third.id);

    final prepared = await platform.preparePhysicalDisposition(record.id);
    expect(prepared.status, PhysicalDispositionStatus.recoveryWindow);
    expect(File(prepared.recoveryPath!).existsSync(), isTrue);
    expect(recoverySecrets.values, contains(prepared.recoveryKeyTarget));
    expect(await platform.verifyPhysicalDispositionEvidence(record.id), isTrue);
    expect(platform.retentionAssignmentForUnit(item.id)!.status,
        RetentionStatus.disposed);

    final recovered = await platform.recoverPhysicalDisposition(record.id);
    expect(recovered.status, PhysicalDispositionStatus.recovered);
    expect((await platform.getUnitDetail(item.id)).unit.disposedAt, isNull);
    expect(File(prepared.recoveryPath!).existsSync(), isFalse);
    expect(recoverySecrets.values, isEmpty);
    expect(await platform.verifyAuditChain(), isTrue);
  });

  test(
      'purge deletes managed bytes only after confirmation and recovery window',
      () async {
    final item = await _ingestSingle(platform, root);
    final object = (await platform.getUnitDetail(item.id)).content.single;
    final record = await _request(platform, item.id);
    await _approveAndPrepare(platform, record.id);
    _expireRecoveryWindow(platform, record.id);
    final executor = platform.currentGovernanceOperator();
    await expectLater(
      platform.purgePhysicalDisposition(
        record.id,
        confirmationUnitId: item.id,
        confirmationPhrase: 'delete',
      ),
      throwsA(isA<StateError>()),
    );
    final purged = await platform.purgePhysicalDisposition(
      record.id,
      confirmationUnitId: item.id,
      confirmationPhrase:
          ArchivePhysicalDispositionService.requiredConfirmationPhrase,
    );
    expect(purged.status, PhysicalDispositionStatus.purged);
    expect(purged.contentPurged, isTrue);
    expect(purged.executedBy, executor.name);
    expect(File(preparedPath(platform, record.id)).existsSync(), isFalse);
    expect(recoverySecrets.values, isEmpty);
    final cas = File(p.join(
        platform.root.path,
        'objects',
        object.sha256.substring(0, 2),
        object.sha256.substring(2, 4),
        object.sha256));
    expect(cas.existsSync(), isFalse);
    final handle = sqlite3.open(p.join(platform.root.path, 'archive.sqlite3'));
    try {
      expect(
          handle
              .select('SELECT count(*) FROM content_objects WHERE unit_id = ?',
                  [item.id])
              .single
              .values
              .single,
          0);
    } finally {
      handle.dispose();
    }
    expect(await platform.verifyPhysicalDispositionEvidence(record.id), isTrue);
    expect(await platform.verifyAuditChain(), isTrue);
  });

  test('active legal hold blocks approval', () async {
    final item = await _ingestSingle(platform, root);
    final record = await _request(platform, item.id);
    await platform.createLegalHold(item.id, '诉讼保全');
    final second =
        await platform.createGovernanceOperator('二级管理员', ArchiveRole.admin);
    await platform.selectGovernanceOperator(second.id);
    await expectLater(platform.approvePhysicalDisposition(record.id),
        throwsA(isA<StateError>()));
  });

  test('descendant without its own eligible policy blocks parent purge',
      () async {
    final source = Directory(p.join(root.path, 'source'))..createSync();
    final folder = Directory(p.join(source.path, 'folder'))..createSync();
    File(p.join(folder.path, 'child.txt')).writeAsStringSync('child');
    final result = await platform.ingest(ArchiveIngestRequest(
      repositoryId: platform.repositories.first.id,
      accessionTitle: '子级期限测试',
      source: source.path,
      category: '测试',
      fondsCode: 'F0001',
      seriesCode: 'S001',
      title: '子级期限测试',
      description: '',
      creator: '测试',
      date: '2026',
      keywords: '',
      accessLevel: AccessLevel.internal,
      actor: 'admin',
      acknowledgeDegraded: true,
    ));
    final parent =
        result.units.where((unit) => unit.level == ArchivalLevel.file).single;
    final policy = await platform.createRetentionPolicy(
      code: 'P0-${DateTime.now().microsecondsSinceEpoch}',
      name: '父级到期',
      trigger: RetentionTrigger.creation,
      years: 0,
      permanent: false,
    );
    await platform.assignRetentionPolicy(parent.id, policy.id);
    await expectLater(
      platform.requestPhysicalDisposition(parent.id, '不能绕过子级期限'),
      throwsA(isA<StateError>()),
    );
  });

  test('failed partial purge can be recovered from its encrypted bundle',
      () async {
    final result = await _ingestTwo(platform, root);
    final scope =
        result.units.where((unit) => unit.level == ArchivalLevel.series).single;
    final policy = await platform.createRetentionPolicy(
      code: 'P0-${DateTime.now().microsecondsSinceEpoch}',
      name: '范围到期',
      trigger: RetentionTrigger.creation,
      years: 0,
      permanent: false,
    );
    for (final unit in result.units) {
      await platform.assignRetentionPolicy(unit.id, policy.id);
    }
    final objects = <ContentObject>[
      for (final unit in result.units)
        ...(await platform.getUnitDetail(unit.id)).content,
    ];
    final record = await _request(platform, scope.id);
    await _approveAndPrepare(platform, record.id);
    _expireRecoveryWindow(platform, record.id);
    final casFiles = objects
        .map((object) => File(p.join(
            platform.root.path,
            'objects',
            object.sha256.substring(0, 2),
            object.sha256.substring(2, 4),
            object.sha256)))
        .toList();
    final blockedParent = casFiles.last.parent;
    final mode = blockedParent.statSync().mode;
    await Process.run('/bin/chmod', ['500', blockedParent.path]);
    try {
      await expectLater(
        platform.purgePhysicalDisposition(
          record.id,
          confirmationUnitId: scope.id,
          confirmationPhrase:
              ArchivePhysicalDispositionService.requiredConfirmationPhrase,
        ),
        throwsA(isA<FileSystemException>()),
      );
    } finally {
      await Process.run(
          '/bin/chmod', [(mode & 0x1ff).toRadixString(8), blockedParent.path]);
    }
    expect(platform.physicalDisposition(record.id)!.status,
        PhysicalDispositionStatus.failed);
    final recovered = await platform.recoverPhysicalDisposition(record.id);
    expect(recovered.status, PhysicalDispositionStatus.recovered);
    for (final file in casFiles) {
      expect(file.existsSync(), isTrue);
    }
  }, skip: !Platform.isLinux);

  test('tampered destruction evidence blocks purge', () async {
    final item = await _ingestSingle(platform, root);
    final record = await _request(platform, item.id);
    final prepared = await _approveAndPrepare(platform, record.id);
    _expireRecoveryWindow(platform, record.id);
    final evidence = File(p.join(platform.root.path, prepared.evidencePath!));
    evidence.writeAsStringSync('${evidence.readAsStringSync()}\n');
    await expectLater(
      platform.purgePhysicalDisposition(
        record.id,
        confirmationUnitId: item.id,
        confirmationPhrase:
            ArchivePhysicalDispositionService.requiredConfirmationPhrase,
      ),
      throwsA(isA<StateError>()),
    );
    expect(platform.physicalDisposition(record.id)!.status,
        PhysicalDispositionStatus.recoveryWindow);
  });

  test(
      'logically disposed unit can be physically purged and recovered to sealed state',
      () async {
    final item = await _ingestSingle(platform, root);
    final logical = await platform.requestDisposition(item.id);
    final second =
        await platform.createGovernanceOperator('逻辑二审', ArchiveRole.admin);
    final third =
        await platform.createGovernanceOperator('逻辑执行', ArchiveRole.admin);
    await platform.selectGovernanceOperator(second.id);
    await platform.approveDisposition(logical.id);
    await platform.selectGovernanceOperator(third.id);
    await platform.approveDisposition(logical.id);
    await platform.executeDisposition(logical.id);

    final physical =
        await platform.requestPhysicalDisposition(item.id, '逻辑封存后永久删除');
    expect(physical.restoreAccess, isFalse);
    final fourth =
        await platform.createGovernanceOperator('物理一审', ArchiveRole.admin);
    final fifth =
        await platform.createGovernanceOperator('物理二审', ArchiveRole.admin);
    await platform.selectGovernanceOperator(fourth.id);
    await platform.approvePhysicalDisposition(physical.id);
    await platform.selectGovernanceOperator(fifth.id);
    await platform.approvePhysicalDisposition(physical.id);
    await platform.preparePhysicalDisposition(physical.id);
    final recovered = await platform.recoverPhysicalDisposition(physical.id);
    expect(recovered.status, PhysicalDispositionStatus.recovered);
    final handle = sqlite3.open(p.join(platform.root.path, 'archive.sqlite3'));
    try {
      expect(
          handle
              .select('SELECT disposed_at FROM archival_units WHERE id = ?',
                  [item.id])
              .single
              .values
              .single,
          isNotNull);
    } finally {
      handle.dispose();
    }
  });

  test('mixed-scope managed package blocks purge without deleting bytes',
      () async {
    final result = await _ingestTwo(platform, root);
    final item =
        result.units.where((unit) => unit.level == ArchivalLevel.item).first;
    final object = (await platform.getUnitDetail(item.id)).content.single;
    final record = await _request(platform, item.id);
    await _approveAndPrepare(platform, record.id);
    _expireRecoveryWindow(platform, record.id);
    await expectLater(
      platform.purgePhysicalDisposition(
        record.id,
        confirmationUnitId: item.id,
        confirmationPhrase:
            ArchivePhysicalDispositionService.requiredConfirmationPhrase,
      ),
      throwsA(isA<StateError>()),
    );
    final cas = File(p.join(
        platform.root.path,
        'objects',
        object.sha256.substring(0, 2),
        object.sha256.substring(2, 4),
        object.sha256));
    expect(cas.existsSync(), isTrue);
    expect(File(preparedPath(platform, record.id)).existsSync(), isTrue);
  });
}

Future<ArchivalUnit> _ingestSingle(
    ArchivePlatform platform, Directory root) async {
  final source = Directory(p.join(root.path, 'source'))..createSync();
  File(p.join(source.path, 'record.txt'))
      .writeAsStringSync('physical disposition data');
  final result = await platform.ingest(ArchiveIngestRequest(
    repositoryId: platform.repositories.first.id,
    accessionTitle: '物理处置测试',
    source: source.path,
    category: '测试',
    fondsCode: 'F0001',
    seriesCode: 'S001',
    title: '物理处置测试',
    description: '',
    creator: '测试',
    date: '2026',
    keywords: '',
    accessLevel: AccessLevel.internal,
    actor: 'admin',
    acknowledgeDegraded: true,
  ));
  final item =
      result.units.where((unit) => unit.level == ArchivalLevel.item).single;
  final policy = await platform.createRetentionPolicy(
    code: 'P0-${DateTime.now().microsecondsSinceEpoch}',
    name: '到期处置',
    trigger: RetentionTrigger.creation,
    years: 0,
    permanent: false,
  );
  await platform.assignRetentionPolicy(item.id, policy.id);
  return item;
}

Future<ArchiveIngestResult> _ingestTwo(
    ArchivePlatform platform, Directory root) async {
  final source = Directory(p.join(root.path, 'source'))..createSync();
  File(p.join(source.path, 'one.txt')).writeAsStringSync('one');
  File(p.join(source.path, 'two.txt')).writeAsStringSync('two');
  final result = await platform.ingest(ArchiveIngestRequest(
    repositoryId: platform.repositories.first.id,
    accessionTitle: '混合范围测试',
    source: source.path,
    category: '测试',
    fondsCode: 'F0001',
    seriesCode: 'S001',
    title: '混合范围测试',
    description: '',
    creator: '测试',
    date: '2026',
    keywords: '',
    accessLevel: AccessLevel.internal,
    actor: 'admin',
    acknowledgeDegraded: true,
  ));
  final item =
      result.units.where((unit) => unit.level == ArchivalLevel.item).first;
  final policy = await platform.createRetentionPolicy(
    code: 'P0-${DateTime.now().microsecondsSinceEpoch}',
    name: '到期处置',
    trigger: RetentionTrigger.creation,
    years: 0,
    permanent: false,
  );
  await platform.assignRetentionPolicy(item.id, policy.id);
  return result;
}

Future<PhysicalDispositionRecord> _request(
        ArchivePlatform platform, String unitId) =>
    platform.requestPhysicalDisposition(unitId, '测试永久删除', recoveryDays: 1);

Future<PhysicalDispositionRecord> _approveAndPrepare(
    ArchivePlatform platform, String id) async {
  final second =
      await platform.createGovernanceOperator('二级管理员', ArchiveRole.admin);
  final third =
      await platform.createGovernanceOperator('三级管理员', ArchiveRole.admin);
  await platform.selectGovernanceOperator(second.id);
  await platform.approvePhysicalDisposition(id);
  await platform.selectGovernanceOperator(third.id);
  await platform.approvePhysicalDisposition(id);
  await platform.preparePhysicalDisposition(id);
  return platform.physicalDisposition(id)!;
}

void _expireRecoveryWindow(ArchivePlatform platform, String id) {
  final handle = sqlite3.open(p.join(platform.root.path, 'archive.sqlite3'));
  try {
    handle.execute(
        'UPDATE physical_dispositions SET purge_after = ? WHERE id = ?',
        [DateTime.utc(2020).microsecondsSinceEpoch, id]);
  } finally {
    handle.dispose();
  }
}

String preparedPath(ArchivePlatform platform, String id) =>
    p.join(platform.root.parent.path, 'archive7-recovery', '$id.a7recover');

class _MemorySecrets
    implements ArchiveAuditSecretStore, ArchiveRecoverySecretStore {
  final Map<String, String> values = {};

  @override
  Future<String?> lookup(String target) async => values[target];

  @override
  Future<bool> save(String target, String secret, {String note = ''}) async {
    values[target] = secret;
    return true;
  }

  @override
  Future<bool> remove(String target) async => values.remove(target) != null;
}
