import 'dart:io';

import 'package:archive7/core/archive/archive_database.dart';
import 'package:archive7/core/archive/archive_models.dart';
import 'package:archive7/core/archive/archive_object_store.dart';
import 'package:archive7/core/archive/archive_professional_index_service.dart';
import 'package:archive7/core/search/archive_content_search.dart';
import 'package:archive7/engine/archive_engine.dart';
import 'package:archive7/engine/archive_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  late _Fixture fixture;

  setUp(() async {
    fixture = await _Fixture.create();
  });

  tearDown(() async {
    await fixture.close();
  });

  test('indexes the verified original and cleans its private workspace',
      () async {
    final object = await fixture.add('report.TXT', 'searchable original');
    final extractor = _FakeExtractor();
    final progress = <ContentIndexProgress>[];
    final service = ArchiveProfessionalIndexService(
      fixture.database,
      fixture.store,
      extractor: extractor.call,
      extractorName: 'fake',
    );

    final run = await service.index(
      [object],
      onProgress: progress.add,
    );

    expect(run.indexed, 1);
    expect(run.done, 1);
    expect(run.failed, 0);
    expect(run.cancelled, isFalse);
    expect(progress.first.done, 0);
    expect(progress.last.done, 1);
    expect(extractor.paths.single, endsWith('source.TXT'));
    expect(extractor.names.single, 'report.TXT');
    expect(await File(extractor.paths.single).exists(), isFalse);
    expect(await File(extractor.paths.single).parent.exists(), isFalse);

    final entry = fixture.database.contentIndexFor(object.id)!;
    expect(entry.status, ContentIndexStatus.indexed);
    expect(entry.text, 'searchable original');
    expect(entry.sourceSha256, object.sha256);
    expect(entry.extractor, 'fake');
    expect(entry.updatedAt.isUtc, isTrue);
  });

  test('skips unchanged source SHA-256 unless forced', () async {
    final object = await fixture.add('incremental.txt', 'same bytes');
    final extractor = _FakeExtractor();
    final service = ArchiveProfessionalIndexService(
      fixture.database,
      fixture.store,
      extractor: extractor.call,
    );

    final first = await service.index([object]);
    final second = await service.index([object]);
    final forced = await service.index([object], force: true);

    expect([first.indexed, second.unchanged, forced.indexed], [1, 1, 1]);
    expect(extractor.calls.length, 2);
    expect(fixture.database.contentIndexFor(object.id)!.status,
        ContentIndexStatus.indexed);
  });

  test('records extractor failures without stopping later objects', () async {
    final bad = await fixture.add('bad.txt', 'bad');
    final good = await fixture.add('good.txt', 'good');
    final service = ArchiveProfessionalIndexService(
      fixture.database,
      fixture.store,
      extractor: (file, {name, maxFileBytes}) async {
        if (name == 'bad.txt') throw const FormatException('unsupported');
        return (text: await file.readAsString(), metadata: false);
      },
    );

    final run = await service.index([bad, good]);

    expect(run.failed, 1);
    expect(run.indexed, 1);
    expect(run.failures.single.contentId, bad.id);
    expect(fixture.database.contentIndexFor(bad.id)!.status,
        ContentIndexStatus.failed);
    expect(fixture.database.contentIndexFor(good.id)!.status,
        ContentIndexStatus.indexed);
    expect(() => run.failures.add((contentId: 'x', error: 'x')),
        throwsUnsupportedError);
  });

  test('rejects a corrupted original bitstream before extraction', () async {
    final object = await fixture.add('corrupt.txt', 'expected');
    final bitstream = fixture.database.bitstreamById(
      fixture.database.representationsForContent(object.id).single.bitstreamId,
    );
    await fixture.store.fileFor(bitstream).writeAsString('tampered');
    final extractor = _FakeExtractor();
    final service = ArchiveProfessionalIndexService(
      fixture.database,
      fixture.store,
      extractor: extractor.call,
    );

    final run = await service.index([object]);

    expect(run.failed, 1);
    expect(extractor.calls, isEmpty);
    expect(fixture.database.contentIndexFor(object.id)!.status,
        ContentIndexStatus.failed);
  });

  test('cancellation prevents persistence and still removes temp files',
      () async {
    final object = await fixture.add('cancel.txt', 'cancel me');
    var cancelled = false;
    String? extractedPath;
    final service = ArchiveProfessionalIndexService(
      fixture.database,
      fixture.store,
      extractor: (file, {name, maxFileBytes}) async {
        extractedPath = file.path;
        expect(await file.exists(), isTrue);
        cancelled = true;
        return (text: 'must not be saved', metadata: false);
      },
    );

    final run = await service.index([object], shouldCancel: () => cancelled);

    expect(run.cancelled, isTrue);
    expect(run.done, 0);
    expect(run.indexed, 0);
    expect(fixture.database.contentIndexFor(object.id), isNull);
    expect(extractedPath, isNotNull);
    expect(await File(extractedPath!).exists(), isFalse);
    expect(await File(extractedPath!).parent.exists(), isFalse);
  });

  test('missing originals and null extraction are explicitly skipped',
      () async {
    final missing =
        await fixture.add('missing.txt', 'missing', original: false);
    final unsupported = await fixture.add('unsupported.bin', 'bytes');
    final service = ArchiveProfessionalIndexService(
      fixture.database,
      fixture.store,
      extractor: (file, {name, maxFileBytes}) async => null,
    );

    final run = await service.index([missing, unsupported]);

    expect(run.skipped, 2);
    expect(run.indexed, 0);
    expect(fixture.database.contentIndexFor(missing.id)!.status,
        ContentIndexStatus.skipped);
    expect(fixture.database.contentIndexFor(unsupported.id)!.status,
        ContentIndexStatus.skipped);
  });

  test('raw-file extraction honors format, size limit, and index reuse',
      () async {
    final source = File(p.join(fixture.temp.path, 'raw.txt'));
    const text = 'raw searchable text';
    final units = text.codeUnits;
    source.writeAsBytesSync([
      0xFF,
      0xFE,
      for (final unit in units) ...[unit & 0xFF, unit >> 8],
    ]);
    final search = _RecordingContentSearch(
      ArchiveService(engine: _CopyEngine(source)),
    );

    final raw = await search.extractFile(source, name: 'renamed.TXT');
    expect(raw!.text, 'raw searchable text');
    expect(raw.metadata, isFalse);
    expect(await search.extractFile(source, maxFileBytes: 1), isNull);
    expect(await search.extractFile(source, name: 'unknown.bin'), isNull);

    search.rawFileCalls = 0;
    final reused = await search.extractForIndex(
      'unused.archive',
      ArchiveEntry(
        path: 'docs/raw.txt',
        name: 'raw.txt',
        size: source.lengthSync(),
        packedSize: source.lengthSync(),
        crc: null,
        modified: null,
        isDirectory: false,
        attributes: null,
      ),
    );
    expect(reused!.text, 'raw searchable text');
    expect(search.rawFileCalls, 1);
  });
}

