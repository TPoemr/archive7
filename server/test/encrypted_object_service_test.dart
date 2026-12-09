import 'dart:io';
import 'dart:typed_data';

import 'package:archive7_server/src/storage/encrypted_object_service.dart';
import 'package:archive7_server/src/storage/envelope_cipher.dart';
import 'package:archive7_server/src/storage/s3_store.dart';
import 'package:test/test.dart';

void main() {
  late Directory root;
  late _MemoryS3 objects;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('a7-encrypted-object-');
    objects = _MemoryS3();
  });

  tearDown(() async => root.delete(recursive: true));

  test('large object is encrypted in bounded segments and restored exactly',
      () async {
    final source = File('${root.path}/source.bin');
    final bytes = List<int>.generate(5000, (i) => i % 251);
    await source.writeAsBytes(bytes);
    final service = EncryptedObjectService(
      kms: LocalDevelopmentKms(Uint8List.fromList(List<int>.filled(32, 11))),
      objects: objects,
      tenantId: 'tenant-a',
      segmentBytes: 1024,
    );
    final object = await service.upload(source, objectId: 'object-1');
    expect(object.segments, hasLength(5));
    expect(object.size, bytes.length);
    for (final segment in object.segments) {
      expect(
          objects.values[segment.objectKey],
          isNot(contains(bytes.sublist(
              segment.offset,
              segment.offset + 1024 < bytes.length
                  ? segment.offset + 1024
                  : bytes.length))));
    }
    final restored = File('${root.path}/restored.bin');
    await service.download(object, restored);
    expect(await restored.readAsBytes(), bytes);
  });

  test('ciphertext tampering is detected before publishing plaintext',
      () async {
    final source = File('${root.path}/source.bin')..writeAsStringSync('secret');
    final service = EncryptedObjectService(
      kms: LocalDevelopmentKms(Uint8List.fromList(List<int>.filled(32, 12))),
      objects: objects,
      tenantId: 'tenant-a',
    );
    final object = await service.upload(source, objectId: 'object-2');
    final key = object.segments.single.objectKey;
    final tampered = Uint8List.fromList(objects.values[key]!)..[10] ^= 1;
    objects.values[key] = tampered;
    final restored = File('${root.path}/restored.bin');
    await expectLater(service.download(object, restored), throwsA(anything));
  });
}

class _MemoryS3 extends S3ObjectStore {
  _MemoryS3()
      : super(const S3Config(
          endpoint: 'https://s3.example.test',
          bucket: 'bucket',
          region: 'us-east-1',
          accessKey: 'access',
          secretKey: 'secret',
        ));

  final Map<String, List<int>> values = {};

  @override
  Future<void> putObject(String key, List<int> bytes) async =>
      values[key] = bytes;

  @override
  Future<List<int>> getObject(String key) async => values[key]!;

  @override
  Future<void> deleteObject(String key) async => values.remove(key);
}
