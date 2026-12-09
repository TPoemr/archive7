import 'dart:convert';
import 'dart:io';

enum ArchiveRole { admin, archivist, reader }

enum AccessionStatus {
  draft,
  submitted,
  validating,
  accepted,
  rejected,
  ingested,
  closed,
}

enum ArchivalLevel { fonds, series, file, item }

enum RepresentationRole { original, preservation, access, thumbnail }

enum AccessLevel { internal, restricted, confidential, public }

enum ArchiveJobStatus { queued, running, completed, failed, cancelled }

enum ArchivePackageType { sip, aip, dip }

enum ArchiveTrustState { verified, degraded, blocked, legacyUnassessed }

enum ArchiveRiskLevel { low, medium, high, unknown }

enum ArchiveSecurityState { clean, infected, notScanned, failed }

enum ArchiveValidationState {
  notRequired,
  generatedUnvalidated,
  validated,
  failed,
  legacyUnassessed,
}

enum ArchiveFixityFindingStatus {
  ok,
  missing,
  corrupt,
  quarantined,
  repaired,
  unrepaired,
}

enum RetentionTrigger { creation, closure, event, permanent }

enum RetentionStatus {
  pendingTrigger,
  retained,
  eligible,
  onHold,
  disposed,
}

enum DispositionStatus {
  requested,
  partiallyApproved,
  approved,
  executed,
  rejected,
}

enum PhysicalDispositionStatus {
  requested,
  partiallyApproved,
  approved,
  recoveryWindow,
  purging,
  purged,
  recovered,
  rejected,
  failed,
}

enum ContentIndexStatus { pending, indexed, skipped, failed }

enum DipAccessStatus { requested, approved, rejected, expired, revoked }

enum StandardPackageType { sip, aip, dip }

enum StandardPackageDirection { import, export }

enum StandardPackageStatus { validating, valid, invalid, completed, failed }

enum AuditExportScope { organization, accession, unit }

enum AuditAnchorType { file, https }

enum AuditRecordStatus { completed, verified, failed }

enum ContentSourceType { email, oa, scanner, manual }

enum ContentIntakeStatus { received, ingested, failed }

enum ClassificationSuggestionStatus { pending, accepted, corrected, rejected }

enum ScanColorMode { color, gray, lineart }

enum ScanOutputFormat { png, tiff, jpeg }

class AuditExportRecord {
  const AuditExportRecord({
    required this.id,
    required this.scopeType,
    required this.scopeId,
    required this.rootPath,
    required this.manifestSha256,
    required this.signature,
    required this.eventCount,
    required this.chainHead,
    required this.chainLength,
    required this.createdAt,
  });

  final String id;
  final AuditExportScope scopeType;
  final String scopeId;
  final String rootPath;
  final String manifestSha256;
  final String signature;
  final int eventCount;
  final String chainHead;
  final int chainLength;
  final DateTime createdAt;
}

class AuditAnchorRecord {
  const AuditAnchorRecord({
    required this.id,
    required this.targetType,
    required this.targetUri,
    required this.chainHead,
    required this.chainLength,
    required this.anchoredAt,
    required this.receiptJson,
    required this.receiptSha256,
    required this.signature,
    required this.status,
  });

  final String id;
  final AuditAnchorType targetType;
  final String targetUri;
  final String chainHead;
  final int chainLength;
  final DateTime anchoredAt;
  final String receiptJson;
  final String receiptSha256;
  final String signature;
  final AuditRecordStatus status;
}

class ComplianceReportRecord {
  const ComplianceReportRecord({
    required this.id,
    required this.rootPath,
    required this.reportSha256,
    required this.signature,
    required this.chainHead,
    required this.createdAt,
  });

  final String id;
  final String rootPath;
  final String reportSha256;
  final String signature;
  final String chainHead;
  final DateTime createdAt;
}

class ArchiveContentIntakeOptions {
  const ArchiveContentIntakeOptions({
    required this.repositoryId,
    required this.actor,
    this.fondsCode = 'INTAKE',
    this.seriesCode = 'SOURCE',
    this.accessLevel = AccessLevel.internal,
    this.acknowledgeDegraded = false,
    this.requireAntivirus = false,
    this.title = '',
    this.description = '',
    this.creator = '',
    this.date = '',
    this.keywords = const [],
  });

