import 'dart:convert';
import 'dart:io';

import 'package:archive7/core/archive/archive_audit_key_store.dart';
import 'package:archive7/core/archive/archive_classification_service.dart';
import 'package:archive7/core/archive/archive_content_intake_service.dart';
import 'package:archive7/core/archive/archive_database.dart';
import 'package:archive7/core/archive/archive_models.dart';
import 'package:archive7/core/archive/archive_object_store.dart';
import 'package:archive7/core/archive/archive_platform.dart';
import 'package:archive7/core/archive/archive_professional_index_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory root;
  late ArchivePlatform platform;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('a7-content-platform-');
    platform = await ArchivePlatform.open(
      dataDirectory: Directory(p.join(root.path, 'data')),
      auditKeyStore: ArchiveAuditKeyStore(
        Directory(p.join(root.path, 'data')),
        secrets: _MemorySecrets(),
      ),
    );
  });

  tearDown(() async {
    await platform.close();
    await root.delete(recursive: true);
  });

  test(
      'email intake preserves MIME, indexes text, and creates pending suggestions',
      () async {
    final email = File(p.join(root.path, 'contract.eml'));
    await email.writeAsString('''From: finance@example.test
To: archive@example.test
Subject: 采购合同审签
Message-ID: <contract-1@example.test>
MIME-Version: 1.0
Content-Type: multipart/mixed; boundary="b"

--b
Content-Type: text/plain; charset=utf-8

采购合同审签，请财务复核。
--b
Content-Type: text/plain
Content-Disposition: attachment; filename="invoice.txt"

发票金额 128.00
--b--
''');
    final record = await platform.importEmailContent(
      email,
      _options(platform),
    );
    expect(record.status, ContentIntakeStatus.ingested, reason: record.error);
    expect(record.sourceType, ContentSourceType.email);
    expect(record.objectIds, hasLength(3));
    final proof = jsonDecode(record.proofJson) as Map<String, dynamic>;
    expect(proof['messageId'], '<contract-1@example.test>');
    expect(proof['files'], hasLength(3));
    expect(platform.contentIntakes().single.id, record.id);

    final units = <ArchivalUnit>[];
    for (final id in record.unitIds) {
      units.add((await platform.getUnitDetail(id)).unit);
    }
    final items =
        units.where((unit) => unit.level == ArchivalLevel.item).toList();
    expect(items.map((unit) => unit.title),
        containsAll(['email-source.eml', 'email-body.txt', 'invoice.txt']));
    final pending = platform.classificationSuggestions(
      status: ClassificationSuggestionStatus.pending,
    );
    expect(pending, isNotEmpty);
    expect(pending.map((item) => item.suggestedCategory),
        contains(anyOf('合同协议', '财务凭证')));
    expect(
        pending.every(
            (item) => item.status == ClassificationSuggestionStatus.pending),
        isTrue);
    expect(pending.first.evidence.toString(), isNot(contains('采购合同审签，请')));
    final regenerated =
        await platform.regenerateClassificationSuggestions(null);
    expect(
        platform.classificationSuggestions(
          status: ClassificationSuggestionStatus.pending,
        ),
        hasLength(pending.length));
    expect(regenerated.every((item) => item.evidence['sourceType'] == 'email'),
        isTrue);
    expect(await platform.verifyAuditChain(), isTrue);
  });

  test('human acceptance and correction update metadata and audit history',
      () async {
    final record = await _importContract(platform, root);
    final pending = platform.classificationSuggestions(
      status: ClassificationSuggestionStatus.pending,
    );
    final contract =
        pending.firstWhere((item) => item.suggestedCategory == '合同协议');
    final accepted = await platform.reviewClassificationSuggestion(
      contract.id,
      accept: true,
    );
    expect(accepted.status, ClassificationSuggestionStatus.accepted);
    final acceptedUnit = (await platform.getUnitDetail(contract.unitId)).unit;
    expect(await _metadata(platform, contract.unitId, 'category'), '合同协议');
    expect(acceptedUnit.accessLevel, AccessLevel.restricted);

    final finance =
        pending.firstWhere((item) => item.suggestedCategory == '财务凭证');
    final corrected = await platform.reviewClassificationSuggestion(
      finance.id,
      accept: true,
      title: '采购发票（人工纠偏）',
      category: '财务凭证',
      keywords: ['采购', '发票', '已复核'],
      accessLevel: AccessLevel.confidential,
    );
    expect(corrected.status, ClassificationSuggestionStatus.corrected);
    expect((await platform.getUnitDetail(finance.unitId)).unit.title,
        '采购发票（人工纠偏）');
    expect(
        await _metadata(platform, finance.unitId, 'keywords'), contains('已复核'));
    expect((await platform.getUnitDetail(finance.unitId)).unit.accessLevel,
        AccessLevel.confidential);
    expect(await platform.verifyAuditChain(), isTrue);
    expect(record.id, isNotEmpty);
  });

  test('rejection requires a reason and stale suggestions cannot be applied',
      () async {
    await _importContract(platform, root);
    final pending = platform.classificationSuggestions(
      status: ClassificationSuggestionStatus.pending,
    );
    final suggestion = pending.first;
    await expectLater(
      platform.reviewClassificationSuggestion(suggestion.id, accept: false),
      throwsA(isA<FormatException>()),
    );
    final rejected = await platform.reviewClassificationSuggestion(
      suggestion.id,
      accept: false,
      note: '分类依据不足',
    );
    expect(rejected.status, ClassificationSuggestionStatus.rejected);

    final stale = platform
        .classificationSuggestions(
          status: ClassificationSuggestionStatus.pending,
        )
        .first;
    final external = ArchiveDatabase(platform.root);
    await external.open();
    final current = external.unitById(stale.unitId);
    external.updateUnitClassification(ArchivalUnit(
      id: current.id,
      repositoryId: current.repositoryId,
      accessionId: current.accessionId,
      parentId: current.parentId,
      level: current.level,
      archiveNumber: current.archiveNumber,
      title: '${current.title}（外部变更）',
      description: current.description,
      accessLevel: current.accessLevel,
      createdAt: current.createdAt,
    ));
    await external.close();
    await expectLater(
      platform.reviewClassificationSuggestion(stale.id, accept: true),
      throwsA(isA<StateError>()),
    );
  });

  test('index text changes invalidate suggestions and can raise sensitivity',
      () async {
    await _importContract(platform, root);
    final pending = platform.classificationSuggestions(
      status: ClassificationSuggestionStatus.pending,
    );
    final original =
        pending.firstWhere((item) => item.suggestedCategory == '合同协议');
    final detail = await platform.getUnitDetail(original.unitId);
    final body =
        detail.content.firstWhere((item) => item.name == 'email-body.txt');
    final external = ArchiveDatabase(platform.root);
    await external.open();
    final index = external.contentIndexFor(body.id)!;
    external.upsertContentIndex(ContentIndexEntry(
      contentId: body.id,
      text: '${index.text} 身份证 银行卡',
      sourceSha256: index.sourceSha256,
      extractor: index.extractor,
      status: ContentIndexStatus.indexed,
      updatedAt: index.updatedAt.add(const Duration(seconds: 1)),
    ));
    await external.close();

    await platform.regenerateClassificationSuggestions(null);
    final refreshed = platform.classificationSuggestions(
      unitId: original.unitId,
      status: ClassificationSuggestionStatus.pending,
    );
    expect(refreshed, hasLength(2));
    expect(
        refreshed.any(
            (item) => item.suggestedAccessLevel == AccessLevel.confidential),
        isTrue);
    await expectLater(
      platform.reviewClassificationSuggestion(original.id, accept: true),
      throwsA(isA<StateError>()),
    );
  });

  test('interrupted received intake is recovered after reopening', () async {
    final record = await _importContract(platform, root);
    final external = ArchiveDatabase(platform.root);
    await external.open();
    final stored = external.contentIntakeById(record.id)!;
    external.updateContentIntake(ContentIntakeRecord(
      id: stored.id,
      sourceType: stored.sourceType,
      sourceRef: stored.sourceRef,
      title: stored.title,
      status: ContentIntakeStatus.received,
      proofJson: stored.proofJson,
      proofSha256: stored.proofSha256,
      unitIdsJson: '[]',
      objectIdsJson: '[]',
      error: '',
      createdAt: stored.createdAt,
      createdBy: stored.createdBy,
    ));
    await external.close();
    await platform.close();
    platform = await ArchivePlatform.open(
      dataDirectory: platform.root,
      auditKeyStore: ArchiveAuditKeyStore(
        platform.root,
        secrets: _MemorySecrets(),
      ),
    );
    final recovered =
        platform.contentIntakes().singleWhere((item) => item.id == record.id);
    expect(recovered.status, ContentIntakeStatus.ingested);
    expect(recovered.unitIds, isNotEmpty);
    expect(jsonDecode(recovered.proofJson)['recoveredAt'], isNotNull);
  });

  test('reader cannot intake or review and receives redacted source proof',
      () async {
    final record = await _importContract(platform, root);
    final finance = platform
        .classificationSuggestions(
          status: ClassificationSuggestionStatus.pending,
        )
        .firstWhere((item) => item.suggestedCategory == '财务凭证');
    await platform.reviewClassificationSuggestion(
      finance.id,
      accept: true,
      accessLevel: AccessLevel.confidential,
    );
    await platform.setRole(ArchiveRole.reader);
    await expectLater(
      platform.importEmailContent(
        File(p.join(root.path, 'missing.eml')),
        _options(platform),
      ),
      throwsA(isA<ArchiveAccessDeniedException>()),
    );
    await expectLater(
      platform.regenerateClassificationSuggestions(null),
      throwsA(isA<ArchiveAccessDeniedException>()),
    );
    final suggestion = platform
        .classificationSuggestions(
          status: ClassificationSuggestionStatus.pending,
        )
        .first;
    await expectLater(
      platform.reviewClassificationSuggestion(suggestion.id, accept: true),
      throwsA(isA<ArchiveAccessDeniedException>()),
    );
    final visible =
        platform.contentIntakes().singleWhere((item) => item.id == record.id);
    expect(visible.proofJson, '{}');
    expect(visible.sourceRef, 'redacted');
    expect(visible.objectIds, isEmpty);
    expect(visible.unitIds, isNot(contains(finance.unitId)));
    expect(visible.unitIds.length, lessThan(record.unitIds.length));
  });

  test('post-AIP indexing failure keeps intake linked and ingested', () async {
    final database = ArchiveDatabase(platform.root);
    await database.open();
    final email = File(p.join(root.path, 'postprocess.eml'));
    await email.writeAsString('From: a@example.test\n'
        'Subject: postprocess\n'
        'Content-Type: text/plain; charset=utf-8\n\nbody\n');
    final service = ArchiveContentIntakeService(
      database: database,
      contentIndex: _ThrowingIndex(database, ArchiveObjectStore(platform.root)),
      classifier: ArchiveClassificationService(database),
      ingest: (request, {taskId, shouldCancel, onProgress}) async =>
          ArchiveIngestResult(
        package: ArchivePackage(
          id: 'aip-test',
          accessionId: 'accession-test',
          type: ArchivePackageType.aip,
          rootPath: p.join(platform.root.path, 'packages', 'aip-test'),
          manifestPath: p.join(
              platform.root.path, 'packages', 'aip-test', 'manifest.json'),
          status: ArchiveJobStatus.completed,
          createdAt: DateTime.utc(2026, 1, 1),
        ),
        units: const [],
        objects: const [],
        report: ValidationReport(
          id: 'validation-test',
          packageId: 'aip-test',
          valid: true,
          fileCount: 0,
          totalBytes: 0,
          errors: const [],
          createdAt: DateTime.utc(2026, 1, 1),
        ),
      ),
    );
    final record = await service.importEmail(email, _options(platform));
    expect(record.status, ContentIntakeStatus.ingested);
    expect(jsonDecode(record.proofJson)['postProcessingFailure'], isNotNull);
    expect(
        database.contentIntakes().single.status, ContentIntakeStatus.ingested);
    await database.close();
  });

  test('failed email parsing is recorded without creating archival objects',
      () async {
    final email = File(p.join(root.path, 'bad.eml'));
    await email.writeAsString('not an email');
    final before = platform.units.length;
    final record = await platform.importEmailContent(email, _options(platform));
    expect(record.status, ContentIntakeStatus.failed);
    expect(record.error, isNotEmpty);
    expect(platform.units.length, before);
    expect(platform.contentIntakes().single.status, ContentIntakeStatus.failed);
    expect(await platform.verifyAuditChain(), isTrue);
  });
}

