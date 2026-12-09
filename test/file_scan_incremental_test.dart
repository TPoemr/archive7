import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive7/core/state/app_state.dart';
import 'package:archive7/core/state/models.dart';
import 'package:archive7/core/state/preferences_service.dart';
import 'package:archive7/engine/archive_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('同步扫描逐目录发布结果并保持加载状态', () async {
    final root = Directory.systemTemp.createTempSync('a7-incremental-');
    addTearDown(() => root.deleteSync(recursive: true));
    final sync = Directory('${root.path}/sync')..createSync();
    final nested = Directory('${sync.path}/nested')..createSync();
    File('${sync.path}/root.txt').writeAsStringSync('root');
    File('${nested.path}/child.txt').writeAsStringSync('child');
    final gate = Completer<ArchiveQuery<List<ArchiveFile>>>();
    final service = _ScanService(nestedGate: gate);
    final state = _state(root.path, sync.path, service);

    final scan = state.scanAllSyncFiles();
    await _until(() => state.files.any((file) => file.name == 'root'));

    expect(state.syncBrowseLoading, isTrue);
    expect(state.files.any((file) => file.name == 'nested/child'), isFalse);
    gate.complete(ArchiveQuery.ok([
      _file(nested, 'child.txt'),
    ]));
    await scan;

    expect(state.syncBrowseLoading, isFalse);
    expect(state.files.map((file) => file.name), contains('nested/child'));
  });

  test('新扫描立即使旧递归失效且旧结果不能覆盖新目录', () async {
    final root = Directory.systemTemp.createTempSync('a7-scan-cancel-');
    addTearDown(() => root.deleteSync(recursive: true));
    final sync = Directory('${root.path}/sync')..createSync();
    final nested = Directory('${sync.path}/nested')..createSync();
    final other = Directory('${root.path}/other')..createSync();
    File('${sync.path}/root.txt').writeAsStringSync('root');
    File('${other.path}/other.txt').writeAsStringSync('other');
    final gate = Completer<ArchiveQuery<List<ArchiveFile>>>();
    final service = _ScanService(nestedGate: gate);
    final state = _state(other.path, sync.path, service);

    final stale = state.scanAllSyncFiles();
    await _until(() => state.files.any((file) => file.name == 'root'));
    await state.scanRealDirectory(other.path);
    expect(state.files.single.name, 'other.txt');

    gate.complete(ArchiveQuery.ok([
      _file(nested, 'child.txt'),
    ]));
    await stale;

    expect(state.fileSpaceScope.name, 'local');
    expect(state.files.single.name, 'other.txt');
    expect(state.files.any((file) => file.name == 'nested/child'), isFalse);
  });
  test('用户可以取消扫描且迟到批次不会发布', () async {
    final root = Directory.systemTemp.createTempSync('a7-scan-user-cancel-');
    addTearDown(() => root.deleteSync(recursive: true));
    final sync = Directory('${root.path}/sync')..createSync();
    final nested = Directory('${sync.path}/nested')..createSync();
    File('${sync.path}/root.txt').writeAsStringSync('root');
    final gate = Completer<ArchiveQuery<List<ArchiveFile>>>();
    final state = _state(sync.path, sync.path, _ScanService(nestedGate: gate));

    final scan = state.scanAllSyncFiles();
    await _until(() => state.files.any((file) => file.name == 'root'));
    state.cancelBrowseScan();
    expect(state.syncBrowseLoading, isFalse);
    expect(state.scanError, contains('已取消'));

    gate.complete(ArchiveQuery.ok([_file(nested, 'child.txt')]));
    await scan;
    expect(state.files.any((file) => file.name == 'nested/child'), isFalse);
  });
}

AppState _state(
  String currentDir,
  String syncPath,
  ArchiveService service,
) {
  final prefs = PreferencesService.memory();
  prefs.setString(
    PreferencesService.kSyncCenter,
    jsonEncode({
      'mode': 'peerToPeer',
      'deviceName': '测试设备',
      'folders': [
        {'id': 'sync-1', 'name': '远程目录', 'localPath': syncPath},
      ],
    }),
  );
  final state = AppState(
    prefs: prefs,
    service: service,
    volumeLoader: () async => const [],
    archiveMountLoader: () => const [],
  );
  state.restoreFromPrefs();
  state.currentDir = currentDir;
  return state;
}

ArchiveFile _file(Directory dir, String name, {bool isDirectory = false}) =>
    ArchiveFile(
      name: name,
      ext: isDirectory ? '' : 'txt',
      size: isDirectory ? '—' : '5 B',
      packed: '—',
      ratio: 0,
      type: isDirectory ? '文件夹' : '文本',
      date: '',
      crc: '',
      kind: isDirectory ? 'directory' : 'code',
      path: dir.path,
      color: const Color(0xFF5B6CFF),
      fullPath: '${dir.path}/$name',
    );

Future<void> _until(bool Function() condition) async {
  for (var i = 0; i < 200; i++) {
    if (condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  fail('condition was not reached');
}

class _ScanService extends ArchiveService {
  _ScanService({required this.nestedGate});

  final Completer<ArchiveQuery<List<ArchiveFile>>> nestedGate;

  @override
  Future<ArchiveQuery<List<ArchiveFile>>> scanDirectoryChecked(
      String dir) async {
    final name = dir.split(Platform.pathSeparator).last;
    if (name == 'sync') {
      return ArchiveQuery.ok([
        _file(Directory(dir), 'root.txt'),
        _file(Directory(dir), 'nested', isDirectory: true),
      ]);
    }
    if (name == 'nested') return nestedGate.future;
    return ArchiveQuery.ok([
      _file(Directory(dir), 'other.txt'),
    ]);
  }
}