  final String repositoryId;
  final String actor;
  final String fondsCode;
  final String seriesCode;
  final AccessLevel accessLevel;
  final bool acknowledgeDegraded;
  final bool requireAntivirus;
  final String title;
  final String description;
  final String creator;
  final String date;
  final List<String> keywords;
}

class PreparedContentIntake {
  const PreparedContentIntake({
    required this.directory,
    required this.sourceType,
    required this.sourceRef,
    required this.title,
    required this.proof,
    required this.metadata,
  });

  final Directory directory;
  final ContentSourceType sourceType;
  final String sourceRef;
  final String title;
  final Map<String, Object?> proof;
  final Map<String, String> metadata;
}

class ContentIntakeRecord {
  const ContentIntakeRecord({
    required this.id,
    required this.sourceType,
    required this.sourceRef,
    required this.title,
    required this.status,
    required this.proofJson,
    required this.proofSha256,
    required this.unitIdsJson,
    required this.objectIdsJson,
    required this.error,
    required this.createdAt,
    required this.createdBy,
  });

  final String id;
  final ContentSourceType sourceType;
  final String sourceRef;
  final String title;
  final ContentIntakeStatus status;
  final String proofJson;
  final String proofSha256;
  final String unitIdsJson;
  final String objectIdsJson;
  final String error;
  final DateTime createdAt;
  final String createdBy;

  List<String> get unitIds => (jsonDecode(unitIdsJson) as List).cast<String>();
  List<String> get objectIds =>
      (jsonDecode(objectIdsJson) as List).cast<String>();
}

class ClassificationSuggestion {
  const ClassificationSuggestion({
    required this.id,
    required this.intakeId,
    required this.unitId,
    required this.suggestedTitle,
    required this.suggestedCategory,
    required this.suggestedKeywords,
    required this.suggestedAccessLevel,
    required this.confidence,
    required this.reasonsJson,
    required this.evidenceJson,
    required this.unitFingerprint,
    required this.status,
    required this.correctionJson,
    required this.reviewedBy,
    required this.reviewedAt,
    required this.createdAt,
  });

  final String id;
  final String? intakeId;
  final String unitId;
  final String suggestedTitle;
  final String suggestedCategory;
  final List<String> suggestedKeywords;
  final AccessLevel suggestedAccessLevel;
  final double confidence;
  final String reasonsJson;
  final String evidenceJson;
  final String unitFingerprint;
  final ClassificationSuggestionStatus status;
  final String correctionJson;
  final String? reviewedBy;
  final DateTime? reviewedAt;
  final DateTime createdAt;

  List<String> get reasons => (jsonDecode(reasonsJson) as List).cast<String>();
  Map<String, Object?> get evidence =>
      (jsonDecode(evidenceJson) as Map).cast<String, Object?>();
  Map<String, Object?> get correction =>
      (jsonDecode(correctionJson) as Map).cast<String, Object?>();
}

class ContentIndexEntry {
  const ContentIndexEntry({
    required this.contentId,
    required this.text,
    required this.sourceSha256,
    required this.extractor,
    required this.status,
    required this.updatedAt,
  });

  final String contentId;
  final String text;
  final String sourceSha256;
  final String extractor;
  final ContentIndexStatus status;
  final DateTime updatedAt;
}

class DipAccessRequest {
  const DipAccessRequest({
    required this.id,
    required this.unitId,
    required this.requestedBy,
    required this.reason,
    required this.status,
    required this.createdAt,
    this.watermark,
    this.requestedExpiresAt,
    this.approvedBy,
    this.approvedAt,
    this.rejectedReason,
  });

  final String id;
  final String unitId;
  final String requestedBy;
  final String reason;
  final DipAccessStatus status;
  final DateTime createdAt;
  final String? watermark;
  final DateTime? requestedExpiresAt;
  final String? approvedBy;
  final DateTime? approvedAt;
  final String? rejectedReason;

  bool get active => status == DipAccessStatus.approved;
}

class InteroperabilityPackage {
  const InteroperabilityPackage({
    required this.id,
    required this.packageType,
    required this.direction,
    required this.rootPath,
    required this.manifestSha256,
    required this.status,
    required this.detailsJson,
    required this.createdAt,
  });

  final String id;
  final StandardPackageType packageType;
  final StandardPackageDirection direction;
  final String rootPath;
  final String manifestSha256;
  final StandardPackageStatus status;
  final String detailsJson;
  final DateTime createdAt;
}

