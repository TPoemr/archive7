import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive7_server/src/authz/repository.dart';
import 'package:archive7_server/src/backup/organization_backup_service.dart';
import 'package:archive7_server/src/db/connection.dart';
import 'package:archive7_server/src/storage/aws_kms_client.dart';
import 'package:archive7_server/src/storage/encrypted_object_service.dart';
import 'package:archive7_server/src/storage/envelope_cipher.dart';
import 'package:archive7_server/src/storage/s3_store.dart';
import 'package:archive7_server/src/storage/vault_kms_client.dart';
import 'package:crypto/crypto.dart';
import 'package:postgres/postgres.dart';
import 'package:uuid/uuid.dart';

Future<void> main(List<String> arguments) async {
  final unitCount = int.parse(_option(arguments, 'objects') ?? '1');
  final objectBytes = int.parse(_option(arguments, 'object-bytes') ?? '262144');
  if (unitCount < 1 || objectBytes < 1) {
    throw ArgumentError('Invalid drill size');
  }
  final root = Directory(
      '.runtime/backup-drill-${DateTime.now().microsecondsSinceEpoch}');
  await root.create(recursive: true);
  final stamp = DateTime.now().microsecondsSinceEpoch;
  final sourceName = 'a7_drill_source_$stamp';
  final targetName = 'a7_drill_target_$stamp';
  final baseConfig = DatabaseConfig(
    host: Platform.environment['A7_DB_HOST'] ?? '127.0.0.1',
    port: int.parse(Platform.environment['A7_DB_PORT'] ?? '55432'),
    database: Platform.environment['A7_DB_NAME'] ?? 'archive7',
    username: Platform.environment['A7_DB_USER'] ?? 'archive7',
    password: Platform.environment['A7_DB_PASSWORD'] ?? 'archive7-dev-only',
    sslMode: SslMode.disable,
  );
  final useLiveServices = Platform.environment['A7_S3_ENDPOINT'] != null &&
      (Platform.environment['A7_KMS_ENDPOINT'] != null ||
          Platform.environment['A7_VAULT_ADDR'] != null);
  final S3ObjectStore store;
  final KmsClient kms;
  final String dataKeyId;
  if (useLiveServices) {
    final endpoint = Platform.environment['A7_S3_ENDPOINT']!;
    store = S3ObjectStore(S3Config(
      endpoint: endpoint,
      bucket: _requiredEnv('A7_S3_BUCKET'),
      region: Platform.environment['A7_S3_REGION'] ?? 'us-east-1',
      accessKey: _requiredEnv('A7_S3_ACCESS_KEY'),
      secretKey: _requiredEnv('A7_S3_SECRET_KEY'),
      sessionToken: Platform.environment['A7_S3_SESSION_TOKEN'],
    ));
    final vaultAddress = Platform.environment['A7_VAULT_ADDR'];
    if (vaultAddress != null) {
      kms = VaultKmsClient(VaultKmsConfig(
        address: vaultAddress,
        token: _requiredEnv('A7_VAULT_TOKEN'),
        mount: Platform.environment['A7_VAULT_KMS_MOUNT'] ?? 'transit',
      ));
    } else {
      kms = AwsKmsClient(AwsKmsConfig(
        region: Platform.environment['A7_KMS_REGION'] ?? 'us-east-1',
        accessKey: _requiredEnv('A7_KMS_ACCESS_KEY'),
        secretKey: _requiredEnv('A7_KMS_SECRET_KEY'),
        sessionToken: Platform.environment['A7_KMS_SESSION_TOKEN'],
        endpoint: Platform.environment['A7_KMS_ENDPOINT'],
      ));
    }
    dataKeyId = _requiredEnv('A7_KMS_DATA_KEY_ID');
  } else {
    final objectRoot = Directory('${root.path}/object-store');
    await objectRoot.create(recursive: true);
    store = _FileObjectStore(objectRoot);
    kms = LocalDevelopmentKms(Uint8List.fromList(List<int>.filled(32, 52)));
    dataKeyId = 'archive7-platform-data-key';
  }
  final backupKeyId = Platform.environment['A7_KMS_BACKUP_KEY_ID'] ?? dataKeyId;
  ArchiveDatabaseConnection? source;
  ArchiveDatabaseConnection? target;
  var sourceCreated = false;
  var targetCreated = false;
  final uploadedKeys = <String>[];
  try {
    await _createDatabase(baseConfig, sourceName);
    sourceCreated = true;
    source = ArchiveDatabaseConnection(DatabaseConfig(
      host: baseConfig.host,
      port: baseConfig.port,
      database: sourceName,
      username: baseConfig.username,
      password: baseConfig.password,
      sslMode: baseConfig.sslMode,
    ));
    await source.open();
    final repository = OrganizationRepository(source);
    final suffix = const Uuid().v4();
    final tenant = await repository.bootstrap(
      tenantName: 'Backup drill $suffix',
      organizationName: 'Backup drill $suffix',
      issuer: 'drill',
      subject: 'admin',
      displayName: 'Drill Admin',
    );
    final identity = await repository.resolveIdentity(
      tenantId: tenant['tenantId']!,
      issuer: 'drill',
      subject: 'admin',
      displayName: 'Drill Admin',
    );
    final context = await repository.accessContext(identity);
    final unit = await repository.createUnit(
      context,
      repositoryId: tenant['repositoryId']!,
      accessionId: 'drill-accession',
      archiveNumber: 'DRILL-001',
      title: 'Drill preserved contract',
    );
    if (unitCount > 1) {
      await source.adminTransaction((session) async {
        await session.execute('''
          INSERT INTO archival_units(
            id, tenant_id, organization_id, repository_id, accession_id,
            archive_number, title, description, access_level
          )
          SELECT gen_random_uuid(), \$1, \$2, \$3,
                 'accession-' || n, 'A-' || lpad(n::text, 8, '0'),
                 'Production drill contract ' || n,
                 'Production scale backup metadata ' || n,
                 'internal'
            FROM generate_series(1, \$4::int) AS n
        ''', parameters: [
          tenant['tenantId'],
          tenant['organizationId'],
          tenant['repositoryId'],
          unitCount - 1
        ]);
      });
    }
    final sourceFile = File('${root.path}/source.bin');
    final randomAccess = await sourceFile.open(mode: FileMode.write);
    await randomAccess.truncate(objectBytes);
    await randomAccess.close();
    final encryptedService = EncryptedObjectService(
      kms: kms,
      objects: store,
      tenantId: tenant['tenantId']!,
      segmentBytes: 16 * 1024 * 1024,
      dataKeyId: dataKeyId,
    );
    final objectId = const Uuid().v4();
    final encrypted =
        await encryptedService.upload(sourceFile, objectId: objectId);
    uploadedKeys.addAll(encrypted.segments.map((segment) => segment.objectKey));
    final object = await repository.createObject(
      context,
      unitId: unit.id,
      name: 'source.bin',
      mime: 'application/octet-stream',
      size: encrypted.size,
      sha256: encrypted.sha256,
      objectKey: encrypted.objectKey,
      wrappedDataKey: encrypted.wrappedDataKey,
      kmsKeyId: encrypted.keyId,
      segmentsJson: jsonEncode(encrypted.toJson()),
    );
    await repository.appendAudit(context,
        action: 'drill.archive.create',
        subjectType: 'archive',
        subjectId: unit.id);

    final backupService = OrganizationBackupService(
      database: source,
      kms: kms,
      objects: store,
      dataKeyId: backupKeyId,
    );
    final backupStopwatch = Stopwatch()..start();
    final backup = await backupService.create(
        tenant['tenantId']!, Directory('${root.path}/backup'));
    backupStopwatch.stop();
    final markerTime = DateTime.now().toUtc();
    await repository.createUnit(
      context,
      repositoryId: tenant['repositoryId']!,
      accessionId: 'post-snapshot',
      archiveNumber: 'DRILL-002',
      title: 'Post snapshot marker',
    );

    final restoreStopwatch = Stopwatch()..start();
    await _createDatabase(baseConfig, targetName);
    targetCreated = true;
    target = ArchiveDatabaseConnection(DatabaseConfig(
      host: baseConfig.host,
      port: baseConfig.port,
      database: targetName,
      username: baseConfig.username,
      password: baseConfig.password,
      sslMode: baseConfig.sslMode,
    ));
    await target.open();
    final targetRepository = OrganizationRepository(target);
    final restoreService = OrganizationBackupService(
      database: target,
      kms: kms,
      objects: store,
      dataKeyId: backupKeyId,
    );
    final restored = await restoreService.restore(backup);
    final restoredIdentity = await targetRepository.resolveIdentity(
      tenantId: tenant['tenantId']!,
      issuer: 'drill',
      subject: 'admin',
      displayName: 'Drill Admin',
    );
    final restoredContext =
        await targetRepository.accessContext(restoredIdentity);
    final restoredSearch =
        await targetRepository.search(restoredContext, query: 'production');
    final markerSearch =
        await targetRepository.search(restoredContext, query: 'marker');
    final restoredObject =
        await targetRepository.object(restoredContext, object.id);
    if (restoredObject == null || markerSearch.units.isNotEmpty) {
      throw StateError('Restored metadata verification failed');
    }
    final restoredEncrypted = EncryptedObject.fromJson(
      objectKey: restoredObject.objectKey!,
      keyId: restoredObject.kmsKeyId!,
      wrappedDataKey: Uint8List.fromList(restoredObject.wrappedDataKey!),
      size: restoredObject.size,
      sha256: restoredObject.sha256,
      segmentsJson: restoredObject.segmentsJson,
    );
    final restoredFile =
        File(Platform.isLinux ? '/dev/null' : '${root.path}/restored.bin');
    await encryptedService.download(restoredEncrypted, restoredFile);
    final countRows = await target.adminTransaction((session) async {
      final rows = await session.execute(
          'SELECT count(*) FROM archival_units WHERE tenant_id = \$1',
          parameters: [tenant['tenantId']]);
      return rows.single.single as int;
    });
    if (countRows != unitCount || restoredSearch.units.isEmpty) {
      throw StateError('Restored unit count mismatch: $countRows/$unitCount');
    }
    restoreStopwatch.stop();
    final finishedAt = DateTime.now().toUtc();
    final report = {
      'benchmark': 'encrypted-backup-restore-drill',
      'infrastructure': useLiveServices
          ? 'local PostgreSQL 16 + live S3/KMS APIs'
          : 'local PostgreSQL 16 + filesystem object sink + development KMS',
      'productionInfrastructure': false,
      'liveServiceApis': useLiveServices,
      's3Endpoint':
          useLiveServices ? Platform.environment['A7_S3_ENDPOINT'] : null,
      'kmsProvider': Platform.environment['A7_VAULT_ADDR'] != null
          ? 'vault-transit'
          : (useLiveServices ? 'aws-kms-api' : 'development'),
      'sourceDatabaseRebuilt': true,
      'targetDatabaseRebuilt': true,
      'metadataUnits': unitCount,
      'objectsRestored': restored.objectCount,
      'objectBytesVerified': objectBytes,
      'rowCounts': restored.rowCounts,
      'postSnapshotMarkerExcluded': markerSearch.units.isEmpty,
      'backupSeconds': backupStopwatch.elapsedMilliseconds / 1000.0,
      'backupCapturedAt': backup.capturedAt.toIso8601String(),
      'markerCreatedAt': markerTime.toIso8601String(),
      'restoreCompletedAt': finishedAt.toIso8601String(),
      'rpoSecondsBackupAgeAtRestore':
          finishedAt.difference(backup.capturedAt).inMilliseconds / 1000.0,
      'observedMarkerLossSeconds':
          markerTime.difference(backup.capturedAt).inMilliseconds / 1000.0,
      'rtoSeconds': restoreStopwatch.elapsedMilliseconds / 1000.0,
      'backupCiphertextSha256': backup.ciphertextSha256,
    };
    stdout.writeln(jsonEncode(report));
  } finally {
    for (final key in uploadedKeys) {
      try {
        await store.deleteObject(key);
      } on Object {
        // Best-effort cleanup of drill objects.
      }
    }
    await target?.close();
    await source?.close();
    if (targetCreated) await _dropDatabase(baseConfig, targetName);
    if (sourceCreated) await _dropDatabase(baseConfig, sourceName);
    await root.delete(recursive: true);
  }
}

