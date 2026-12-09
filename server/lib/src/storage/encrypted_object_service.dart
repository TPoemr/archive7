import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'envelope_cipher.dart';
import 'native_sha256.dart';
import 's3_store.dart';

class EncryptedSegment {
  const EncryptedSegment({
    required this.index,
    required this.offset,
    required this.plaintextSha256,
    required this.ciphertextSha256,
    required this.objectKey,
  });

  final int index;
  final int offset;
  final String plaintextSha256;
  final String ciphertextSha256;
  final String objectKey;
}

class EncryptedObject {
  const EncryptedObject({
    required this.objectKey,
    required this.keyId,
    required this.wrappedDataKey,
    required this.size,
    required this.sha256,
    required this.segments,
  });

  final String objectKey;
  final String keyId;
  final Uint8List wrappedDataKey;
  final int size;
  final String sha256;
  final List<EncryptedSegment> segments;

  Map<String, Object?> toJson() => {
        'objectKey': objectKey,
        'keyId': keyId,
        'wrappedDataKey': base64Url.encode(wrappedDataKey),
        'size': size,
        'sha256': sha256,
        'segments': segments
            .map((segment) => {
                  'index': segment.index,
                  'offset': segment.offset,
                  'plaintextSha256': segment.plaintextSha256,
                  'ciphertextSha256': segment.ciphertextSha256,
                  'objectKey': segment.objectKey,
                })
            .toList(),
      };

  factory EncryptedObject.fromJson({
    required String objectKey,
    required String keyId,
    required Uint8List wrappedDataKey,
    required int size,
    required String sha256,
    required String segmentsJson,
  }) {
    final json = jsonDecode(segmentsJson) as Map<String, dynamic>;
    final storedWrapped =
        base64Url.decode(base64Url.normalize(json['wrappedDataKey'] as String));
    final wrappedMatches = storedWrapped.length == wrappedDataKey.length &&
        List.generate(storedWrapped.length,
                (i) => storedWrapped[i] == wrappedDataKey[i])
            .every((matches) => matches);
    if (json['objectKey'] != objectKey) {
      throw const FormatException('Encrypted object key mismatch');
    }
    if (json['keyId'] != keyId) {
      throw const FormatException('KMS key mismatch');
    }
    if (json['size'] != size) {
      throw const FormatException('Object size mismatch');
    }
    if (json['sha256'] != sha256) {
      throw const FormatException('Object hash mismatch');
    }
    if (!wrappedMatches) {
      throw FormatException(
          'Wrapped data key mismatch: ${storedWrapped.length}/${wrappedDataKey.length} bytes');
    }
    final rawSegments = json['segments'];
    if (rawSegments is! List) {
      throw const FormatException('Invalid encrypted segments');
    }
    return EncryptedObject(
      objectKey: objectKey,
      keyId: keyId,
      wrappedDataKey: wrappedDataKey,
      size: size,
      sha256: sha256,
      segments: rawSegments.map((raw) {
        final segment = raw as Map<String, dynamic>;
        return EncryptedSegment(
          index: segment['index'] as int,
          offset: segment['offset'] as int,
          plaintextSha256: segment['plaintextSha256'] as String,
          ciphertextSha256: segment['ciphertextSha256'] as String,
          objectKey: segment['objectKey'] as String,
        );
      }).toList(growable: false),
    );
  }
}

class EncryptedObjectService {
  EncryptedObjectService({
    required KmsClient kms,
    required S3ObjectStore objects,
    required this.tenantId,
    this.segmentBytes = 16 * 1024 * 1024,
    this.dataKeyId = 'archive7-platform-data-key',
  })  : _kms = kms,
        _objects = objects;

  final KmsClient _kms;
  final S3ObjectStore _objects;
  final EnvelopeCipher _cipher = const EnvelopeCipher();
  final String tenantId;
  final int segmentBytes;
  final String dataKeyId;