class ArchiveOperator {
  const ArchiveOperator({
    required this.id,
    required this.name,
    required this.role,
    required this.active,
    required this.createdAt,
  });

  final String id;
  final String name;
  final ArchiveRole role;
  final bool active;
  final DateTime createdAt;
}

class RetentionPolicy {
  const RetentionPolicy({
    required this.id,
    required this.code,
    required this.name,
    required this.trigger,
    required this.years,
    required this.permanent,
    required this.createdAt,
  });

  final String id;
  final String code;
  final String name;
  final RetentionTrigger trigger;
  final int years;
  final bool permanent;
  final DateTime createdAt;
}

class RetentionAssignment {
  const RetentionAssignment({
    required this.unitId,
    required this.policyId,
    required this.triggerDate,
    required this.dueAt,
    required this.status,
    required this.assignedBy,
    required this.assignedAt,
  });

  final String unitId;
  final String policyId;
  final DateTime? triggerDate;
  final DateTime? dueAt;
  final RetentionStatus status;
  final String assignedBy;
  final DateTime assignedAt;
}

class RetentionEvent {
  const RetentionEvent({
    required this.id,
    required this.unitId,
    required this.eventType,
    required this.occurredAt,
    required this.actor,
    required this.detailsJson,
  });

  final String id;
  final String unitId;
  final String eventType;
  final DateTime occurredAt;
  final String actor;
  final String detailsJson;
}

class LegalHold {
  const LegalHold({
    required this.id,
    required this.unitId,
    required this.reason,
    required this.createdBy,
    required this.createdAt,
    this.releasedBy,
    this.releasedAt,
    this.releaseReason,
  });

  final String id;
  final String unitId;
  final String reason;
  final String createdBy;
  final DateTime createdAt;
  final String? releasedBy;
  final DateTime? releasedAt;
  final String? releaseReason;

  bool get active => releasedAt == null;
}

class DispositionRequest {
  const DispositionRequest({
    required this.id,
    required this.unitId,
    required this.policySnapshotJson,
    required this.dueAt,
    required this.requestedBy,
    required this.requestedAt,
    required this.status,
    this.approval1By,
    this.approval1At,
    this.approval2By,
    this.approval2At,
    this.executedBy,
    this.executedAt,
    this.certificatePath,
    this.certificateSha256,
    this.snapshotPath,
  });

  final String id;
  final String unitId;
  final String policySnapshotJson;
  final DateTime dueAt;
  final String requestedBy;
  final DateTime requestedAt;
  final DispositionStatus status;
  final String? approval1By;
  final DateTime? approval1At;
  final String? approval2By;
  final DateTime? approval2At;
  final String? executedBy;
  final DateTime? executedAt;
  final String? certificatePath;
  final String? certificateSha256;
  final String? snapshotPath;
}

class PhysicalDispositionRecord {
  const PhysicalDispositionRecord({
    required this.id,
    required this.unitId,
    required this.reason,
    required this.recoveryDays,
    required this.policySnapshotJson,
    required this.dueAt,
    required this.scopeFingerprint,
    required this.requestedBy,
    required this.requestedAt,
    required this.status,
    required this.createdAt,
    required this.updatedAt,
    this.restoreAccess = true,
    this.approval1By,
    this.approval1At,
    this.approval2By,
    this.approval2At,
    this.recoveryPath,
    this.recoverySha256,
    this.recoveryKeyTarget,
    this.evidencePath,
    this.evidenceSha256,
    this.purgeAfter,
    this.contentPurged = false,
    this.executedBy,
    this.executedAt,
    this.error = '',
  });

  final String id;
  final String unitId;
  final String reason;
  final int recoveryDays;
  final String policySnapshotJson;
  final DateTime dueAt;
  final String scopeFingerprint;
  final bool restoreAccess;
  final String requestedBy;
  final DateTime requestedAt;
  final PhysicalDispositionStatus status;
  final DateTime createdAt;
  final DateTime updatedAt;
  final String? approval1By;
  final DateTime? approval1At;
  final String? approval2By;
  final DateTime? approval2At;
  final String? recoveryPath;
  final String? recoverySha256;
  final String? recoveryKeyTarget;
  final String? evidencePath;
  final String? evidenceSha256;
  final DateTime? purgeAfter;
  final bool contentPurged;
  final String? executedBy;
  final DateTime? executedAt;
  final String error;
}

