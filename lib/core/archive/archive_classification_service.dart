import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'archive_database.dart';
import 'archive_models.dart';
import 'archive_support.dart';

class ArchiveClassificationService {
  ArchiveClassificationService(this.database);

  final ArchiveDatabase database;

  Future<ClassificationSuggestion> generateForUnit(
    ArchivalUnit unit, {
    String? intakeId,
    ContentSourceType? sourceType,
  }) async {
    final metadata =
        database.metadataFor(database.organization.id, 'unit', unit.id);
    final content = database.contentForUnit(unit.id);
    final existing =
        database.classificationSuggestions(unitId: unit.id, limit: 20);
    final inferredSource = existing
        .map((item) => item.evidence['sourceType'])
        .whereType<String>()
        .firstOrNull;
    final effectiveSourceType = sourceType ??
        ContentSourceType.values
            .where((type) => type.name == inferredSource)
            .firstOrNull;
    final evidence = <String, Object?>{
      'contentIds': [for (final item in content) item.id],
      'sourceSha256': [for (final item in content) item.sha256],
      'sourceType': effectiveSourceType?.name,
      'extractors': <String>[],
      'matchedTerms': <String>[],
    };
    final searchable = StringBuffer()
      ..writeln(unit.title)
      ..writeln(unit.description)
      ..writeAll([for (final item in content) item.name], '\n');
    for (final item in content) {
      final index = database.contentIndexFor(item.id);
      if (index == null || index.status != ContentIndexStatus.indexed) continue;
      (evidence['extractors'] as List<String>).add(index.extractor);
      searchable.writeln(index.text);
    }
    final text = searchable.toString().toLowerCase();
    final metadataCategory = _metadata(metadata, 'category');
    final matched = <String>{};
    final scores = <String, double>{};
    for (final rule in _rules) {
      var hits = 0;
      for (final term in rule.terms) {
        if (text.contains(term.toLowerCase())) {
          matched.add(term);
          hits++;
        }
      }
      if (hits == 0) continue;
      scores[rule.category] = (scores[rule.category] ?? 0) + hits * 0.11;
      if (metadataCategory.isNotEmpty &&
          rule.terms.contains(metadataCategory.toLowerCase())) {
        scores[rule.category] = scores[rule.category]! + 0.2;
      }
    }
    final category = scores.isEmpty
        ? '综合文书'
        : scores.entries.reduce((a, b) => a.value >= b.value ? a : b).key;
    final reasons = <String>[
      if (scores.isEmpty) '未命中分类词表，保留为综合文书待人工复核',
      if (scores.isNotEmpty) '依据文件名、题名、已有元数据和全文索引命中分类词表',
      if (effectiveSourceType != null)
        '来源类型：${_sourceLabel(effectiveSourceType)}',
      '自动建议不会直接修改档案；采纳或纠偏由人工完成',
    ];
    var confidence = scores.isEmpty ? 0.25 : (scores[category] ?? 0.2) + 0.2;
    if (effectiveSourceType != null) confidence += 0.05;
    if (matched.length >= 3) confidence += 0.1;
    final existingKeywords = _splitKeywords(_metadata(metadata, 'keywords'));
    final keywords = <String>{
      ...existingKeywords,
      ...matched.take(12),
    }.take(24).toList(growable: false);
    var access = unit.accessLevel;
    if (const {'财务凭证', '合同协议', '人事档案'}.contains(category) &&
        _sensitivity(access) < _sensitivity(AccessLevel.restricted)) {
      access = AccessLevel.restricted;
      reasons.add('财务、合同或人事内容建议至少按内部受限访问');
    }
    if (matched
            .any((term) => const {'身份证', '银行卡', '病历', '病历号'}.contains(term)) &&
        _sensitivity(access) < _sensitivity(AccessLevel.confidential)) {
      access = AccessLevel.confidential;
      reasons.add('命中敏感标识词，建议按秘密级访问');
    }
    evidence['matchedTerms'] = matched.take(24).toList(growable: false);
    final fingerprint =
        _fingerprint(unit, metadata, content, effectiveSourceType);
    final pending = database
        .classificationSuggestions(
          unitId: unit.id,
          status: ClassificationSuggestionStatus.pending,
          limit: 20,
        )
        .where((item) => item.unitFingerprint == fingerprint)
        .toList(growable: false);
    if (pending.isNotEmpty) return pending.first;
    final suggestion = ClassificationSuggestion(
      id: newArchiveId('classification'),
      intakeId: intakeId,
      unitId: unit.id,
      suggestedTitle: _cleanTitle(unit.title),
      suggestedCategory: category,
      suggestedKeywords: keywords,
      suggestedAccessLevel: access,
      confidence: confidence.clamp(0.05, 0.95),
      reasonsJson: canonicalJson(reasons),
      evidenceJson: canonicalJson(evidence),
      unitFingerprint: fingerprint,
      status: ClassificationSuggestionStatus.pending,
      correctionJson: '{}',
      reviewedBy: null,
      reviewedAt: null,
      createdAt: DateTime.now().toUtc(),
    );
    database.insertClassificationSuggestion(suggestion);
    return database.classificationSuggestionById(suggestion.id)!;
  }