Future<ContentIntakeRecord> _importContract(
    ArchivePlatform platform, Directory root) async {
  final email = File(p.join(
      root.path, 'contract-${DateTime.now().microsecondsSinceEpoch}.eml'));
  await email.writeAsString('''From: finance@example.test
To: archive@example.test
Subject: 采购合同
MIME-Version: 1.0
Content-Type: multipart/mixed; boundary="b"

--b
Content-Type: text/plain; charset=utf-8

采购合同审签，请财务复核。
--b
Content-Type: text/plain
Content-Disposition: attachment; filename="invoice.txt"

发票金额 128.00
--b--
''');
  return platform.importEmailContent(email, _options(platform));
}

ArchiveContentIntakeOptions _options(ArchivePlatform platform) =>
    ArchiveContentIntakeOptions(
      repositoryId: platform.repositories.first.id,
      actor: '',
      fondsCode: 'F0001',
      seriesCode: 'S001',
      accessLevel: AccessLevel.internal,
      acknowledgeDegraded: true,
    );

Future<String> _metadata(
        ArchivePlatform platform, String unitId, String key) async =>
    platform.getUnitDetail(unitId).then((detail) => detail.metadata
        .where((item) => item.key == key)
        .map((item) => item.value)
        .join(','));

class _ThrowingIndex extends ArchiveProfessionalIndexService {
  _ThrowingIndex(super.database, super.objectStore);

  @override
  Future<ContentIndexRun> index(
    List<ContentObject> content, {
    bool force = false,
    bool Function()? shouldCancel,
    void Function(ContentIndexProgress)? onProgress,
  }) async {
    throw StateError('simulated index failure');
  }
}

class _MemorySecrets implements ArchiveAuditSecretStore {
  final Map<String, String> values = {};

  @override
  Future<String?> lookup(String target) async => values[target];

  @override
  Future<bool> save(String target, String secret, {String note = ''}) async {
    values[target] = secret;
    return true;
  }
}