class GovernanceCandidate {
  const GovernanceCandidate({
    required this.unit,
    required this.assignment,
    required this.policy,
    required this.activeHolds,
    required this.blockers,
  });

  final ArchivalUnit unit;
  final RetentionAssignment assignment;
  final RetentionPolicy policy;
  final List<LegalHold> activeHolds;
  final List<String> blockers;

  bool get eligible => blockers.isEmpty;
}

class GovernanceReport {
  const GovernanceReport({
    required this.generatedAt,
    required this.auditChainValid,
    required this.policyCount,
    required this.assignedUnits,
    required this.activeHolds,
    required this.eligibleCandidates,
    required this.pendingApprovals,
    required this.executedDispositions,
  });

  final DateTime generatedAt;
  final bool auditChainValid;
  final int policyCount;
  final int assignedUnits;
  final int activeHolds;
  final int eligibleCandidates;
  final int pendingApprovals;
  final int executedDispositions;

  Map<String, Object?> toJson() => {
        'generatedAt': generatedAt.toIso8601String(),
        'auditChainValid': auditChainValid,
        'policyCount': policyCount,
        'assignedUnits': assignedUnits,
        'activeHolds': activeHolds,
        'eligibleCandidates': eligibleCandidates,
        'pendingApprovals': pendingApprovals,
        'executedDispositions': executedDispositions,
      };
}

class Organization {
  const Organization({required this.id, required this.name});

  final String id;
  final String name;
}

class Repository {
  const Repository({
    required this.id,
    required this.organizationId,
    required this.code,
    required this.name,
  });

  final String id;
  final String organizationId;
  final String code;
  final String name;
}

class Accession {
  const Accession({
    required this.id,
    required this.repositoryId,
    required this.title,
    required this.source,
    required this.status,
    required this.createdAt,
    required this.createdBy,
  });

  final String id;
  final String repositoryId;
  final String title;
  final String source;
  final AccessionStatus status;
  final DateTime createdAt;
  final String createdBy;
}

class ArchivalUnit {
  const ArchivalUnit({
    required this.id,
    required this.repositoryId,
    required this.accessionId,
    required this.parentId,
    required this.level,
    required this.archiveNumber,
    required this.title,
    required this.description,
    required this.accessLevel,
    required this.createdAt,
    this.disposedAt,
    this.dispositionId,
  });

  final String id;
  final String repositoryId;
  final String accessionId;
  final String? parentId;
  final ArchivalLevel level;
  final String archiveNumber;
  final String title;
  final String description;
  final AccessLevel accessLevel;
  final DateTime createdAt;
  final DateTime? disposedAt;
  final String? dispositionId;
}

class ContentObject {
  const ContentObject({
    required this.id,
    required this.unitId,
    required this.name,
    required this.mime,
    required this.size,
    required this.sha256,
    required this.createdAt,
    required this.accessLevel,
    this.assessment,
  });

  final String id;
  final String unitId;
  final String name;
  final String mime;
  final int size;
  final String sha256;
  final DateTime createdAt;
  final AccessLevel accessLevel;
  final ArchiveFileAssessment? assessment;
}

class Representation {
  const Representation({
    required this.id,
    required this.contentId,
    required this.role,
    required this.bitstreamId,
    required this.format,
    required this.createdAt,
    this.sourceSha256,
    this.tool,
    this.validationState = ArchiveValidationState.legacyUnassessed,
    this.detailsJson = '{}',
  });

  final String id;
  final String contentId;
  final RepresentationRole role;
  final String bitstreamId;
  final String format;
  final DateTime createdAt;
  final String? sourceSha256;
  final String? tool;
  final ArchiveValidationState validationState;
  final String detailsJson;
}

class Bitstream {
  const Bitstream({
    required this.id,
    required this.sha256,
    required this.size,
    required this.objectKey,
  });

  final String id;
  final String sha256;
  final int size;
  final String objectKey;
}

class ArchiveFileAssessment {
  const ArchiveFileAssessment({
    required this.formatId,
    required this.formatName,
    required this.mime,
    required this.risk,
    required this.trustState,
    required this.securityState,
    required this.antivirusScanned,
    required this.findings,
  });

  final String formatId;
  final String formatName;
  final String mime;
  final ArchiveRiskLevel risk;
  final ArchiveTrustState trustState;
  final ArchiveSecurityState securityState;
  final bool antivirusScanned;
  final List<String> findings;