  Future<ClassificationSuggestion> review({
    required String suggestionId,
    required bool accept,
    required ArchiveRole actorRole,
    String actor = '',
    String? title,
    String? category,
    List<String>? keywords,
    AccessLevel? accessLevel,
    String? note,
  }) async {
    if (actor.trim().isEmpty) {
      throw const FormatException('Reviewer is required');
    }
    final suggestion = database.classificationSuggestionById(suggestionId);
    if (suggestion == null) {
      throw StateError('Classification suggestion not found');
    }
    if (suggestion.status != ClassificationSuggestionStatus.pending) {
      throw StateError('Classification suggestion has already been reviewed');
    }
    final sourceName = suggestion.evidence['sourceType'];
    final sourceType = ContentSourceType.values
        .where((type) => type.name == sourceName)
        .firstOrNull;
    if (!accept && (note == null || note.trim().isEmpty)) {
      throw const FormatException('Rejection reason is required');
    }
    final corrected = title != null ||
        category != null ||
        keywords != null ||
        accessLevel != null;
    final targetTitle = _cleanTitle(title ?? suggestion.suggestedTitle);
    final targetCategory = (category ?? suggestion.suggestedCategory).trim();
    if (targetTitle.isEmpty || targetCategory.isEmpty) {
      throw const FormatException('Title and category are required');
    }
    final targetKeywords =
        _normalizeKeywords(keywords ?? suggestion.suggestedKeywords);
    final targetAccess = accessLevel ?? suggestion.suggestedAccessLevel;
    final reviewedAt = DateTime.now().toUtc();
    final correction = <String, Object?>{
      if (accept) ...{
        'title': targetTitle,
        'category': targetCategory,
        'keywords': targetKeywords,
        'accessLevel': targetAccess.name,
      },
      if (note != null && note.trim().isNotEmpty) 'note': note.trim(),
      'previousFingerprint': suggestion.unitFingerprint,
    };
    final updated = ClassificationSuggestion(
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
      status: accept
          ? (corrected
              ? ClassificationSuggestionStatus.corrected
              : ClassificationSuggestionStatus.accepted)
          : ClassificationSuggestionStatus.rejected,
      correctionJson: canonicalJson(correction),
      reviewedBy: actor,
      reviewedAt: reviewedAt,
      createdAt: suggestion.createdAt,
    );
    database.transaction(() {
      final unit = database.unitById(suggestion.unitId, includeDisposed: true);
      final metadata =
          database.metadataFor(database.organization.id, 'unit', unit.id);
      final content = database.contentForUnit(unit.id);
      if (unit.disposedAt != null ||
          _fingerprint(unit, metadata, content, sourceType) !=
              suggestion.unitFingerprint) {
        throw StateError('Archival unit changed; regenerate the suggestion');
      }
      if (accept &&
          _sensitivity(targetAccess) < _sensitivity(unit.accessLevel) &&
          actorRole != ArchiveRole.admin) {
        throw StateError(
            'Reducing access restrictions requires an administrator');
      }
      if (accept) {
        database.updateUnitClassification(ArchivalUnit(
          id: unit.id,
          repositoryId: unit.repositoryId,
          accessionId: unit.accessionId,
          parentId: unit.parentId,
          level: unit.level,
          archiveNumber: unit.archiveNumber,
          title: targetTitle,
          description: unit.description,
          accessLevel: targetAccess,
          createdAt: unit.createdAt,
          disposedAt: unit.disposedAt,
          dispositionId: unit.dispositionId,
        ));
        database.insertMetadata(ArchiveMetadata(
          id: newArchiveId('metadata'),
          subjectType: 'unit',
          subjectId: unit.id,
          schemaVersion: 'archive7.classification/1',
          key: 'category',
          value: targetCategory,
        ));
        database.insertMetadata(ArchiveMetadata(
          id: newArchiveId('metadata'),
          subjectType: 'unit',
          subjectId: unit.id,
          schemaVersion: 'archive7.classification/1',
          key: 'keywords',
          value: targetKeywords.join(','),
        ));
        database.reindexUnit(database.unitById(unit.id));
      }
      database.completeClassificationReview(
        updated,
        expectedFingerprint: suggestion.unitFingerprint,
      );
      database.appendAudit(
        actor: actor,
        action: accept ? 'classification.review' : 'classification.reject',
        subjectType: 'unit',
        subjectId: unit.id,
        payload: {
          'suggestionId': suggestion.id,
          'status': updated.status.name,
          'category': accept ? targetCategory : null,
          'accessLevel': accept ? targetAccess.name : null,
          'corrected': corrected,
        },
      );
    });
    return database.classificationSuggestionById(suggestion.id)!;
  }

