import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:postgres/postgres.dart';

import '../db/connection.dart';
import '../storage/envelope_cipher.dart';
import '../storage/s3_store.dart';

class BackupResult {
  const BackupResult({
    required this.path,
    required this.tenantId,
    required this.capturedAt,
    required this.ciphertextSha256,
    required this.rowCounts,
    required this.objectCount,
  });

  final String path;
  final String tenantId;
  final DateTime capturedAt;
  final String ciphertextSha256;
  final Map<String, int> rowCounts;
  final int objectCount;
}

class RestoreResult {
  const RestoreResult({
    required this.tenantId,
    required this.rowCounts,
    required this.objectCount,
    required this.duration,
  });

  final String tenantId;
  final Map<String, int> rowCounts;
  final int objectCount;
  final Duration duration;
}

class OrganizationBackupService {
  OrganizationBackupService({
    required this.database,
    required this.kms,
    this.objects,
    this.dataKeyId = 'archive7-platform-backup-key',
  });

  final ArchiveDatabaseConnection database;
  final KmsClient kms;
  final S3ObjectStore? objects;
  final String dataKeyId;
  static const _magic = [65, 55, 66, 75]; // A7BK
  static const _cipher = EnvelopeCipher();

  static const _tables = <String, List<String>>{
    'tenants': ['id', 'name', 'status', 'created_at'],
    'organizations': ['id', 'tenant_id', 'name', 'status', 'created_at'],
    'identities': [
      'id',
      'tenant_id',
      'issuer',
      'subject',
      'display_name',
      'email',
      'created_at'
    ],
    'memberships': [
      'id',
      'tenant_id',
      'identity_id',
      'organization_id',
      'role',
      'status',
      'created_at'
    ],
    'repositories': [
      'id',
      'tenant_id',
      'organization_id',
      'code',
      'name',
      'created_at'
    ],
    'archival_units': [
      'id',
      'tenant_id',
      'organization_id',
      'repository_id',
      'accession_id',
      'parent_id',
      'archive_number',
      'title',
      'description',
      'access_level',
      'created_at',
      'disposed_at'
    ],
    'content_objects': [
      'id',
      'tenant_id',
      'organization_id',
      'unit_id',
      'name',
      'mime',
      'size',
      'sha256',
      'access_level',
      'object_key',
      'wrapped_data_key',
      'kms_key_id',
      'segments_json',
      'created_at'
    ],
    'acl_entries': [
      'id',
      'tenant_id',
      'organization_id',
      'resource_id',
      'subject_type',
      'subject_id',
      'effect',
      'permissions',
      'created_at'
    ],
    'sessions': [
      'id',
      'tenant_id',
      'identity_id',
      'refresh_hash',
      'expires_at',
      'revoked_at',
      'created_at',
      'family_id',
      'rotated_at',
      'user_agent'
    ],
    'audit_events': [
      'id',
      'tenant_id',
      'organization_id',
      'sequence',
      'actor_id',
      'action',
      'subject_type',
      'subject_id',
      'payload',
      'previous_hash',
      'event_hash',
      'created_at'
    ],
    'upload_jobs': [
      'id',
      'tenant_id',
      'organization_id',
      'object_id',
      'status',
      'total_bytes',
      'processed_bytes',
      'error',
      'created_at',
      'updated_at'
    ],
    'backup_manifests': [
      'id',
      'tenant_id',
      'organization_id',
      'database_lsn',
      'object_count',
      'manifest_sha256',
      'storage_uri',
      'created_at',
      'verified_at'
    ],
  };

  static const _jsonColumns = {'permissions', 'payload', 'segments_json'};

