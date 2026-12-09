class StandardArchiveUnit {
  const StandardArchiveUnit({
    required this.id,
    required this.parentId,
    required this.archiveNumber,
    required this.title,
    required this.description,
    required this.level,
    required this.accessLevel,
    required this.createdAt,
    this.metadata = const {},
  });

  final String id;
  final String? parentId;
  final String archiveNumber;
  final String title;
  final String description;
  final String level;
  final String accessLevel;
  final DateTime createdAt;
  final Map<String, String> metadata;
}

class StandardArchiveObject {
  const StandardArchiveObject({
    required this.id,
    required this.unitId,
    required this.name,
    required this.mime,
    required this.size,
    required this.sha256,
    required this.relativePath,
  });

  final String id;
  final String unitId;
  final String name;
  final String mime;
  final int size;
  final String sha256;
  final String relativePath;
}

class StandardArchiveEvent {
  const StandardArchiveEvent({
    required this.id,
    required this.type,
    required this.detail,
    required this.dateTime,
  });

  final String id;
  final String type;
  final String detail;
  final DateTime dateTime;
}

class StandardArchiveDocument {
  StandardArchiveDocument({
    List<StandardArchiveUnit> units = const [],
    List<StandardArchiveObject> objects = const [],
    List<StandardArchiveEvent> events = const [],
    this.metadata = const {},
    this.sourcePath,
  })  : units = List.unmodifiable(units),
        objects = List.unmodifiable(objects),
        events = List.unmodifiable(events);

  final List<StandardArchiveUnit> units;
  final List<StandardArchiveObject> objects;
  final List<StandardArchiveEvent> events;
  final Map<String, String> metadata;
  final String? sourcePath;
}

class StandardPackageValidationResult {
  const StandardPackageValidationResult({
    required this.valid,
    required this.errors,
    required this.warnings,
    required this.fileCount,
    required this.totalBytes,
    required this.manifestSha256,
    this.formalValid = false,
    this.schemaValidated = false,
    this.schemaErrors = const [],
    this.schemaWarnings = const [],
    this.schemaVersions = const {},
  });

  final bool valid;
  final List<String> errors;
  final List<String> warnings;
  final int fileCount;
  final int totalBytes;
  final String manifestSha256;
  final bool formalValid;
  final bool schemaValidated;
  final List<String> schemaErrors;
  final List<String> schemaWarnings;
  final Map<String, String> schemaVersions;

  bool get hasErrors => errors.isNotEmpty;
}
