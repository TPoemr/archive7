import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive7_server/src/storage/encrypted_object_service.dart';
import 'package:archive7_server/src/storage/envelope_cipher.dart';
import 'package:archive7_server/src/storage/s3_store.dart';

Future<void> main(List<String> arguments) async {
  final bytes = int.parse(_option(arguments, 'bytes') ?? '107374182400');
  final segmentMib = int.parse(_option(arguments, 'segment-mib') ?? '16');
  if (bytes < 1 || segmentMib < 1 || segmentMib > 256) {
    throw ArgumentError('Invalid ingest benchmark size');
  }
  final directory = Directory('.runtime');
  await directory.create(recursive: true);
  final source = File(
      '${directory.path}/ingest-benchmark-${DateTime.now().microsecondsSinceEpoch}.bin');
  final randomAccess = await source.open(mode: FileMode.write);
  await randomAccess.truncate(bytes);
  await randomAccess.close();
  final sink = _DiscardObjectSink();
  final service = EncryptedObjectService(
    kms: LocalDevelopmentKms(Uint8List.fromList(List<int>.filled(32, 41))),
    objects: sink,
    tenantId: 'benchmark-tenant',
    segmentBytes: segmentMib * 1024 * 1024,
  );
  final baselineRss = ProcessInfo.currentRss;
  final stopwatch = Stopwatch()..start();
  try {
    final object = await service.upload(source, objectId: 'benchmark-object');
    stopwatch.stop();
    final maxRss = sink.maxRss > baselineRss ? sink.maxRss : baselineRss;
    final additionalRssMb = (maxRss - baselineRss) / (1024 * 1024);
    final seconds = stopwatch.elapsedMicroseconds / 1000000.0;
    final report = {
      'benchmark': 'encrypted-streaming-ingest',
      'bytes': object.size,
      'requestedBytes': bytes,
      'segments': object.segments.length,
      'segmentMiB': segmentMib,
      'sha256': object.sha256,
      'elapsedSeconds': double.parse(seconds.toStringAsFixed(3)),
      'throughputMiBPerSecond':
          double.parse((bytes / (1024 * 1024) / seconds).toStringAsFixed(3)),
      'baselineRssBytes': baselineRss,
      'maxRssBytes': maxRss,
      'additionalRssMb': double.parse(additionalRssMb.toStringAsFixed(3)),
      'additionalRssUnder512Mb': additionalRssMb <= 512,
      'durableObjectStorage': false,
      'sink': 'discard-after-encryption-and-hash',
      'measuredAt': DateTime.now().toUtc().toIso8601String(),
    };
    stdout.writeln(jsonEncode(report));
    if (object.size != bytes || additionalRssMb > 512) exitCode = 1;
  } finally {
    await source.delete();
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

class _DiscardObjectSink extends S3ObjectStore {
  _DiscardObjectSink()
      : super(const S3Config(
          endpoint: 'https://benchmark.invalid',
          bucket: 'benchmark',
          region: 'us-east-1',
          accessKey: 'benchmark',
          secretKey: 'benchmark',
        ));

  int storedSegments = 0;
  int maxRss = 0;

  @override
  Future<void> putObject(String key, List<int> bytes) async {
    if (bytes.length < 28) throw StateError('Truncated encrypted segment');
    storedSegments++;
    final rss = ProcessInfo.currentRss;
    if (rss > maxRss) maxRss = rss;
  }

  @override
  Future<List<int>> getObject(String key) async => throw UnimplementedError();

  @override
  Future<void> deleteObject(String key) async {}
}