  Map<String, Object?> toJson() => {
        'formatId': formatId,
        'formatName': formatName,
        'mime': mime,
        'risk': risk.name,
        'trustState': trustState.name,
        'securityState': securityState.name,
        'antivirusScanned': antivirusScanned,
        'findings': findings,
      };

  static ArchiveFileAssessment fromJson(Map<String, dynamic> json) =>
      ArchiveFileAssessment(
        formatId: json['formatId']?.toString() ?? 'unknown',
        formatName: json['formatName']?.toString() ?? '未知格式',
        mime: json['mime']?.toString() ?? 'application/octet-stream',
        risk: ArchiveRiskLevel.values
            .byName(json['risk']?.toString() ?? 'unknown'),
        trustState: ArchiveTrustState.values
            .byName(json['trustState']?.toString() ?? 'legacyUnassessed'),
        securityState: ArchiveSecurityState.values
            .byName(json['securityState']?.toString() ?? 'notScanned'),
        antivirusScanned: json['antivirusScanned'] == true,
        findings: (json['findings'] as List? ?? const [])
            .map((value) => value.toString())
            .toList(growable: false),
      );
}

class PreservationReport {
  const PreservationReport({
    required this.id,
    required this.kind,
    required this.subjectId,
    required this.title,
    required this.status,
    required this.detailsJson,
    required this.createdAt,
  });

  final String id;
  final String kind;
  final String subjectId;
  final String title;
  final String status;
  final String detailsJson;
  final DateTime createdAt;
}

class RepresentationEvent {
  const RepresentationEvent({
    required this.id,
    required this.contentId,
    required this.representationId,
    required this.action,
    required this.detailsJson,
    required this.createdAt,
  });

  final String contentId;
  final String representationId;
  final String action;
  final String detailsJson;
  final DateTime createdAt;
  final String id;
}

class ArchiveReplica {
  const ArchiveReplica({
    required this.id,
    required this.name,
    required this.rootPath,
    required this.enabled,
    required this.createdAt,
  });

  final String id;
  final String name;
  final String rootPath;
  final bool enabled;
  final DateTime createdAt;
}

class ArchiveFixityRun {
  const ArchiveFixityRun({
    required this.id,
    required this.status,
    required this.startedAt,
    required this.total,
    required this.checked,
    required this.damaged,
    required this.repaired,
    required this.failed,
    this.finishedAt,
    this.error,
  });

  final String id;
  final ArchiveJobStatus status;
  final DateTime startedAt;
  final DateTime? finishedAt;
  final int total;
  final int checked;
  final int damaged;
  final int repaired;
  final int failed;
  final String? error;
}

class ArchiveFixityFinding {
  const ArchiveFixityFinding({
    required this.id,
    required this.runId,
    required this.bitstreamId,
    required this.status,
    required this.detail,
    required this.checkedAt,
  });

  final String id;
  final String runId;
  final String bitstreamId;
  final ArchiveFixityFindingStatus status;
  final String detail;
  final DateTime checkedAt;
}

class ArchiveMaintenanceStatus {
  const ArchiveMaintenanceStatus({
    required this.intervalDays,
    required this.nextDueAt,
    required this.replicas,
    required this.lastRun,
    this.activeRun,
  });

  final int intervalDays;
  final DateTime? nextDueAt;
  final List<ArchiveReplica> replicas;
  final ArchiveFixityRun? lastRun;
  final ArchiveFixityRun? activeRun;
}

class ArchiveMetadata {
  const ArchiveMetadata({
    required this.id,
    required this.subjectType,
    required this.subjectId,
    required this.schemaVersion,
    required this.key,
    required this.value,
  });

  final String id;
  final String subjectType;
  final String subjectId;
  final String schemaVersion;
  final String key;
  final String value;
}

class AuditEvent {
  const AuditEvent({
    required this.id,
    required this.sequence,
    required this.actor,
    required this.action,
    required this.subjectType,
    required this.subjectId,
    required this.payloadJson,
    required this.previousHash,
    required this.eventHash,
    required this.createdAt,
  });

  final String id;
  final int sequence;
  final String actor;
  final String action;
  final String subjectType;
  final String subjectId;
  final String payloadJson;
  final String previousHash;
  final String eventHash;
  final DateTime createdAt;
}