  Future<BackupResult> create(String tenantId, Directory directory) async {
    await directory.create(recursive: true);
    final objectDirectory = Directory('${directory.path}/objects');
    await objectDirectory.create(recursive: true);
    final snapshot = await database.adminTransaction((session) async {
      await session.execute('SET TRANSACTION ISOLATION LEVEL REPEATABLE READ');
      final captured = await session.execute('SELECT now()');
      final tables = <String, List<List<Object?>>>{};
      for (final entry in _tables.entries) {
        final key = entry.key == 'tenants' ? 'id' : 'tenant_id';
        final columns = entry.value.join(', ');
        final rows = await session.execute(
            'SELECT $columns FROM ${entry.key} WHERE $key = \$1',
            parameters: [tenantId]);
        tables[entry.key] = rows
            .map((row) => List<Object?>.generate(
                row.length, (index) => _encode(row[index])))
            .toList(growable: false);
      }
      final objectRows = await session.execute('''
        SELECT object_key, segments_json::text FROM content_objects
         WHERE tenant_id = \$1 AND object_key IS NOT NULL
      ''', parameters: [tenantId]);
      return (
        capturedAt: DateTime.parse(captured.single.single.toString()).toUtc(),
        tables: tables,
        objectRows: objectRows
      );
    });
    if ((snapshot.tables['tenants']?.length ?? 0) != 1) {
      throw StateError('Tenant not found');
    }
    final manifests = <Map<String, Object?>>[];
    for (final row in snapshot.objectRows) {
      final key = row[0].toString();
      if (!key.startsWith('tenants/$tenantId/objects/')) {
        throw const FormatException('Source object belongs to another tenant');
      }
      final decodedSegments = jsonDecode(row[1].toString());
      final segments = decodedSegments is List
          ? decodedSegments
          : (decodedSegments as Map<String, dynamic>)['segments'] as List;
      for (final raw in segments) {
        final segment = raw as Map<String, dynamic>;
        final objectKey = segment['objectKey'] as String;
        if (objects == null) {
          throw StateError('Object storage is required for this backup');
        }
        final bytes = await objects!.getObject(objectKey);
        final digest = sha256.convert(bytes).toString();
        if (digest != segment['ciphertextSha256']) {
          throw const FormatException('Source object ciphertext hash mismatch');
        }
        final fileName = sha256.convert(utf8.encode(objectKey)).toString();
        final destination = File('${objectDirectory.path}/$fileName');
        await destination.writeAsBytes(bytes, flush: true);
        manifests.add({
          'objectKey': objectKey,
          'file': fileName,
          'sha256': digest,
          'size': bytes.length,
          'parentKey': key,
          'index': segment['index'],
        });
      }
    }
    final payload = jsonEncode({
      'formatVersion': 1,
      'tenantId': tenantId,
      'capturedAt': snapshot.capturedAt.toIso8601String(),
      'tables': snapshot.tables,
      'objects': manifests,
    });
    final compressed = GZipCodec(level: 6).encode(utf8.encode(payload));
    final context = {'tenantId': tenantId, 'purpose': 'archive7-backup'};
    final dataKey =
        await kms.generateDataKey(dataKeyId, encryptionContext: context);
    final ciphertext = await _cipher.encrypt(
      plaintext: Uint8List.fromList(compressed),
      dataKey: dataKey.plaintext,
      aad: utf8.encode('archive7-backup:$tenantId'),
    );
    final header = utf8.encode(jsonEncode({
      'formatVersion': 1,
      'tenantId': tenantId,
      'capturedAt': snapshot.capturedAt.toIso8601String(),
      'keyId': dataKey.keyId,
      'wrappedDataKey': base64.encode(dataKey.wrapped),
      'plaintextSha256': sha256.convert(compressed).toString(),
    }));
    final output = File('${directory.path}/backup.a7bk');
    final temporary = File('${output.path}.tmp');
    final sink = temporary.openWrite();
    final lengthBytes = ByteData(4)..setUint32(0, header.length, Endian.big);
    sink.add(_magic);
    sink.add(lengthBytes.buffer.asUint8List());
    sink.add(header);
    sink.add(ciphertext);
    await sink.flush();
    await sink.close();
    await temporary.rename(output.path);
    return BackupResult(
      path: output.path,
      tenantId: tenantId,
      capturedAt: snapshot.capturedAt,
      ciphertextSha256: sha256.convert(await output.readAsBytes()).toString(),
      rowCounts:
          snapshot.tables.map((key, value) => MapEntry(key, value.length)),
      objectCount: manifests.length,
    );
  }

