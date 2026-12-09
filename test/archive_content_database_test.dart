import 'dart:convert';
import 'dart:io';

import 'package:archive7/core/archive/archive_database.dart';
import 'package:archive7/core/archive/archive_models.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

void main() {
  late Directory root;
  late ArchiveDatabase database;
  late ArchivalUnit unit;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('a7-content-db-');
    database = ArchiveDatabase(root);
    await database.open();
    database.ensureOrganization('内容治理测试馆');
    final repository = database.ensureDefaultRepository();
    database.insertAccession(Accession(
      id: 'accession',
      repositoryId: repository.id,
      title: '来源批次',
      source: 'test',
      status: AccessionStatus.ingested,
      createdAt: DateTime.utc(2026, 1, 1),
      createdBy: 'admin',
    ));
    unit = ArchivalUnit(
      id: 'unit',
      repositoryId: repository.id,
      accessionId: 'accession',
      parentId: null,
      level: ArchivalLevel.item,
      archiveNumber: 'F0001',
      title: '合同审签件',
      description: '',
      accessLevel: AccessLevel.internal,
      createdAt: DateTime.utc(2026, 1, 1),
    );
    database.insertUnit(unit);
  });

  tearDown(() async {
    await database.close();
    await root.delete(recursive: true);
  });

  test('v6 upgrades to v7 without losing existing records', () async {
    final intake = _intake(database);
    database.insertContentIntake(intake);
    await database.close();
    final handle = sqlite3.open(p.join(root.path, 'archive.sqlite3'));
    handle.execute('DROP TABLE physical_dispositions');
    handle.execute('PRAGMA user_version = 6');
    handle.dispose();

    database = ArchiveDatabase(root);
    await database.open();
    expect(database.userVersion, 7);
    expect(database.contentIntakes().single.id, intake.id);
    expect(database.unitById('unit').title, '合同审签件');
    expect(database.physicalDispositions(), isEmpty);
  });

  test('source proofs and suggestions persist, filter, and review atomically',
      () async {
    final intake = _intake(database);
    database.insertContentIntake(intake);
    final suggestion = _suggestion(intake.id, unit.id);
    database.insertClassificationSuggestion(suggestion);

    expect(database.contentIntakeById(intake.id)!.proofSha256,
        sha256Of(intake.proofJson));
    expect(database.contentIntakes(sourceType: ContentSourceType.email),
        hasLength(1));
    expect(database.contentIntakes(limit: 0), isEmpty);
    expect(
        database.classificationSuggestions(
            unitId: unit.id,
            status: ClassificationSuggestionStatus.pending,
            accessLevels: [AccessLevel.internal]),
        hasLength(1));
    expect(
        database.classificationSuggestions(
            accessLevels: [AccessLevel.confidential]),
        isEmpty);
    expect(
        database.classificationSuggestionById(suggestion.id,
            accessLevels: [AccessLevel.internal]),
        isNotNull);

    final reviewed = ClassificationSuggestion(
      id: suggestion.id,
      intakeId: suggestion.intakeId,
      unitId: suggestion.unitId,
      suggestedTitle: suggestion.suggestedTitle,
      suggestedCategory: suggestion.suggestedCategory,
      suggestedKeywords: suggestion.suggestedKeywords,
      suggestedAccessLevel: suggestion.suggestedAccessLevel,
      confidence: suggestion.confidence,
      reasonsJson: suggestion.reasonsJson,
      evidenceJson: suggestion.evidenceJson,
      unitFingerprint: suggestion.unitFingerprint,
      status: ClassificationSuggestionStatus.corrected,
      correctionJson: '{"category":"合同协议"}',
      reviewedBy: 'admin',
      reviewedAt: DateTime.utc(2026, 1, 2),
      createdAt: suggestion.createdAt,
    );
    database.updateClassificationSuggestion(reviewed);
    database.updateUnitClassification(ArchivalUnit(
      id: unit.id,
      repositoryId: unit.repositoryId,
      accessionId: unit.accessionId,
      parentId: null,
      level: unit.level,
      archiveNumber: unit.archiveNumber,
      title: '合同审签件（纠偏）',
      description: unit.description,
      accessLevel: AccessLevel.restricted,
      createdAt: unit.createdAt,
    ));
    expect(database.unitById('unit').title, '合同审签件（纠偏）');
    expect(database.classificationSuggestionById(suggestion.id)!.status,
        ClassificationSuggestionStatus.corrected);
  });

  test('v6 records survive standalone snapshot', () async {
    final intake = _intake(database);
    database.insertContentIntake(intake);
    database.insertClassificationSuggestion(_suggestion(intake.id, unit.id));
    final snapshot = File(p.join(root.path, 'snapshot', 'archive.sqlite3'));
    await database.snapshotTo(snapshot);
    await database.close();
    final restored = ArchiveDatabase(snapshot.parent);
    addTearDown(restored.close);
    await restored.open();
    expect(restored.userVersion, 7);
    expect(restored.contentIntakes().single.id, intake.id);
    expect(restored.classificationSuggestions().single.intakeId, intake.id);
  });
}

ContentIntakeRecord _intake(ArchiveDatabase database) {
  const proof = '{"schemaVersion":"archive7.email-intake-proof/1"}';
  return ContentIntakeRecord(
    id: 'intake',
    sourceType: ContentSourceType.email,
    sourceRef: 'message@example.test',
    title: '测试邮件',
    status: ContentIntakeStatus.ingested,
    proofJson: proof,
    proofSha256: sha256Of(proof),
    unitIdsJson: '["unit"]',
    objectIdsJson: '["object"]',
    error: '',
    createdAt: DateTime.utc(2026, 1, 1),
    createdBy: 'admin',
  );
}

ClassificationSuggestion _suggestion(String intakeId, String unitId) =>
    ClassificationSuggestion(
      id: 'suggestion',
      intakeId: intakeId,
      unitId: unitId,
      suggestedTitle: '合同审签件',
      suggestedCategory: '合同协议',
      suggestedKeywords: const ['合同', '审签'],
      suggestedAccessLevel: AccessLevel.restricted,
      confidence: 0.82,
      reasonsJson: '["命中合同词表"]',
      evidenceJson: '{"contentIds":["object"]}',
      unitFingerprint: List.filled(64, 'a').join(),
      status: ClassificationSuggestionStatus.pending,
      correctionJson: '{}',
      reviewedBy: null,
      reviewedAt: null,
      createdAt: DateTime.utc(2026, 1, 1),
    );

String sha256Of(String value) => sha256.convert(utf8.encode(value)).toString();