class ArchivePackage {
  const ArchivePackage({
    required this.id,
    required this.accessionId,
    required this.type,
    required this.rootPath,
    required this.manifestPath,
    required this.status,
    required this.createdAt,
    this.accessRequestId,
    this.revokedAt,
  });

  final String id;
  final String accessionId;
  final ArchivePackageType type;
  final String rootPath;
  final String manifestPath;
  final ArchiveJobStatus status;
  final DateTime createdAt;
  final String? accessRequestId;
  final DateTime? revokedAt;
}

class ValidationReport {
  const ValidationReport({
    required this.id,
    required this.packageId,
    required this.valid,
    required this.fileCount,
    required this.totalBytes,
    required this.errors,
    required this.createdAt,
  });

  final String id;
  final String packageId;
  final bool valid;
  final int fileCount;
  final int totalBytes;
  final List<String> errors;
  final DateTime createdAt;
}

class ArchivePreflightFile {
  const ArchivePreflightFile({
    required this.path,
    required this.relativePath,
    required this.size,
    required this.sha256,
    this.assessment,
  });

  final String path;
  final String relativePath;
  final int size;
  final String sha256;
  final ArchiveFileAssessment? assessment;
}

class ArchivePreflight {
  const ArchivePreflight({
    required this.files,
    required this.totalBytes,
    required this.duplicates,
    required this.warnings,
    this.trustState = ArchiveTrustState.degraded,
    this.blockingReasons = const [],
    this.assessments = const [],
  });

  final List<ArchivePreflightFile> files;
  final int totalBytes;
  final List<String> duplicates;
  final List<String> warnings;
  final ArchiveTrustState trustState;
  final List<String> blockingReasons;
  final List<ArchiveFileAssessment> assessments;

  bool get blocked => trustState == ArchiveTrustState.blocked;
  bool get degraded => trustState == ArchiveTrustState.degraded;
  bool get antivirusScanned =>
      assessments.isNotEmpty &&
      assessments.every((item) => item.antivirusScanned);
}

class ArchiveProgress {
  const ArchiveProgress({
    required this.stage,
    required this.completedBytes,
    required this.totalBytes,
    required this.message,
  });

  final String stage;
  final int completedBytes;
  final int totalBytes;
  final String message;
}

class ArchiveIngestRequest {
  const ArchiveIngestRequest({
    required this.repositoryId,
    required this.accessionTitle,
    required this.source,
    required this.category,
    required this.fondsCode,
    required this.seriesCode,
    required this.title,
    required this.description,
    required this.creator,
    required this.date,
    required this.keywords,
    required this.accessLevel,
    required this.actor,
    this.retention = '',
    this.acknowledgeDegraded = false,
    this.requireAntivirus = false,
    this.sourceLabel,
  });

  final String repositoryId;
  final String accessionTitle;
  final String source;
  final String category;
  final String fondsCode;
  final String seriesCode;
  final String title;
  final String description;
  final String creator;
  final String date;
  final String keywords;
  final AccessLevel accessLevel;
  final String actor;
  final String retention;
  final bool acknowledgeDegraded;
  final bool requireAntivirus;
  final String? sourceLabel;
}

class ArchiveIngestResult {
  const ArchiveIngestResult({
    required this.package,
    required this.units,
    required this.objects,
    required this.report,
    this.trustState = ArchiveTrustState.degraded,
    this.warnings = const [],
  });

  final ArchivePackage package;
  final List<ArchivalUnit> units;
  final List<ContentObject> objects;
  final ValidationReport report;
  final ArchiveTrustState trustState;
  final List<String> warnings;
}

class ArchiveSearchResult {
  const ArchiveSearchResult({
    required this.unit,
    required this.objectCount,
    required this.matchedText,
  });

  final ArchivalUnit unit;
  final int objectCount;
  final String matchedText;
}

class ArchiveDipResult {
  const ArchiveDipResult({required this.package, required this.files});

  final ArchivePackage package;
  final List<File> files;
}

class ArchiveUnitDetail {
  const ArchiveUnitDetail({
    required this.unit,
    required this.metadata,
    required this.content,
    required this.representations,
    required this.packages,
    this.reports = const [],
    this.events = const [],
  });

  final ArchivalUnit unit;
  final List<ArchiveMetadata> metadata;
  final List<ContentObject> content;
  final List<Representation> representations;
  final List<ArchivePackage> packages;
  final List<PreservationReport> reports;
  final List<RepresentationEvent> events;
}