class _FakeExtractor {
  final calls = <String>[];
  final paths = <String>[];
  final names = <String?>[];

  Future<({String text, bool metadata})> call(
    File file, {
    String? name,
    int? maxFileBytes,
  }) async {
    calls.add(file.path);
    paths.add(file.path);
    names.add(name);
    return (text: await file.readAsString(), metadata: false);
  }
}

class _RecordingContentSearch extends ArchiveContentSearchService {
  _RecordingContentSearch(super.service);

  int rawFileCalls = 0;

  @override
  Future<({String text, bool metadata})?> extractFile(
    File file, {
    String? name,
    int? maxFileBytes,
  }) {
    rawFileCalls++;
    return super.extractFile(file, name: name, maxFileBytes: maxFileBytes);
  }
}

class _CopyEngine extends ArchiveEngine {
  _CopyEngine(this.source);

  final File source;

  @override
  String get name => 'copy-fixture';

  @override
  Future<bool> extractEntryToFile(
    String archivePath,
    String entryPath,
    String outputPath, {
    String? password,
  }) async {
    await source.copy(outputPath);
    return true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Fixture {
  _Fixture(this.temp, this.database, this.store);

  final Directory temp;
  final ArchiveDatabase database;
  final ArchiveObjectStore store;
  int _sequence = 0;

  static Future<_Fixture> create() async {
    final temp = await Directory.systemTemp.createTemp('a7_prof_index_test_');
    final database = ArchiveDatabase(Directory(p.join(temp.path, 'database')));
    await database.open();
    database.ensureOrganization('Test organization');
    final repository = database.ensureDefaultRepository();
    final now = DateTime.utc(2026, 1, 1);
    database.insertAccession(Accession(
      id: 'accession',
      repositoryId: repository.id,
      title: 'Accession',
      source: 'test',
      status: AccessionStatus.accepted,
      createdAt: now,
      createdBy: 'tester',
    ));
    database.insertUnit(ArchivalUnit(
      id: 'unit',
      repositoryId: repository.id,
      accessionId: 'accession',
      parentId: null,
      level: ArchivalLevel.file,
      archiveNumber: 'F0001',
      title: 'Unit',
      description: '',
      accessLevel: AccessLevel.internal,
      createdAt: now,
    ));
    return _Fixture(
      temp,
      database,
      ArchiveObjectStore(Directory(p.join(temp.path, 'store'))),
    );
  }

  Future<ContentObject> add(
    String name,
    String contents, {
    bool original = true,
  }) async {
    final sequence = ++_sequence;
    final source = File(p.join(temp.path, 'input-$sequence-$name'));
    await source.writeAsString(contents);
    final bitstream = await store.put(source);
    final object = ContentObject(
      id: 'content-$sequence',
      unitId: 'unit',
      name: name,
      mime: 'text/plain',
      size: bitstream.size,
      sha256: bitstream.sha256,
      createdAt: DateTime.utc(2026, 1, 1),
      accessLevel: AccessLevel.internal,
    );
    database.insertContent(object);
    database.insertBitstream(bitstream);
    if (original) {
      database.insertRepresentation(Representation(
        id: 'representation-$sequence',
        contentId: object.id,
        role: RepresentationRole.original,
        bitstreamId: bitstream.id,
        format: 'text/plain',
        createdAt: object.createdAt,
        sourceSha256: object.sha256,
      ));
    }
    return object;
  }

  Future<void> close() async {
    await database.close();
    await temp.delete(recursive: true);
  }
}
