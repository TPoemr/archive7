// 依赖真实文件系统能力（ACL / xattr / FUSE / 特权 / 时间戳设置）。
// 受限容器与部分 CI runner 不支持这些能力，因此单独打标，
// 由 dart_test.yaml 与 CI 分开运行，不阻断主门禁。
@TestOn('linux')
@Tags(['environment'])
library;

import 'dart:io';

import 'package:archive7/core/files/archive_mount_service.dart';
import 'package:archive7/core/files/archive_version_diff_service.dart';
import 'package:archive7/core/files/archive_version_service.dart';
import 'package:archive7/core/state/app_paths.dart';
import 'package:archive7/core/state/app_state.dart';
import 'package:archive7/core/state/preferences_service.dart';
import 'package:archive7/engine/archive_engine.dart';
import 'package:archive7/engine/archive_service.dart';
import 'package:archive7/engine/process_archive_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'support/env_capabilities.dart';

void main() {
  final service = ArchiveService();

  Future<Directory> sandbox(String prefix) async {
    final tmp = await Directory.systemTemp.createTemp(prefix);
    final prev = AppPaths.overrideDataDir;
    AppPaths.overrideDataDir = tmp.path;
    addTearDown(() async {
      for (final m in ArchiveMountService.mounted.toList()) {
        try {
          await ArchiveMountService.unmount(m.archivePath);
        } catch (_) {}
      }
      AppPaths.overrideDataDir = prev;
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });
    return tmp;
  }

  Future<String> makeArchive(Directory tmp, String name, String format) async {
    final src = Directory('${tmp.path}/src-$name')..createSync();
    File('${src.path}/a.txt').writeAsStringSync('original-$name');
    final arc = '${tmp.path}/$name.$format';
    final r = await service.compress(
      inputs: [src.path],
      outputPath: arc,
      format: format,
      level: 1,
    );
    expect(r.success, isTrue, reason: r.message);
    return arc;
  }

  test('7z 工作区：修改防抖写回 + 写回前备份 + 卸载清理', () async {
    final tmp = await sandbox('a7_ws7z_');
    final arc = await makeArchive(tmp, 'w', '7z');
    final mount = await ArchiveMountService.mount(arc);
    expect(mount.mode, 'workspace');
    final wsFile = File('${mount.mountPath}/src-w/a.txt');
    expect(await wsFile.exists(), isTrue);
    wsFile.writeAsStringSync('modified-live');
    await ArchiveMountService.flush(arc);
    final entries = await service.listInside(arc);
    expect(entries.any((e) => e.path.endsWith('a.txt')), isTrue);
    final bytes = await service.readInside(arc, 'src-w/a.txt');
    expect(String.fromCharCodes(bytes), 'modified-live');
    final versions = await ArchiveVersionService.list(arc);
    expect(versions, isNotEmpty);
    expect(versions.first.central, isTrue);
    await ArchiveMountService.unmount(arc);
    expect(Directory(mount.mountPath).existsSync(), isFalse);
    expect(ArchiveMountService.mountOf(arc), isNull);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('tar.gz 与 wim 工作区写回往返', () async {
    for (final fmt in ['tar.gz', 'wim']) {
      final tmp = await sandbox('a7_ws_${fmt.replaceAll('.', '_')}_');
      final arc = await makeArchive(tmp, 't', fmt);
      final mount = await ArchiveMountService.mount(arc);
      expect(mount.mode, 'workspace');
      final f = File('${mount.mountPath}/src-t/a.txt');
      expect(await f.exists(), isTrue, reason: fmt);
      f.writeAsStringSync('live-$fmt');
      await ArchiveMountService.flush(arc);
      final bytes = await service.readInside(arc, 'src-t/a.txt');
      expect(String.fromCharCodes(bytes), 'live-$fmt', reason: fmt);
      await ArchiveMountService.unmount(arc);
    }
  },
      skip: Cap.reasonIfNoFuse ?? Cap.reasonIfNoMtime,
      timeout: const Timeout(Duration(minutes: 3)));

  test('卸载工作区会先写回，未显式 flush 也不丢修改', () async {
    final tmp = await sandbox('a7_ws_unmount_flush_');
    final arc = await makeArchive(tmp, 'unmount', '7z');
    final mount = await ArchiveMountService.mount(arc);
    final file = File('${mount.mountPath}/src-unmount/a.txt');
    file.writeAsStringSync('written-on-unmount');
    await ArchiveMountService.unmount(arc);
    expect(Directory(mount.mountPath).existsSync(), isFalse);
    final bytes = await service.readInside(arc, 'src-unmount/a.txt');
    expect(String.fromCharCodes(bytes), 'written-on-unmount');
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('卸载写回失败时保留工作区，不能删除未保存修改', () async {
    if (!Platform.isLinux) return;
    final tmp = await sandbox('a7_ws_unmount_fail_');
    final archiveDir = Directory('${tmp.path}/locked')..createSync();
    final src = Directory('${archiveDir.path}/src')..createSync();
    File('${src.path}/a.txt').writeAsStringSync('original');
    final arc = '${archiveDir.path}/locked.7z';
    final created = await service.compress(
      inputs: [src.path],
      outputPath: arc,
      format: '7z',
      level: 1,
    );
    expect(created.success, isTrue, reason: created.message);
    final mount = await ArchiveMountService.mount(arc);
    File('${mount.mountPath}/src/a.txt').writeAsStringSync('unsaved');

    await Process.run('chmod', ['500', archiveDir.path]);
    addTearDown(() async {
      await Process.run('chmod', ['700', archiveDir.path]);
    });
    await expectLater(
      ArchiveMountService.unmount(arc),
      throwsA(isA<StateError>()),
    );
    expect(ArchiveMountService.mountOf(arc), isNotNull);
    expect(Directory(mount.mountPath).existsSync(), isTrue);
    expect(
      File('${mount.mountPath}/src/a.txt').readAsStringSync(),
      'unsaved',
    );

    await Process.run('chmod', ['700', archiveDir.path]);
    await ArchiveMountService.unmount(arc);
  },
      skip: Cap.reasonIfNoFuse ?? Cap.reasonIfRootPrivileged,
      timeout: const Timeout(Duration(minutes: 2)));

  test('版本仓库：保留策略 prune + legacy 合并 + 单条删除', () async {
    final tmp = await sandbox('a7_repo_');
    final arc = await makeArchive(tmp, 'r', '7z');
    for (var i = 0; i < 7; i++) {
      await ArchiveVersionService.backup(arc, note: 'v$i');
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    // legacy 散落备份也应被 list 合并
    final legacy = '$arc.a7backup-123';
    await File(arc).copy(legacy);
    var list = await ArchiveVersionService.list(arc);
    expect(list.length, 8);
    expect(list.any((v) => !v.central), isTrue);

    final st = AppState(prefs: PreferencesService.memory());
    addTearDown(st.dispose);
    st.setVersionKeepLast(3);
    st.setVersionMaxAgeDays(365);
    st.setVersionMaxTotalMb(65536);
    final dropped = await st.pruneVersions();
    expect(dropped, 4);
    list = await ArchiveVersionService.list(arc);
    expect(list.where((v) => v.central).length, 3);
    expect(list.any((v) => !v.central), isTrue, reason: '自动 prune 不碰旧散落备份');

    final stats = await ArchiveVersionService.stats();
    expect(stats[arc]!.count, 3);
    await ArchiveVersionService.deleteVersion(
        list.firstWhere((v) => v.central).path);
    expect((await ArchiveVersionService.stats())[arc]!.count, 2);
    await ArchiveVersionService.deleteVersion(legacy);
    expect((await ArchiveVersionService.list(arc)).any((v) => !v.central),
        isFalse);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('版本策略 override 跨会话恢复与钳制', () async {
    final tmp = await sandbox('a7_ver_pref_');
    final st = AppState(prefs: PreferencesService.open());
    addTearDown(st.dispose);
    st.setVersionKeepLast(10);
    st.setVersionMaxAgeDays(60);
    st.setVersionMaxTotalMb(4096);
    await Future<void>.delayed(const Duration(milliseconds: 180));
    final r = AppState(prefs: PreferencesService.open());
    addTearDown(r.dispose);
    r.restoreFromPrefs();
    expect(r.versionKeepLast, 10);
    expect(r.versionMaxAgeDays, 60);
    expect(r.versionMaxTotalMb, 4096);
    r.setVersionKeepLast(999);
    expect(r.versionKeepLast, 50);
    expect(tmp.existsSync(), isTrue);
  });

  test('版本链记录操作与父节点，并提供条目级差异', () async {
    final tmp = await sandbox('a7_version_diff_');
    final source = Directory('${tmp.path}/src')..createSync();
    File('${source.path}/a.txt').writeAsStringSync('alpha');
    final archive = '${tmp.path}/versioned.7z';
    final created = await ArchiveService().compress(
      inputs: [source.path],
      outputPath: archive,
      format: '7z',
      level: 1,
    );
    expect(created.success, isTrue, reason: created.message);

    final baseline = await ArchiveVersionService.backup(
      archive,
      note: 'baseline',
      operation: 'baseline',
      groupId: 'tx-baseline',
    );
    final extra = File('${tmp.path}/b.txt')..writeAsStringSync('beta');
    final edited = await ProcessArchiveEngine().editArchive(
      ArchiveEditRequest(
        archivePath: archive,
        outputPath: '',
        addPaths: [extra.path],
        updateOriginal: true,
      ),
    );
    expect(edited.success, isTrue, reason: edited.message);

    final versions = await ArchiveVersionService.list(archive);
    final baselineVersion =
        versions.firstWhere((version) => version.path == baseline);
    final editVersion =
        versions.firstWhere((version) => version.operation == 'edit');
    expect(baselineVersion.groupId, 'tx-baseline');
    expect(editVersion.parentPath, baseline);
    expect(editVersion.groupId, isNotEmpty);

    final diff = await ArchiveVersionDiffService.compare(
      currentPath: archive,
      previousPath: baseline,
    );
    expect(diff.addedCount, greaterThanOrEqualTo(1));
    expect(diff.changes.any((change) => change.path.contains('b.txt')), isTrue);
  }, timeout: const Timeout(Duration(minutes: 2)));
}