String _requiredEnv(String name) {
  final value = Platform.environment[name];
  if (value == null || value.isEmpty) throw StateError('Missing $name');
  return value;
}

Future<void> _createDatabase(DatabaseConfig config, String name) async {
  if (!RegExp(r'^a7_drill_(source|target)_[0-9]+$').hasMatch(name)) {
    throw ArgumentError('Unsafe drill name');
  }
  final connection = await Connection.open(
      Endpoint(
        host: config.host,
        port: config.port,
        database: 'postgres',
        username: config.username,
        password: config.password,
      ),
      settings: ConnectionSettings(sslMode: SslMode.disable));
  try {
    await connection.execute('CREATE DATABASE $name');
  } finally {
    await connection.close();
  }
}

Future<void> _dropDatabase(DatabaseConfig config, String name) async {
  if (!RegExp(r'^a7_drill_(source|target)_[0-9]+$').hasMatch(name)) {
    throw ArgumentError('Unsafe drill name');
  }
  final connection = await Connection.open(
      Endpoint(
        host: config.host,
        port: config.port,
        database: 'postgres',
        username: config.username,
        password: config.password,
      ),
      settings: ConnectionSettings(sslMode: SslMode.disable));
  try {
    await connection.execute('DROP DATABASE $name WITH (FORCE)');
  } finally {
    await connection.close();
  }
}

String? _option(List<String> arguments, String name) {
  for (var i = 0; i < arguments.length; i++) {
    if (arguments[i] == '--$name' && i + 1 < arguments.length) {
      return arguments[i + 1];
    }
  }
  return null;
}

class _FileObjectStore extends S3ObjectStore {
  _FileObjectStore(this.root)
      : super(const S3Config(
          endpoint: 'https://filesystem.invalid',
          bucket: 'drill',
          region: 'local',
          accessKey: 'drill',
          secretKey: 'drill',
        ));

  final Directory root;

  File _file(String key) =>
      File('${root.path}/${sha256.convert(utf8.encode(key)).toString()}');

  @override
  Future<void> putObject(String key, List<int> bytes) async =>
      _file(key).writeAsBytes(bytes, flush: true);

  @override
  Future<List<int>> getObject(String key) async => _file(key).readAsBytes();

  @override
  Future<void> deleteObject(String key) async => _file(key).delete();
}