  static String _metadata(List<ArchiveMetadata> metadata, String key) =>
      metadata
          .where((item) => item.key == key)
          .map((item) => item.value)
          .join(' ');

  String _fingerprint(
    ArchivalUnit unit,
    List<ArchiveMetadata> metadata,
    List<ContentObject> content,
    ContentSourceType? sourceType,
  ) {
    final material = canonicalJson({
      'rulesVersion': 1,
      'sourceType': sourceType?.name,
      'title': unit.title,
      'description': unit.description,
      'accessLevel': unit.accessLevel.name,
      'category': _metadata(metadata, 'category'),
      'keywords': _metadata(metadata, 'keywords'),
      'content': [
        for (final item in content)
          () {
            final index = database.contentIndexFor(item.id);
            return {
              'id': item.id,
              'name': item.name,
              'mime': item.mime,
              'sha256': item.sha256,
              'accessLevel': item.accessLevel.name,
              'index': index == null
                  ? null
                  : {
                      'textSha256':
                          sha256.convert(utf8.encode(index.text)).toString(),
                      'sourceSha256': index.sourceSha256,
                      'status': index.status.name,
                      'extractor': index.extractor,
                      'updatedAt': index.updatedAt.toUtc().toIso8601String(),
                    },
            };
          }(),
      ],
    });
    return sha256.convert(utf8.encode(material)).toString();
  }
}

const _rules = <_ClassificationRule>[
  _ClassificationRule(
      '财务凭证', ['发票', '报销', '凭证', '会计', '账目', 'invoice', 'receipt']),
  _ClassificationRule('合同协议', ['合同', '协议', '契约', 'contract', 'agreement']),
  _ClassificationRule('人事档案', [
    '简历',
    '入职',
    '离职',
    '社保',
    '工资',
    '员工',
    '身份证',
    '银行卡',
    '病历',
    'personnel',
    'employee',
  ]),
  _ClassificationRule('会议文书', ['会议', '纪要', '议程', 'meeting', 'minutes']),
  _ClassificationRule('行政许可', ['许可', '批复', '执照', '许可证', 'permit', 'license']),
  _ClassificationRule(
      '科技项目', ['项目', '课题', '专利', '科研', 'project', 'research', 'patent']),
  _ClassificationRule('财务凭证', ['银行', '对账单', 'bank statement']),
];

class _ClassificationRule {
  const _ClassificationRule(this.category, this.terms);

  final String category;
  final List<String> terms;
}

String _sourceLabel(ContentSourceType type) => switch (type) {
      ContentSourceType.email => '邮箱',
      ContentSourceType.oa => 'OA',
      ContentSourceType.scanner => '扫描仪',
      ContentSourceType.manual => '人工导入',
    };

int _sensitivity(AccessLevel level) => switch (level) {
      AccessLevel.public => 0,
      AccessLevel.internal => 1,
      AccessLevel.restricted => 2,
      AccessLevel.confidential => 3,
    };

List<String> _splitKeywords(String value) => value
    .split(RegExp(r'[,，;；\n]+'))
    .map((item) => item.trim())
    .where((item) => item.isNotEmpty)
    .take(24)
    .toList(growable: false);

List<String> _normalizeKeywords(List<String> values) => <String>{
      for (final value in values) ..._splitKeywords(value),
    }.take(24).toList(growable: false);

String _cleanTitle(String value) {
  final clean = value.replaceAll(RegExp(r'[\x00-\x1f]'), ' ').trim();
  return clean.length <= 200 ? clean : clean.substring(0, 200);
}
