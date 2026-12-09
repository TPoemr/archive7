import 'dart:convert';
import 'dart:io';

import 'package:archive7/core/archive/archive_backup_service.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

void main() {
  late _Fixture fixture;
  late Directory bundle;
  late Directory target;

  setUp(() async {
    fixture = await _Fixture.create();
    bundle = await fixture.backup();
    target = Directory(p.join(fixture.temp.path, 'restored'));
  });

  tearDown(() async {
    if (await fixture.temp.exists()) {
      await fixture.temp.delete(recursive: true);
    }
  });

  test('backs up selected trees and restores with relocated package paths',
      () async {
    File(p.join(fixture.live.path, 'unrelated.txt'))
        .writeAsStringSync('ignore');
    File(p.join(fixture.live.path, 'staging', 'partial.txt'))
      ..parent.createSync(recursive: true)
      ..writeAsStringSync('ignore');
    bundle = await fixture.backup();

    final result = await fixture.service.restoreBackup(bundle, target);
    expect(result.rootPath, target.path);
    expect(result.fileCount, greaterThan(3));
    expect(fixture.snapshotCalls, 2);
    expect(fixture.relocationCalls, 1);
    expect(fixture.auditCalls, 1);
    expect(fixture.relocatedOldRoot, fixture.live.path);
    expect(fixture.relocatedNewRoot, target.path);

    final paths = result.manifest.files.map((file) => file.path).toSet();
    expect(paths, contains('archive.sqlite3'));
    expect(paths, contains(fixture.objectKey));
    expect(paths, contains('packages/aip-1/content.txt'));
    expect(paths, contains('quarantine/rejected.bin'));
    expect(paths, contains('governance/dispositions/d1/certificate.json'));
    expect(paths.any((path) => path.startsWith('staging/')), isFalse);
    expect(paths.contains('unrelated.txt'), isFalse);
    expect(result.manifest.schemaVersion, 1);
    expect(result.manifest.dbVersion, 2);
    expect(result.manifest.createdAt.isUtc, isTrue);
    expect(result.manifest.sourceRoot, fixture.live.path);
    expect(
      () => result.manifest.files.add(
        const ArchiveBackupFile(path: 'x', size: 0, sha256: ''),
      ),
      throwsUnsupportedError,
    );

    final db = sqlite3.open(p.join(target.path, 'archive.sqlite3'));
    try {
      expect(db.select('PRAGMA user_version').single.values.single, 2);
      final package = db
          .select('SELECT root_path, manifest_path FROM archive_packages')
          .single;
      expect(package.values[0], p.join(target.path, 'packages', 'aip-1'));
      expect(package.values[1],
          p.join(target.path, 'packages', 'aip-1', 'manifest.json'));
    } finally {
      db.dispose();
    }
    expect(File(p.join(target.path, fixture.objectKey)).readAsStringSync(),
        fixture.objectContents);
    expect(
      File(p.join(target.path, 'packages', 'aip-1', 'content.txt'))
          .readAsStringSync(),
      'package content',
    );
    expect(
      File(p.join(target.path, 'quarantine', 'rejected.bin'))
          .readAsStringSync(),
      'rejected',
    );
    expect(
      File(p.join(target.path, 'governance', 'dispositions', 'd1',
              'certificate.json'))
          .readAsStringSync(),
      '{"certificate":"d1"}',
    );
    final original = sqlite3.open(p.join(fixture.live.path, 'archive.sqlite3'));
    try {
      expect(
        original
            .select('SELECT root_path FROM archive_packages')
            .single
            .values
            .single,
        p.join(fixture.live.path, 'packages', 'aip-1'),
      );
    } finally {
      original.dispose();
    }
  });

  test('rejects destination equal to or inside live root before snapshot',
      () async {
    final inside = Directory(p.join(fixture.live.path, 'backups'))
      ..createSync();
    final calls = fixture.snapshotCalls;
    for (final destination in [fixture.live, inside]) {
      await expectLater(
        fixture.service.createBackup(destination),
        throwsA(isA<FormatException>()),
      );
    }
    expect(fixture.snapshotCalls, calls);
    expect(inside.listSync(), isEmpty);
  });

  test('rejects symlinks in backed-up trees and cleans staging', () async {
    await Link(p.join(fixture.live.path, 'objects', 'linked'))
        .create(p.join(fixture.temp.path, 'outside'));
    final destination = Directory(p.join(fixture.temp.path, 'new-backups'))
      ..createSync();
    await expectLater(
      fixture.service.createBackup(destination),
      throwsA(isA<FormatException>()),
    );
    expect(destination.listSync(), isEmpty);
  });

  test('rejects existing, linked, and live-root restore targets', () async {
    final existing = Directory(target.path)..createSync();
    File(p.join(existing.path, 'keep')).writeAsStringSync('unchanged');
    await expectLater(
      fixture.service.restoreBackup(bundle, existing),
      throwsA(isA<FormatException>()),
    );
    expect(File(p.join(existing.path, 'keep')).readAsStringSync(), 'unchanged');
    expect(fixture.relocationCalls, 0);

    final linked = Directory(p.join(fixture.temp.path, 'linked-target'));
    await Link(linked.path).create(p.join(fixture.temp.path, 'missing'));
    await expectLater(
      fixture.service.restoreBackup(bundle, linked),
      throwsA(isA<FormatException>()),
    );

    final insideLive = Directory(p.join(fixture.live.path, 'new-root'));
    await expectLater(
      fixture.service.restoreBackup(bundle, insideLive),
      throwsA(isA<FormatException>()),
    );
    expect(insideLive.existsSync(), isFalse);
  });

  final invalidBundles = <String, Future<void> Function(_Fixture, Directory)>{};
  invalidBundles['tampered file'] = (_, directory) async {
    File(p.join(directory.path, 'quarantine', 'rejected.bin'))
        .writeAsStringSync('tampered');
  };
  invalidBundles['missing file'] = (_, directory) async {
    File(p.join(directory.path, 'packages', 'aip-1', 'manifest.json'))
        .deleteSync();
  };
  invalidBundles['extra file'] = (_, directory) async {
    File(p.join(directory.path, 'extra.txt')).writeAsStringSync('extra');
  };
  invalidBundles['extra directory'] = (_, directory) async {
    Directory(p.join(directory.path, 'extra')).createSync();
  };
  invalidBundles['symlink'] = (fixture, directory) async {
    await Link(p.join(directory.path, 'objects', 'link'))
        .create(p.join(directory.path, fixture.objectKey));
  };
  invalidBundles['traversal'] = (_, directory) async {
    final manifest = _readManifest(directory);
    (manifest['files'] as List).first['path'] = '../escape';
    _writeManifest(directory, manifest);
  };
  invalidBundles['unsupported schema'] = (_, directory) async {
    final manifest = _readManifest(directory);
    manifest['schemaVersion'] = 2;
    _writeManifest(directory, manifest);
  };
  invalidBundles['wrong size'] = (_, directory) async {
    final manifest = _readManifest(directory);
    final entry = (manifest['files'] as List).firstWhere(
      (item) => item['path'] == 'quarantine/rejected.bin',
    );
    entry['size'] = (entry['size'] as int) + 1;
    _writeManifest(directory, manifest);
  };
  invalidBundles['malformed JSON'] = (_, directory) async {
    File(p.join(directory.path, ArchiveBackupService.manifestName))
        .writeAsStringSync('{');
  };

  for (final invalid in invalidBundles.entries) {
    test('rejects ${invalid.key} bundle without publishing target', () async {
      await invalid.value(fixture, bundle);
      await _expectRejectedRestore(fixture, bundle, target);
      expect(fixture.relocationCalls, 0);
    });
  }

  test('rejects corrupt SQLite even when manifest hash is refreshed', () async {
    final db = File(p.join(bundle.path, 'archive.sqlite3'));
    db.writeAsBytesSync(List<int>.filled(128, 0x42));
    _refreshEntry(bundle, 'archive.sqlite3');
    await _expectRejectedRestore(fixture, bundle, target);
  });

  test('rejects foreign key violations after manifest verification', () async {
    final db = sqlite3.open(p.join(bundle.path, 'archive.sqlite3'));
    db.execute('PRAGMA foreign_keys = OFF');
    db.execute(
        "INSERT INTO children(id, parent_id) VALUES('orphan', 'absent')");
    db.dispose();
    _refreshEntry(bundle, 'archive.sqlite3');
    await _expectRejectedRestore(fixture, bundle, target);
  });

  test('rejects database user version below two', () async {
    final oldFixture = await _Fixture.create(userVersion: 1);
    addTearDown(() => oldFixture.temp.delete(recursive: true));
    final oldBundle = await oldFixture.backup();
    final oldTarget = Directory(p.join(oldFixture.temp.path, 'restored'));
    await expectLater(
      oldFixture.service.restoreBackup(oldBundle, oldTarget),
      throwsA(isA<FormatException>().having(
        (error) => error.message,
        'message',
        contains('user_version'),
      )),
    );
    expect(oldTarget.existsSync(), isFalse);
    expect(oldFixture.relocationCalls, 0);
  });

  test('rejects database user version above supported schema', () async {
    final futureFixture = await _Fixture.create(userVersion: 8);
    addTearDown(() => futureFixture.temp.delete(recursive: true));
    final futureBundle = await futureFixture.backup();
    final futureTarget = Directory(p.join(futureFixture.temp.path, 'restored'));
    await expectLater(
      futureFixture.service.restoreBackup(futureBundle, futureTarget),
      throwsA(isA<FormatException>().having(
        (error) => error.message,
        'message',
        contains('user_version'),
      )),
    );
    expect(futureTarget.existsSync(), isFalse);
  });

  test('rejects failed audit chain and removes relocated staging', () async {
    fixture.auditValid = false;
    await _expectRejectedRestore(fixture, bundle, target);
    expect(fixture.relocationCalls, 1);
    expect(fixture.auditCalls, 1);
  });

  test('rejects CAS mismatch even when file manifest is refreshed', () async {
    File(p.join(bundle.path, fixture.objectKey))
        .writeAsStringSync('different payload');
    _refreshEntry(bundle, fixture.objectKey);
    await _expectRejectedRestore(fixture, bundle, target);
  });

  test('rejects CAS traversal in bitstream metadata', () async {
    final db = sqlite3.open(p.join(bundle.path, 'archive.sqlite3'));
    db.execute("UPDATE bitstreams SET object_key = '../outside'");
    db.dispose();
    _refreshEntry(bundle, 'archive.sqlite3');
    await _expectRejectedRestore(fixture, bundle, target);
  });

  test('cleans staging and publishes nothing when backup is cancelled',
      () async {
    final destination = Directory(p.join(fixture.temp.path, 'cancel-backups'))
      ..createSync();
    var cancelled = false;
    await expectLater(
      fixture.service.createBackup(
        destination,
        shouldCancel: () => cancelled,
        progress: (update) {
          if (update.phase == 'copying') cancelled = true;
        },
      ),
      throwsA(isA<ArchiveBackupCancelledException>()),
    );
    expect(destination.listSync(), isEmpty);
  });

  test('cleans staging and publishes nothing when restore is cancelled',
      () async {
    var cancelled = false;
    await expectLater(
      fixture.service.restoreBackup(
        bundle,
        target,
        shouldCancel: () => cancelled,
        progress: (update) {
          if (update.phase == 'copying') cancelled = true;
        },
      ),
      throwsA(isA<ArchiveBackupCancelledException>()),
    );
    expect(target.existsSync(), isFalse);
    _expectNoStaging(fixture.temp);
  });

  test('cleans staging when relocation callback fails', () async {
    fixture.failRelocation = true;
    await expectLater(
      fixture.service.restoreBackup(bundle, target),
      throwsA(isA<StateError>()),
    );
    expect(target.existsSync(), isFalse);
    _expectNoStaging(fixture.temp);
  });

  test('rejects a snapshot callback that writes outside staging', () async {
    final destination = Directory(p.join(fixture.temp.path, 'bad-snapshot'))
      ..createSync();
    fixture.wrongSnapshot = true;
    await expectLater(
      fixture.service.createBackup(destination),
      throwsA(isA<FormatException>()),
    );
    expect(destination.listSync(), isEmpty);
  });
}

