import 'dart:convert';
import 'dart:io';

import 'package:archive7/core/files/archive_mount_service.dart';
import 'package:archive7/core/files/volume_service.dart';
import 'package:archive7/core/state/app_state.dart';
import 'package:archive7/core/state/file_view_model.dart';
import 'package:archive7/core/state/models.dart';
import 'package:archive7/core/state/preferences_service.dart';
import 'package:archive7/core/sync/sync_center_state.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  test('所有位置聚合本地、挂载与同步文件并保留真实路径', () async {
    final root = Directory.systemTemp.createTempSync('a7-file-space-');
    addTearDown(() => root.deleteSync(recursive: true));
    final local = Directory('${root.path}/local')..createSync();
    final mount = Directory('${root.path}/mount')..createSync();
    final archiveMount = Directory('${root.path}/archive-mount')..createSync();
    final sync = Directory('${root.path}/sync')..createSync();
    File('${local.path}/local.txt').writeAsStringSync('local');
    File('${mount.path}/disk.txt').writeAsStringSync('disk');
    File('${archiveMount.path}/inside.txt').writeAsStringSync('inside');
    final nested = Directory('${sync.path}/nested')..createSync();
    File('${nested.path}/remote.txt').writeAsStringSync('remote');

    final prefs = PreferencesService.memory();
    await prefs.setString(
      PreferencesService.kSyncCenter,
      jsonEncode({
        'mode': 'peerToPeer',
        'deviceName': '测试设备',
        'folders': [
          {'id': 'sync-1', 'name': '远程目录', 'localPath': sync.path},
        ],
      }),
    );
    final state = AppState(
      prefs: prefs,
      volumeLoader: () async => [
        VolumeInfo(
          device: '/dev/sdb1',
          mountPoint: mount.path,
          fsType: 'ext4',
          label: '数据盘',
          removable: true,
        ),
      ],
      archiveMountLoader: () => [
        ArchiveMount(
          archivePath: '${root.path}/demo.7z',
          mountPath: archiveMount.path,
          mode: 'workspace',
        ),
      ],
    );
    addTearDown(state.dispose);
    state.restoreFromPrefs();
    state.currentDir = local.path;

    await state.scanFileSpace(FileSpaceScope.all);

    expect(state.fileSpaceScope, FileSpaceScope.all);
    expect(state.isAggregateView, isTrue);
    expect(
        state.files.map((file) => file.name),
        containsAll([
          'local',
          '数据盘',
          'demo.7z',
          '远程目录',
        ]));
    expect(state.files.firstWhere((file) => file.name == 'local').sourceKind,
        FileSourceKind.local);
    expect(state.files.firstWhere((file) => file.name == '数据盘').sourceKind,
        FileSourceKind.mount);
    expect(state.files.firstWhere((file) => file.name == '远程目录').sourceKind,
        FileSourceKind.sync);
    expect(state.fileSpaceCount(FileSpaceScope.all), state.files.length);
    expect(state.fileSpaceCount(FileSpaceScope.local), 1);
    expect(state.fileSpaceCount(FileSpaceScope.mount), 2);
    expect(state.fileSpaceCount(FileSpaceScope.sync), 1);

    final allCount = state.fileSpaceCount(FileSpaceScope.all);
    await state.scanFileSpace(FileSpaceScope.sync);
    expect(state.files, hasLength(1));
    expect(state.files.single.name, '远程目录');
    expect(state.viewingAllSyncFiles, isFalse);
    expect(state.fileSpaceCount(FileSpaceScope.all), allCount);

    await state.scanAllSyncFiles();
    expect(state.viewingAllSyncFiles, isTrue);
    expect(state.files.map((file) => file.name),
        containsAll(['nested', 'nested/remote']));
    expect(state.fileSpaceCount(FileSpaceScope.sync), 2);
    expect(state.fileSpaceCount(FileSpaceScope.all), allCount);

    await state.scanFileSpace(FileSpaceScope.mount);
    expect(state.fileSpaceCount(FileSpaceScope.all), allCount);

    final mounted = state.files.firstWhere((file) => file.name == '数据盘');
    await state.scanRealDirectory(mounted.fullPath);
    expect(state.fileSpaceScope, FileSpaceScope.local);
    expect(state.files.map((file) => file.name), contains('disk'));
  });

  test('最近与收藏提供虚拟文件列表并随操作更新', () async {
    final state = AppState(
      prefs: PreferencesService.memory(),
      volumeLoader: () async => const [],
      archiveMountLoader: () => const [],
    );
    addTearDown(state.dispose);
    state.restoreFromPrefs();
    state.pushRecentFile('/tmp/recent-a.txt');
    state.pushRecentFile('/tmp/recent-b.pdf');

    await state.scanFileSpace(FileSpaceScope.recent);
    expect(state.fileSpaceScope, FileSpaceScope.recent);
    expect(state.files.map((file) => file.fullName),
        ['recent-b.pdf', 'recent-a.txt']);

    state.toggleFavorite('/tmp/favorite.txt');
    await state.scanFileSpace(FileSpaceScope.favorites);
    expect(state.fileSpaceScope, FileSpaceScope.favorites);
    expect(state.files.single.fullName, 'favorite.txt');

    state.toggleFavorite('/tmp/favorite.txt');
    expect(state.files, isEmpty);
  });

  test('用户目录包含 XDG 常用位置', () {
    final state = AppState(
      prefs: PreferencesService.memory(),
      volumeLoader: () async => const [],
      archiveMountLoader: () => const [],
    );
    addTearDown(state.dispose);

    expect(state.userDirectories.keys,
        containsAll(['文档', '音乐', '图片', '视频', '下载']));
    expect(state.userDirectories.values, everyElement(p.isAbsolute));
  });

  test('智能筛选只匹配真实大小、归档类型和同步目录', () {
    ArchiveFile file(String path, int size, {String kind = 'file'}) =>
        ArchiveFile(
          name: path.split('/').last,
          ext: '',
          size: '$size',
          packed: '$size',
          ratio: 0,
          type: kind,
          date: '',
          crc: '',
          kind: kind,
          path: path,
          color: const Color(0xFF5B6CFF),
          sizeBytes: size,
          fullPath: path,
        );
    final folders = [
      const SyncFolder(
        id: 'sync',
        name: '同步',
        localPath: '/home/test/Sync',
        remotePath: '/Sync',
      )
    ];
    final large = file('/home/test/large.bin', 200 * 1024 * 1024);
    final small = file('/home/test/small.bin', 1024);
    final archive = file('/home/test/a.7z', 1024, kind: 'archive');
    final synced = file('/home/test/Sync/nested/a.txt', 1024);

    expect(
        matchesFileSmartFilter(large, FileSmartFilter.large, folders), isTrue);
    expect(
        matchesFileSmartFilter(small, FileSmartFilter.large, folders), isFalse);
    expect(matchesFileSmartFilter(archive, FileSmartFilter.archives, folders),
        isTrue);
    expect(matchesFileSmartFilter(synced, FileSmartFilter.syncFolders, folders),
        isTrue);
    expect(matchesFileSmartFilter(small, FileSmartFilter.syncFolders, folders),
        isFalse);
  });

  test('挂载范围只展示可进入的挂载点', () async {
    final root = Directory.systemTemp.createTempSync('a7-mount-space-');
    addTearDown(() => root.deleteSync(recursive: true));
    final mount = Directory('${root.path}/mounted')..createSync();
    final state = AppState(
      prefs: PreferencesService.memory(),
      volumeLoader: () async => [
        VolumeInfo(
          device: '/dev/sdc1',
          mountPoint: mount.path,
          fsType: 'vfat',
          label: 'U 盘',
          removable: true,
        ),
        const VolumeInfo(device: '/dev/root', mountPoint: '/', fsType: 'ext4'),
      ],
      archiveMountLoader: () => const [],
    );
    addTearDown(state.dispose);

    await state.scanFileSpace(FileSpaceScope.mount);

    expect(state.files, hasLength(1));
    expect(state.files.single.name, 'U 盘');
    expect(state.files.single.sourceKind, FileSourceKind.mount);
    expect(p.normalize(state.files.single.fullPath), p.normalize(mount.path));

    await state.refreshMountLocations();
    expect(state.mountLocations, hasLength(1));
    expect(p.normalize(state.mountLocations.single.fullPath),
        p.normalize(mount.path));
  });
}