  Future<RestoreResult> restore(BackupResult backup) async {
    final stopwatch = Stopwatch()..start();
    final directory = File(backup.path).parent;
    final bytes = await File(backup.path).readAsBytes();
    if (bytes.length < 8 ||
        !List.generate(4, (i) => bytes[i] == _magic[i]).every((v) => v)) {
      throw const FormatException('Invalid backup header');
    }
    final headerLength =
        ByteData.sublistView(bytes, 4, 8).getUint32(0, Endian.big);
    if (headerLength < 2 || 8 + headerLength >= bytes.length) {
      throw const FormatException('Truncated backup header');
    }
    final header = jsonDecode(utf8.decode(bytes.sublist(8, 8 + headerLength)))
        as Map<String, dynamic>;
    if (header['tenantId'] != backup.tenantId || header['formatVersion'] != 1) {
      throw const FormatException('Backup identity mismatch');
    }
    final context = {'tenantId': backup.tenantId, 'purpose': 'archive7-backup'};
    final dataKey = await kms.decryptDataKey(
      keyId: header['keyId'] as String,
      wrapped:
          base64.decode(base64.normalize(header['wrappedDataKey'] as String)),
      encryptionContext: context,
    );
    final compressed = await _cipher.decrypt(
      ciphertext: bytes.sublist(8 + headerLength),
      dataKey: dataKey,
      aad: utf8.encode('archive7-backup:${backup.tenantId}'),
    );
    if (sha256.convert(compressed).toString() != header['plaintextSha256']) {
      throw const FormatException('Backup plaintext hash mismatch');
    }
    final payload = jsonDecode(utf8.decode(GZipCodec().decode(compressed)))
        as Map<String, dynamic>;
    if (payload['tenantId'] != backup.tenantId ||
        payload['formatVersion'] != 1) {
      throw const FormatException('Backup payload mismatch');
    }
    await database.adminTransaction((session) async {
      final existing = await session.execute(
          'SELECT count(*) FROM tenants WHERE id = \$1',
          parameters: [backup.tenantId]);
      if (existing.single.single != 0) {
        throw StateError('Target tenant already exists');
      }
    });
    final manifests = (payload['objects'] as List).cast<Map<String, dynamic>>();
    final tenantPrefix = 'tenants/${backup.tenantId}/objects/';
    for (final manifest in manifests) {
      final objectKey = manifest['objectKey'] as String;
      final parentKey = manifest['parentKey'] as String;
      final index = manifest['index'];
      if (!objectKey.startsWith(tenantPrefix) ||
          !parentKey.startsWith(tenantPrefix) ||
          index is! int ||
          objectKey != '$parentKey/$index') {
        throw const FormatException('Backup object belongs to another tenant');
      }
      final fileName = manifest['file'] as String;
      if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(fileName)) {
        throw const FormatException('Invalid backup object path');
      }
      final file = File('${directory.path}/objects/$fileName');
      final objectBytes = await file.readAsBytes();
      if (sha256.convert(objectBytes).toString() != manifest['sha256'] ||
          objectBytes.length != manifest['size']) {
        throw const FormatException('Backup object hash mismatch');
      }
      if (objects == null) {
        throw StateError('Object storage is required for this restore');
      }
      await objects!.putObject(objectKey, objectBytes);
    }
    final rawTables = payload['tables'] as Map<String, dynamic>;
    await database.adminTransaction((session) async {
      final existing = await session.execute(
          'SELECT count(*) FROM tenants WHERE id = \$1',
          parameters: [backup.tenantId]);
      if (existing.single.single != 0) {
        throw StateError('Target tenant already exists');
      }
      for (final entry in _tables.entries) {
        final rows = (rawTables[entry.key] as List).cast<List<dynamic>>();
        const batchSize = 250;
        for (var start = 0; start < rows.length; start += batchSize) {
          final end =
              start + batchSize < rows.length ? start + batchSize : rows.length;
          final parameters = <Object?>[];
          final rowPlaceholders = <String>[];
          for (final row in rows.sublist(start, end)) {
            if (row.length != entry.value.length) {
              throw const FormatException('Invalid table row');
            }
            final placeholders = <String>[];
            for (var index = 0; index < row.length; index++) {
              final column = entry.value[index];
              var value = _decode(row[index]);
              if (entry.key == 'sessions' && column == 'revoked_at') {
                value ??= DateTime.now().toUtc();
              }
              parameters.add(column == 'wrapped_data_key'
                  ? TypedValue(Type.byteArray, (value as List).cast<int>())
                  : value);
              final position = parameters.length;
              placeholders.add(_jsonColumns.contains(column)
                  ? '\$$position::jsonb'
                  : '\$$position');
            }
            rowPlaceholders.add('(${placeholders.join(', ')})');
          }
          await session.execute(
            'INSERT INTO ${entry.key}(${entry.value.join(', ')}) VALUES ${rowPlaceholders.join(', ')}',
            parameters: parameters,
          );
        }
      }
    });
    stopwatch.stop();
    return RestoreResult(
      tenantId: backup.tenantId,
      rowCounts:
          rawTables.map((key, value) => MapEntry(key, (value as List).length)),
      objectCount: manifests.length,
      duration: stopwatch.elapsed,
    );
  }

  Object? _encode(Object? value) => switch (value) {
        DateTime time => time.toUtc().toIso8601String(),
        Uint8List bytes => {'__bytes__': base64.encode(bytes)},
        List<int> bytes => {'__bytes__': base64.encode(bytes)},
        _ => value,
      };

  Object? _decode(Object? value) {
    if (value is Map && value['__bytes__'] is String) {
      return base64.decode(value['__bytes__'] as String);
    }
    return value;
  }
}