  Future<EncryptedObject> upload(File file, {required String objectId}) async {
    _validateId(tenantId, 'tenant');
    _validateId(objectId, 'object');
    final dataKey = await _kms.generateDataKey(
      dataKeyId,
      encryptionContext: _kmsContext(objectId),
    );
    final prefix = 'tenants/$tenantId/objects/$objectId/segments';
    final segments = <EncryptedSegment>[];
    final uploaded = <String>[];
    final digest = _ObjectDigest();
    var pending = BytesBuilder(copy: false);
    var offset = 0;
    var total = 0;

    Future<void> flushSegment() async {
      if (pending.length == 0) return;
      final plaintext = pending.takeBytes();
      final index = segments.length;
      final key = '$prefix/$index';
      final aad = utf8.encode('$tenantId:$objectId:$index');
      final ciphertext = await _cipher.encrypt(
        plaintext: plaintext,
        dataKey: dataKey.plaintext,
        aad: aad,
      );
      await _objects.putObject(key, ciphertext);
      uploaded.add(key);
      segments.add(EncryptedSegment(
        index: index,
        offset: offset,
        plaintextSha256: _hash(plaintext),
        ciphertextSha256: _hash(ciphertext),
        objectKey: key,
      ));
      offset += plaintext.length;
      total += plaintext.length;
    }

    try {
      await for (final chunk in file.openRead()) {
        digest.add(chunk);
        var cursor = 0;
        while (cursor < chunk.length) {
          final take = segmentBytes - pending.length;
          final end =
              cursor + take < chunk.length ? cursor + take : chunk.length;
          pending.add(chunk.sublist(cursor, end));
          cursor = end;
          if (pending.length == segmentBytes) await flushSegment();
        }
      }
      await flushSegment();
      return EncryptedObject(
        objectKey: prefix,
        keyId: dataKey.keyId,
        wrappedDataKey: dataKey.wrapped,
        size: total,
        sha256: digest.finish(),
        segments: List.unmodifiable(segments),
      );
    } catch (_) {
      for (final key in uploaded) {
        try {
          await _objects.deleteObject(key);
        } on Object {
          // Best-effort cleanup; the failed upload is never published.
        }
      }
      rethrow;
    }
  }

  Future<void> download(EncryptedObject object, File destination) async {
    _validateId(tenantId, 'tenant');
    final objectMatch =
        RegExp('^tenants/$tenantId/objects/([A-Za-z0-9_-]{1,128})/segments\$')
            .firstMatch(object.objectKey);
    if (objectMatch == null) {
      throw const FormatException('Invalid encrypted object key');
    }
    final objectId = objectMatch.group(1)!;
    final dataKey = await _kms.decryptDataKey(
      keyId: object.keyId,
      wrapped: object.wrappedDataKey,
      encryptionContext: _kmsContext(objectId),
    );
    final output = destination.openWrite();
    final digest = _ObjectDigest();
    var offset = 0;
    try {
      for (var index = 0; index < object.segments.length; index++) {
        final segment = object.segments[index];
        if (segment.index != index || segment.offset != offset) {
          throw const FormatException('Invalid segment order');
        }
        if (segment.objectKey != '${object.objectKey}/$index') {
          throw const FormatException('Segment belongs to another object');
        }
        final ciphertext = await _objects.getObject(segment.objectKey);
        if (_hash(ciphertext) != segment.ciphertextSha256) {
          throw const FormatException('Ciphertext hash mismatch');
        }
        final plaintext = await _cipher.decrypt(
          ciphertext: Uint8List.fromList(ciphertext),
          dataKey: dataKey,
          aad: utf8.encode('$tenantId:$objectId:${segment.index}'),
        );
        if (_hash(plaintext) != segment.plaintextSha256) {
          throw const FormatException('Plaintext hash mismatch');
        }
        digest.add(plaintext);
        output.add(plaintext);
        offset += plaintext.length;
      }
      final downloadedHash = digest.finish();
      if (offset != object.size || downloadedHash != object.sha256) {
        throw const FormatException('Downloaded object hash or size mismatch');
      }
      await output.flush();
    } finally {
      await output.close();
    }
  }

  Map<String, String> _kmsContext(String objectId) => {
        'tenantId': tenantId,
        'objectId': objectId,
        'purpose': 'archive7-object',
      };

  static String _hash(List<int> bytes) {
    final native = NativeSha256.create();
    if (native != null) {
      native.update(bytes);
      return native.finish();
    }
    return sha256.convert(bytes).toString();
  }

  static void _validateId(String value, String label) {
    if (!RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(value)) {
      throw FormatException('Invalid $label identifier');
    }
  }
}

class _ObjectDigest {
  _ObjectDigest() : _native = NativeSha256.create();

  final NativeSha256? _native;
  final _collector = _DigestCollector();
  ByteConversionSink? _dartDigest;

  void add(List<int> bytes) {
    if (_native != null) {
      _native.update(bytes);
    } else {
      final digest = _dartDigest ??= sha256.startChunkedConversion(_collector);
      digest.add(bytes);
    }
  }

  String finish() {
    if (_native != null) return _native.finish();
    _dartDigest?.close();
    return _collector.value!.toString();
  }
}

class _DigestCollector implements Sink<Digest> {
  Digest? value;

  @override
  void add(Digest data) => value = data;

  @override
  void close() {}
}