Future<void> _expectRejectedRestore(
  _Fixture fixture,
  Directory bundle,
  Directory target,
) async {
  await expectLater(
    fixture.service.restoreBackup(bundle, target),
    throwsA(isA<FormatException>()),
  );
  expect(target.existsSync(), isFalse);
  _expectNoStaging(fixture.temp);
}

void _expectNoStaging(Directory parent) {
  expect(
    parent.listSync().where((entity) => entity.path.endsWith('.staging')),
    isEmpty,
  );
}

Map<String, dynamic> _readManifest(Directory bundle) =>
    jsonDecode(File(p.join(bundle.path, ArchiveBackupService.manifestName))
        .readAsStringSync()) as Map<String, dynamic>;

void _writeManifest(Directory bundle, Map<String, dynamic> manifest) {
  File(p.join(bundle.path, ArchiveBackupService.manifestName))
      .writeAsStringSync('${jsonEncode(manifest)}\n');
}

void _refreshEntry(Directory bundle, String path) {
  final manifest = _readManifest(bundle);
  final file = File(p.join(bundle.path, path));
  final entry = (manifest['files'] as List).firstWhere(
    (item) => item['path'] == path,
  );
  entry['size'] = file.lengthSync();
  entry['sha256'] = sha256.convert(file.readAsBytesSync()).toString();
  _writeManifest(bundle, manifest);
}

