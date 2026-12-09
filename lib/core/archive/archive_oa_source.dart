import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'archive_models.dart';
import 'archive_process_runner.dart';
import 'archive_support.dart';

class ArchiveOaSource {
  ArchiveOaSource({
    this.maxManifestBytes = 1024 * 1024,
    this.maxFiles = 10000,
    this.maxTotalBytes = 2 * 1024 * 1024 * 1024,
  });

  final int maxManifestBytes;
  final int maxFiles;
  final int maxTotalBytes;

  Future<PreparedContentIntake> prepare(Directory package) async {
    final packageType =
        await FileSystemEntity.type(package.path, followLinks: false);
    if (packageType != FileSystemEntityType.directory) {
      throw const FileSystemException('OA package must be a regular directory');
    }
    final manifestFile = File(p.join(package.path, 'oa-manifest.json'));
    final manifestType =
        await FileSystemEntity.type(manifestFile.path, followLinks: false);
    if (manifestType != FileSystemEntityType.file) {
      throw const FormatException('OA package is missing oa-manifest.json');
    }
    if (await manifestFile.length() > maxManifestBytes) {
      throw const FormatException('OA manifest exceeds the safety limit');
    }
    final manifestBytes = await manifestFile.readAsBytes();
    final decoded =
        jsonDecode(utf8.decode(manifestBytes, allowMalformed: false));
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('OA manifest must be a JSON object');
    }
    if (decoded['schemaVersion'] != 'archive7.oa-intake/1') {
      throw const FormatException('Unsupported OA manifest schema');
    }
    final title = _text(decoded, 'title');
    final externalId = _text(decoded, 'externalId');
    final files = decoded['files'];
    if (files is! List || files.isEmpty || files.length > maxFiles) {
      throw const FormatException(
          'OA manifest files are invalid or too numerous');
    }
    final payload = Directory(p.join(package.path, 'payload'));
    final payloadType =
        await FileSystemEntity.type(payload.path, followLinks: false);
    if (payloadType != FileSystemEntityType.directory) {
      throw const FormatException(
          'OA package is missing a regular payload directory');
    }
    final planned = <Map<String, Object?>>[];
    final paths = <String>{};
    var totalBytes = 0;
    for (final entry in files) {
      if (entry is! Map<String, dynamic>) {
        throw const FormatException('OA file entry must be an object');
      }
      final relative = safeRelativePath(_text(entry, 'path'));
      if (!paths.add(relative)) {
        throw const FormatException('OA manifest contains duplicate paths');
      }
      final expectedSize = entry['size'];
      final expectedHash = _text(entry, 'sha256').toLowerCase();
      if (expectedSize is! int || expectedSize < 0 || !isSha256(expectedHash)) {
        throw const FormatException('OA file size or SHA-256 is invalid');
      }
      totalBytes += expectedSize;
      if (totalBytes > maxTotalBytes) {
        throw const FormatException(
            'OA package exceeds the 2 GiB safety limit');
      }
      final source = File(pathWithin(payload, relative));
      final type = await FileSystemEntity.type(source.path, followLinks: false);
      if (type != FileSystemEntityType.file) {
        throw const FormatException(
            'OA payload is missing or not a regular file');
      }
      if (await source.length() != expectedSize) {
        throw const FormatException('OA payload size does not match manifest');
      }
      planned.add({
        'path': relative,
        'size': expectedSize,
        'sha256': expectedHash,
      });
    }
    final actualPaths = <String>{};
    await for (final entity
        in payload.list(recursive: true, followLinks: false)) {
      final type = await FileSystemEntity.type(entity.path, followLinks: false);
      if (type == FileSystemEntityType.link) {
        throw const FormatException(
            'OA payload symbolic links are not allowed');
      }
      if (type == FileSystemEntityType.file) {
        actualPaths.add(safeRelativePath(p
            .relative(entity.path, from: payload.path)
            .replaceAll(Platform.pathSeparator, '/')));
      } else if (type != FileSystemEntityType.directory) {
        throw const FormatException('OA payload contains an unsupported entry');
      }
    }
    if (actualPaths.length != planned.length ||
        !actualPaths.containsAll(paths)) {
      throw const FormatException('OA payload contains unlisted files');
    }
    final workspace = await createArchivePrivateDirectory(
      parent: Directory.systemTemp,
      prefix: 'a7-oa-intake-',
    );
    try {
      for (final entry in planned) {
        final relative = entry['path'] as String;
        await _copyVerified(
          File(pathWithin(payload, relative)),
          File(pathWithin(workspace, relative)),
          expectedSize: entry['size'] as int,
          expectedHash: entry['sha256'] as String,
        );
      }
      final accessName = decoded['accessLevel']?.toString() ?? 'internal';
      final requestedAccess = AccessLevel.values
          .where((level) => level.name == accessName)
          .firstOrNull;
      if (requestedAccess == null) {
        throw const FormatException('OA manifest accessLevel is invalid');
      }
      final warnings = <String>[];
      final safeAccess = requestedAccess == AccessLevel.public
          ? AccessLevel.internal
          : requestedAccess;
      if (safeAccess != requestedAccess) {
        warnings.add('Public access from OA metadata was reduced to internal');
      }
      final keywords = _stringList(decoded['keywords']);
      return PreparedContentIntake(
        directory: workspace,
        sourceType: ContentSourceType.oa,
        sourceRef: externalId,
        title: title,
        proof: {
          'schemaVersion': 'archive7.oa-intake-proof/1',
          'manifestSha256': sha256.convert(manifestBytes).toString(),
          'externalId': externalId,
          'department': _optionalText(decoded, 'department'),
          'documentType': _optionalText(decoded, 'documentType'),
          'files': planned,
          'warnings': warnings,
        },
        metadata: {
          'title': title,
          'description': _optionalText(decoded, 'description'),
          'creator': _optionalText(decoded, 'creator'),
          'date': _optionalText(decoded, 'createdAt'),
          'category': _optionalText(decoded, 'documentType'),
          'keywords': keywords.join(','),
          'source': 'OA:$externalId',
          'accessLevel': safeAccess.name,
          'warnings': warnings.join(';'),
        },
      );
    } catch (_) {
      await deleteArchiveDirectoryNoFollow(workspace);
      rethrow;
    }
  }

  static Future<void> _copyVerified(
    File source,
    File target, {
    required int expectedSize,
    required String expectedHash,
  }) async {
    final type = await FileSystemEntity.type(source.path, followLinks: false);
    if (type != FileSystemEntityType.file) {
      throw const FormatException('OA payload changed before copy');
    }
    await target.parent.create(recursive: true);
    final temporary = File('${target.path}.${newArchiveId('tmp')}');
    final output = temporary.openWrite();
    var outputClosed = false;
    final digest = _DigestSink();
    final hashInput = sha256.startChunkedConversion(digest);
    var copied = 0;
    try {
      await for (final chunk in source.openRead()) {
        copied += chunk.length;
        if (copied > expectedSize) {
          throw const FormatException('OA payload grew beyond manifest size');
        }
        hashInput.add(chunk);
        output.add(chunk);
      }
      hashInput.close();
      await output.flush();
      await output.close();
      outputClosed = true;
      if (copied != expectedSize || digest.value.toString() != expectedHash) {
        throw const FormatException(
            'OA payload bytes changed or do not match manifest SHA-256');
      }
      await syncFile(temporary);
      await temporary.rename(target.path);
      await syncDirectory(target.parent);
    } catch (_) {
      if (!outputClosed) await output.close();
      if (await temporary.exists()) await temporary.delete();
      rethrow;
    } finally {
      if (!outputClosed) await output.close();
    }
  }

  static String _text(Map<String, dynamic> json, String key) {
    final value = json[key];
    if (value is! String || value.trim().isEmpty) {
      throw FormatException('OA manifest $key is required');
    }
    return value.trim();
  }

  static String _optionalText(Map<String, dynamic> json, String key) {
    final value = json[key];
    return value is String ? value.trim() : '';
  }

  static List<String> _stringList(Object? value) {
    if (value is! List) return const [];
    return value
        .whereType<String>()
        .map((item) => item.trim())
        .where((item) => item.isNotEmpty)
        .take(32)
        .toList(growable: false);
  }
}

class _DigestSink implements Sink<Digest> {
  Digest? value;

  @override
  void add(Digest data) => value = data;

  @override
  void close() {}
}