class _Fixture {
  _Fixture({
    required this.temp,
    required this.live,
    required this.backupParent,
    required this.service,
    required this.objectKey,
    required this.objectContents,
  });

  final Directory temp;
  final Directory live;
  final Directory backupParent;
  final ArchiveBackupService service;
  final String objectKey;
  final String objectContents;
  bool auditValid = true;
  bool failRelocation = false;
  bool wrongSnapshot = false;
  int snapshotCalls = 0;
  int relocationCalls = 0;
  int auditCalls = 0;
  String? relocatedOldRoot;
  String? relocatedNewRoot;

  static Future<_Fixture> create({int userVersion = 2}) async {
    final temp = await Directory.systemTemp.createTemp('a7-backup-test-');
    final live = Directory(p.join(temp.path, 'live'))..createSync();
    final backupParent = Directory(p.join(temp.path, 'backups'))..createSync();
    const objectContents = 'archived content';
    final objectHash = sha256.convert(utf8.encode(objectContents)).toString();
    final objectKey =
        'objects/${objectHash.substring(0, 2)}/${objectHash.substring(2, 4)}/$objectHash';
    File(p.join(live.path, objectKey))
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(objectContents);
    final packageRoot = Directory(p.join(live.path, 'packages', 'aip-1'))
      ..createSync(recursive: true);
    File(p.join(packageRoot.path, 'content.txt'))
        .writeAsStringSync('package content');
    final packageManifest = File(p.join(packageRoot.path, 'manifest.json'))
      ..writeAsStringSync('{"package":"aip-1"}');
    File(p.join(live.path, 'quarantine', 'rejected.bin'))
      ..parent.createSync(recursive: true)
      ..writeAsStringSync('rejected');
    File(p.join(
        live.path, 'governance', 'dispositions', 'd1', 'certificate.json'))
      ..parent.createSync(recursive: true)
      ..writeAsStringSync('{"certificate":"d1"}');
    final db = sqlite3.open(p.join(live.path, 'archive.sqlite3'));
    db.execute('''
      CREATE TABLE parents(id TEXT PRIMARY KEY);
      CREATE TABLE children(
        id TEXT PRIMARY KEY,
        parent_id TEXT NOT NULL REFERENCES parents(id)
      );
      INSERT INTO parents(id) VALUES('parent');
      CREATE TABLE bitstreams(
        id TEXT PRIMARY KEY,
        object_key TEXT NOT NULL,
        sha256 TEXT NOT NULL,
        size INTEGER NOT NULL
      );
      CREATE TABLE archive_packages(
        id TEXT PRIMARY KEY,
        root_path TEXT NOT NULL,
        manifest_path TEXT NOT NULL
      );
    ''');
    db.execute(
      'INSERT INTO bitstreams(id, object_key, sha256, size) VALUES(?, ?, ?, ?)',
      [
        'bitstream-1',
        objectKey,
        objectHash,
        utf8.encode(objectContents).length
      ],
    );
    db.execute(
      'INSERT INTO archive_packages(id, root_path, manifest_path) VALUES(?, ?, ?)',
      ['aip-1', packageRoot.path, packageManifest.path],
    );
    db.execute('PRAGMA user_version = $userVersion');
    db.dispose();

    late _Fixture fixture;
    final service = ArchiveBackupService(
      liveRoot: live,
      snapshotDatabase: (target) async {
        fixture.snapshotCalls++;
        final source = sqlite3.open(p.join(live.path, 'archive.sqlite3'));
        try {
          source.execute('PRAGMA wal_checkpoint(TRUNCATE)');
          if (fixture.wrongSnapshot) {
            final wrongPath = p.join(temp.path, 'wrong-snapshot.sqlite3');
            final wrong = sqlite3.open(wrongPath);
            try {
              await for (final _ in source.backup(wrong)) {}
            } finally {
              wrong.dispose();
            }
            return File(wrongPath);
          }
          final snapshot = sqlite3.open(target.path);
          try {
            await for (final _ in source.backup(snapshot)) {}
          } finally {
            snapshot.dispose();
          }
        } finally {
          source.dispose();
        }
        return target;
      },
      relocateDatabase: (database, oldRoot, newRoot) async {
        fixture.relocationCalls++;
        fixture.relocatedOldRoot = oldRoot;
        fixture.relocatedNewRoot = newRoot;
        if (fixture.failRelocation) throw StateError('relocation failed');
        final db = sqlite3.open(database.path);
        try {
          db.execute(
            'UPDATE archive_packages SET '
            'root_path = REPLACE(root_path, ?, ?), '
            'manifest_path = REPLACE(manifest_path, ?, ?)',
            [oldRoot, newRoot, oldRoot, newRoot],
          );
        } finally {
          db.dispose();
        }
      },
      verifyAuditChain: (database) {
        fixture.auditCalls++;
        expect(database.path, contains('.staging'));
        return fixture.auditValid;
      },
    );
    fixture = _Fixture(
      temp: temp,
      live: live,
      backupParent: backupParent,
      service: service,
      objectKey: objectKey,
      objectContents: objectContents,
    );
    return fixture;
  }

  Future<Directory> backup() async {
    final result = await service.createBackup(backupParent);
    expect(p.dirname(result.bundlePath), backupParent.path);
    expect(p.basename(result.bundlePath), startsWith('archive7-backup-'));
    return result.bundle;
  }
}
