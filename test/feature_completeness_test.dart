// 依赖真实文件系统能力（ACL / xattr / FUSE / 特权 / 时间戳设置）。
// 受限容器与部分 CI runner 不支持这些能力，因此单独打标，
// 由 dart_test.yaml 与 CI 分开运行，不阻断主门禁。
@Tags(['environment'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive7/core/files/file_operations.dart';
import 'package:archive7/core/files/file_compare_service.dart';
import 'package:archive7/core/files/file_undo_history.dart';
import 'package:archive7/core/files/file_permission_service.dart';
import 'package:archive7/core/files/volume_service.dart';
import 'package:archive7/core/files/archive_version_service.dart';
import 'package:archive7/core/files/archive_mount_service.dart';
import 'package:archive7/core/recovery/password_recovery.dart';
import 'package:archive7/core/search/archive_content_search.dart';
import 'package:archive7/core/search/archive_search_query.dart';
import 'package:archive7/core/search/archive_text_index.dart';
import 'package:archive7/core/search/bundled_tool_resolver.dart';
import 'package:archive7/core/security/archive_security.dart';
import 'package:archive7/core/state/app_state.dart';
import 'package:archive7/core/state/app_paths.dart';
import 'package:archive7/core/state/models.dart';
import 'package:archive7/core/state/preferences_service.dart';
import 'package:archive7/core/trash/trash_service.dart';
import 'package:archive7/engine/archive_engine.dart';
import 'package:archive7/engine/archive_service.dart';
import 'package:archive7/engine/archive_format_capabilities.dart';
import 'package:archive7/engine/process_archive_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'support/env_capabilities.dart';

void main() {
  // 外部工具能力检测：可选工具链缺失时让依赖用例显式跳过，而非误报为功能失败。
  // 这样在无 LibreOffice / OCR 工具的环境（CI、精简镜像）也能稳定全绿。
  Future<bool> hasExecutable(String name) async {
    try {
      final r = await Process.run(
        Platform.isWindows ? 'where' : 'which',
        [name],
      );
      return r.exitCode == 0;
    } catch (_) {
      return false;
    }
  }

  group('密码恢复真实候选流程', () {
    final engine = ProcessArchiveEngine();
    late Directory tmp;
    late File archive;
    late _RecoveryFakeService service;

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('a7_recovery_test_');
      archive = File('${tmp.path}/secret.7z')..writeAsStringSync('fake');
      service = _RecoveryFakeService();
    });

    tearDown(() async {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });

    test('字典攻击命中正确密码', () async {
      final dict = File('${tmp.path}/dict.txt')
        ..writeAsStringSync('wrong\nsecret\nother\n');
      final c = PasswordRecoveryController(
        service: service,
        archivePath: archive.path,
      );
      await c.start(
        mode: PasswordRecoveryMode.dictionary,
        dictionaryPath: dict.path,
      );
      expect(c.state, PasswordRecoveryState.found);
      expect(c.foundPassword, 'secret');
      expect(c.attempts, 2);
    });

    test('暴力破解与掩码均使用真实生成候选', () async {
      final brute = PasswordRecoveryController(
        service: service,
        archivePath: archive.path,
      );
      await brute.start(
        mode: PasswordRecoveryMode.bruteForce,
        minLength: 1,
        maxLength: 3,
        charset: 'abc',
      );
      expect(brute.state, PasswordRecoveryState.found);
      expect(brute.foundPassword, 'a');

      final mask = PasswordRecoveryController(
        service: service,
        archivePath: archive.path,
      );
      await mask.start(
        mode: PasswordRecoveryMode.mask,
        mask: '?d?da',
      );
      expect(mask.state, PasswordRecoveryState.found);
      expect(mask.foundPassword, '00a');
    });

    test('暂停会阻止下一次尝试，继续后恢复', () async {
      service.gateFirstAttempt = Completer<void>();
      final c = PasswordRecoveryController(
        service: service,
        archivePath: archive.path,
      );
      final run = c.start(
        mode: PasswordRecoveryMode.bruteForce,
        minLength: 1,
        maxLength: 2,
        charset: 'ab',
      );
      await service.firstAttemptStarted.future;
      await c.pause();
      expect(c.state, PasswordRecoveryState.paused);
      expect(service.pauseCalls, 1);

      await c.resume();
      expect(service.resumeCalls, 1);
      service.gateFirstAttempt!.complete();
      await run.timeout(const Duration(seconds: 2));
      expect(c.state, PasswordRecoveryState.found);
    });

    test('取消会终止当前尝试并进入 cancelled', () async {
      service.gateFirstAttempt = Completer<void>();
      final c = PasswordRecoveryController(
        service: service,
        archivePath: archive.path,
      );
      final run = c.start(
        mode: PasswordRecoveryMode.bruteForce,
        minLength: 1,
        maxLength: 2,
        charset: 'ab',
      );
      await service.firstAttemptStarted.future;
      await c.cancel();
      service.gateFirstAttempt!.complete();
      await run.timeout(const Duration(seconds: 2));
      expect(c.state, PasswordRecoveryState.cancelled);
      expect(service.cancelCalls, 1);
    });

    test('对真实加密归档执行字典恢复并命中', () async {
      if (!await engine.isAvailable()) return;
      final source = File('${tmp.path}/payload.txt')
        ..writeAsStringSync('encrypted payload');
      final encrypted = '${tmp.path}/encrypted.7z';
      final created = await engine.create(
        inputs: [source.path],
        outputPath: encrypted,
        format: '7z',
        password: 'a7pw',
        encryptContent: true,
        encryptNames: true,
      );
      expect(created.success, isTrue, reason: created.message);
      final dict = File('${tmp.path}/real-dict.txt')
        ..writeAsStringSync('bad\nnope\na7pw\n');
      final c = PasswordRecoveryController(
        service: ArchiveService(engine: engine),
        archivePath: encrypted,
      );
      await c.start(
        mode: PasswordRecoveryMode.dictionary,
        dictionaryPath: dict.path,
      );
      expect(c.state, PasswordRecoveryState.found);
      expect(c.foundPassword, 'a7pw');
      expect(c.attempts, 3);
    });
  });

  group('应用内文件管理', () {
    late Directory tmp;

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('a7_files_test_');
      TrashService.rootOverride = '${tmp.path}/Trash';
    });

    tearDown(() async {
      TrashService.rootOverride = null;
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });

    test('新建、重命名、复制、移动与永久删除均操作真实文件', () async {
      final a = Directory('${tmp.path}/a')..createSync();
      final b = Directory('${tmp.path}/b')..createSync();
      await FileOperations.createDirectory(a.path, 'new-folder');
      expect(Directory('${a.path}/new-folder').existsSync(), isTrue);

      final file = File('${a.path}/old.txt')..writeAsStringSync('payload');
      final renamed = await FileOperations.rename(file.path, 'new.txt');
      expect(File(renamed).readAsStringSync(), 'payload');
      expect(file.existsSync(), isFalse);

      await FileOperations.copy(renamed, b.path);
      expect(File('${b.path}/new.txt').readAsStringSync(), 'payload');
      expect(File(renamed).existsSync(), isTrue);

      final c = Directory('${tmp.path}/c')..createSync();
      await FileOperations.move('${b.path}/new.txt', c.path);
      expect(File('${c.path}/new.txt').existsSync(), isTrue);
      expect(File('${b.path}/new.txt').existsSync(), isFalse);

      await FileOperations.deletePermanently('${c.path}/new.txt');
      expect(File('${c.path}/new.txt').existsSync(), isFalse);
    }, skip: Cap.reasonIfRootPrivileged);

    test('同名目标不静默覆盖，目录复制保持内容', () async {
      final source = Directory('${tmp.path}/src/nested')
        ..createSync(recursive: true);
      File('${source.path}/x.txt').writeAsStringSync('x');
      final dest = Directory('${tmp.path}/dest')..createSync();
      await FileOperations.copy(
        Directory('${tmp.path}/src').path,
        dest.path,
      );
      expect(File('${dest.path}/src/nested/x.txt').readAsStringSync(), 'x');

      final clash = File('${dest.path}/clash.txt')..writeAsStringSync('keep');
      final incoming = File('${tmp.path}/incoming/clash.txt');
      await incoming.parent.create(recursive: true);
      await incoming.writeAsString('new');
      await expectLater(
        FileOperations.copy(incoming.path, dest.path),
        throwsA(isA<FileSystemException>()),
      );
      expect(clash.readAsStringSync(), 'keep');

      await expectLater(
        FileOperations.copy(
          Directory('${tmp.path}/src').path,
          source.path,
        ),
        throwsA(isA<FileSystemException>()),
      );
    }, skip: Cap.reasonIfRootPrivileged ?? Cap.reasonIfNoMtime);

    test('同名冲突支持跳过、保留两者和明确覆盖', () async {
      final source = Directory('${tmp.path}/source')..createSync();
      final destination = Directory('${tmp.path}/destination')..createSync();
      File('${source.path}/same.txt').writeAsStringSync('new');
      File('${destination.path}/same.txt').writeAsStringSync('old');

      await FileOperations.copy(
        '${source.path}/same.txt',
        destination.path,
        conflictPolicy: FileConflictPolicy.skip,
      );
      expect(
        File('${destination.path}/same.txt').readAsStringSync(),
        'old',
      );

      await FileOperations.copy(
        '${source.path}/same.txt',
        destination.path,
        conflictPolicy: FileConflictPolicy.keepBoth,
      );
      expect(File('${destination.path}/same (1).txt').existsSync(), isTrue);

      await FileOperations.copy(
        '${source.path}/same.txt',
        destination.path,
        conflictPolicy: FileConflictPolicy.overwrite,
      );
      expect(
        File('${destination.path}/same.txt').readAsStringSync(),
        'new',
      );
    }, skip: Cap.reasonIfRootPrivileged);

    test('目录合并保留符号链接、ACL、xattr、硬链接和权限', () async {
      if (!Platform.isLinux) return;
      final source = Directory('${tmp.path}/source/tree')
        ..createSync(recursive: true);
      final destinationRoot = Directory('${tmp.path}/dest')..createSync();
      final destination = Directory('${destinationRoot.path}/tree')
        ..createSync();
      File('${destination.path}/existing.txt').writeAsStringSync('keep');
      final file = File('${source.path}/script.sh')
        ..writeAsStringSync('#!/bin/sh\necho ok\n');
      await Process.run('chmod', ['750', file.path]);
      await Process.run(
        'setfattr',
        ['-n', 'user.a7_meta', '-v', 'preserved', file.path],
      );
      await Process.run(
        'setfacl',
        ['-m', 'u:nobody:r', file.path],
      );
      await Link('${source.path}/script-link').create('script.sh');
      await Process.run(
        'ln',
        [file.path, '${source.path}/script-hardlink'],
      );

      await FileOperations.copy(
        source.path,
        destinationRoot.path,
        conflictPolicy: FileConflictPolicy.merge,
      );
      final merged = destination;
      expect(File('${merged.path}/existing.txt').readAsStringSync(), 'keep');
      expect(File('${merged.path}/script.sh').existsSync(), isTrue);
      expect(Link('${merged.path}/script-link').targetSync(), 'script.sh');
      final attr = await Process.run(
        'getfattr',
        ['--only-values', '-n', 'user.a7_meta', '${merged.path}/script.sh'],
      );
      expect(attr.exitCode, 0);
      expect('${attr.stdout}'.trim(), 'preserved');
      final acl = await Process.run(
        'getfacl',
        ['-cp', '${merged.path}/script.sh'],
      );
      expect('${acl.stdout}', contains('user:nobody:r--'));
      final originalStat = await file.stat();
      final copiedStat = await File('${merged.path}/script.sh').stat();
      expect(copiedStat.mode & 0xfff, originalStat.mode & 0xfff);
      final owner = await Process.run(
        'stat',
        ['-c', '%u:%g', file.path, '${merged.path}/script.sh'],
      );
      final owners = '${owner.stdout}'.trim().split('\n');
      expect(owners[0], owners[1]);
      final inode1 = await File('${merged.path}/script.sh').stat();
      final inode2 = await File('${merged.path}/script-hardlink').stat();
      expect(inode1.mode, inode2.mode);
      final links = await Process.run(
        'stat',
        [
          '-c',
          '%i',
          '${merged.path}/script.sh',
          '${merged.path}/script-hardlink'
        ],
      );
      final inodes = '${links.stdout}'.trim().split('\n');
      expect(inodes[0], inodes[1]);
    }, skip: Cap.reasonIfNoAcl ?? Cap.reasonIfNoMtime);

    test('批量重命名支持交换名称和序号模式', () async {
      final a = File('${tmp.path}/a.txt')..writeAsStringSync('A');
      final b = File('${tmp.path}/b.txt')..writeAsStringSync('B');
      await FileOperations.batchRename(
        [a.path, b.path],
        (source) => source.endsWith('/a.txt')
            ? '${tmp.path}/b.txt'
            : '${tmp.path}/a.txt',
      );
      expect(File('${tmp.path}/a.txt').readAsStringSync(), 'B');
      expect(File('${tmp.path}/b.txt').readAsStringSync(), 'A');

      const config = BatchRenameConfig(
        prefix: 'item-',
        sequential: true,
        start: 5,
        padding: 4,
      );
      expect(config.targetFor('${tmp.path}/a.txt', 0), 'item-0005.txt');
    });

    test('撤销历史恢复重命名与永久删除', () async {
      final history = FileUndoHistory();
      final file = File('${tmp.path}/undo.txt')..writeAsStringSync('data');
      final renamed = await FileOperations.rename(file.path, 'renamed.txt');
      history.record(FileUndoEntry(
        label: 'rename',
        undo: () => FileOperations.rename(renamed, 'undo.txt'),
        redo: () => FileOperations.rename(file.path, 'renamed.txt'),
      ));
      await history.undo();
      expect(File(file.path).readAsStringSync(), 'data');
      await history.redo();
      expect(File(renamed).existsSync(), isTrue);

      final deleteFile = File('${tmp.path}/delete.txt')
        ..writeAsStringSync('restore me');
      final snapshot = await FileSnapshotSet.capture([deleteFile.path]);
      await FileOperations.deletePermanently(deleteFile.path);
      history.record(FileUndoEntry(
        label: 'delete',
        undo: snapshot.restore,
        redo: () => FileOperations.deletePermanently(deleteFile.path),
        dispose: snapshot.dispose,
      ));
      await history.undo();
      expect(File(deleteFile.path).readAsStringSync(), 'restore me');
      await history.clear();
    }, skip: Cap.reasonIfRootPrivileged ?? Cap.reasonIfNoMtime);

    test('永久删除撤销快照跨应用重启保留', () async {
      final dataRoot = Directory('${tmp.path}/app-data')..createSync();
      AppPaths.overrideDataDir = dataRoot.path;
      addTearDown(() => AppPaths.overrideDataDir = null);
      final file = File('${tmp.path}/persistent-delete.txt')
        ..writeAsStringSync('survive restart');
      final before = await FileSnapshotSet.capture([file.path]);
      await FileOperations.deletePermanently(file.path);

      final first = FileUndoHistory(persist: true);
      await first.recordSnapshots(
        label: '永久删除',
        before: before,
        affectedPaths: [file.path],
      );
      first.dispose();

      final reopened = FileUndoHistory(persist: true);
      await reopened.loadPersistent();
      expect(reopened.canUndo, isTrue);
      await reopened.undo();
      expect(File(file.path).readAsStringSync(), 'survive restart');
      await reopened.clear();
    }, skip: Cap.reasonIfRootPrivileged ?? Cap.reasonIfNoMtime);

    test('收藏和标签持久化并可被新实例恢复', () {
      final prefs = PreferencesService.memory();
      final first = AppState(prefs: prefs);
      first.toggleFavorite('/tmp/important.7z');
      first.setTags('/tmp/important.7z', ['重要', '项目A']);
      first.setTagColor('重要', 0xFFFB7185);
      first.saveFileSearch(const SavedFileSearch(
        name: '重要归档',
        query: '重要',
        favoritesOnly: true,
      ));
      final second = AppState(prefs: prefs)..restoreFromPrefs();
      addTearDown(first.dispose);
      addTearDown(second.dispose);
      expect(second.isFavorite('/tmp/important.7z'), isTrue);
      expect(
        second.tagsFor('/tmp/important.7z'),
        containsAll(['重要', '项目A']),
      );
      expect(second.tagColor('重要'), 0xFFFB7185);
      expect(second.savedFileSearches.single.name, '重要归档');
      expect(second.savedFileSearches.single.favoritesOnly, isTrue);
    });

    test('文件比较显示文本差异和目录差异', () async {
      final left = File('${tmp.path}/left.txt')..writeAsStringSync('a\nb\n');
      final right = File('${tmp.path}/right.txt')..writeAsStringSync('a\nc\n');
      final fileReport =
          await const FileCompareService().compare(left.path, right.path);
      expect(fileReport.identical, isFalse);
      if (Platform.isLinux) {
        expect(fileReport.unifiedDiff, contains('-b'));
        expect(fileReport.unifiedDiff, contains('+c'));
      }

      final leftDir = Directory('${tmp.path}/left-dir')..createSync();
      final rightDir = Directory('${tmp.path}/right-dir')..createSync();
      File('${leftDir.path}/only-left.txt').writeAsStringSync('x');
      File('${leftDir.path}/same.txt').writeAsStringSync('old');
      File('${rightDir.path}/same.txt').writeAsStringSync('new');
      final directoryReport =
          await const FileCompareService().compare(leftDir.path, rightDir.path);
      expect(directoryReport.entries.any((e) => e.status == '仅左侧'), isTrue);
      expect(
        directoryReport.entries.any((e) => e.status == '内容不同'),
        isTrue,
      );

      final leftBin = File('${tmp.path}/left.bin')
        ..writeAsBytesSync([0, 1, 2, 255]);
      final rightBin = File('${tmp.path}/right.bin')
        ..writeAsBytesSync([0, 1, 9, 255]);
      final binary =
          await const FileCompareService().compare(leftBin.path, rightBin.path);
      expect(binary.binaryDiff, hasLength(1));
      expect(binary.binaryDiff.single.offset, 2);
      expect(binary.binaryDiff.single.left, 2);
      expect(binary.binaryDiff.single.right, 9);
    });

    test('权限编辑器可修改 mode、ACL 与 xattr', () async {
      if (!FilePermissionService.supported) return;
      final file = File('${tmp.path}/permissions.txt')
        ..writeAsStringSync('permissions');
      await Process.run('chmod', ['640', file.path]);
      await Process.run('setfacl', ['-m', 'u:nobody:r', file.path]);
      await Process.run(
        'setfattr',
        ['-n', 'user.permission_test', '-v', 'before', file.path],
      );
      final before = await FilePermissionService.inspect(file.path);
      expect(before.mode, '640');
      expect(before.xattrs['user.permission_test'], 'before');
      await FilePermissionService.apply(
        paths: [file.path],
        mode: '600',
        owner: before.owner,
        group: before.group,
        acl: 'user::rw-\nuser:nobody:rw-\ngroup::---\nmask::rw-\nother::---\n',
        xattrs: {'user.permission_test': 'after'},
      );
      final after = await FilePermissionService.inspect(file.path);
      // POSIX ACL 的 mask 会反映到传统 group mode 位。
      expect(after.mode, '660');
      expect(after.xattrs['user.permission_test'], 'after');
      expect(after.acl, contains('user:nobody:rw-'));
    }, skip: Cap.reasonIfNoAcl);

    test('挂载设备管理器读取真实块设备与挂载点', () async {
      if (!VolumeService.supported) return;
      final volumes = await VolumeService.list();
      expect(volumes, isNotEmpty);
      expect(volumes.any((volume) => volume.mounted), isTrue);
      expect(
          volumes.any((volume) => volume.device.startsWith('/dev/')), isTrue);
    });

    test('删除可选择真实回收站，文件可从元数据还原', () async {
      final f = File('${tmp.path}/trash-me.txt')..writeAsStringSync('restore');
      await FileOperations.moveToTrash(f.path);
      expect(f.existsSync(), isFalse);
      final items = await TrashService.list();
      expect(items, hasLength(1));
      final restored = await TrashService.restore(items.single.trashPath);
      expect(p.normalize(restored!), p.normalize(f.path));
      expect(File(restored).readAsStringSync(), 'restore');
    });
  });

  group('归档内容编辑与全文搜索', () {
    final engine = ProcessArchiveEngine();
    late Directory tmp;
    String? previousDataDir;

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('a7_edit_search_');
      previousDataDir = AppPaths.overrideDataDir;
      AppPaths.overrideDataDir = '${tmp.path}/app-data';
    });

    tearDown(() async {
      AppPaths.overrideDataDir = previousDataDir;
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });

    test('添加、删除、重命名/移动条目后生成可校验副本', () async {
      if (!await engine.isAvailable()) return;
      final source = Directory('${tmp.path}/source')..createSync();
      File('${source.path}/keep.txt').writeAsStringSync('keep');
      File('${source.path}/old.txt').writeAsStringSync('old');
      final archive = '${tmp.path}/base.7z';
      final created = await engine.create(
        inputs: [source.path],
        outputPath: archive,
        format: '7z',
      );
      expect(created.success, isTrue, reason: created.message);
      final added = File('${tmp.path}/added.txt')..writeAsStringSync('added');
      final output = '${tmp.path}/edited.7z';

      final result = await engine.editArchive(ArchiveEditRequest(
        archivePath: archive,
        outputPath: output,
        addPaths: [added.path],
        deleteEntries: ['source/old.txt'],
        renames: {'source/keep.txt': 'source/moved/keep.txt'},
      ));
      expect(result.success, isTrue, reason: result.message);
      expect((await engine.test(output)).success, isTrue);
      final entries = await engine.listInside(output);
      expect(entries.any((e) => e.path == 'source/moved/keep.txt'), isTrue);
      expect(entries.any((e) => e.path == 'source/old.txt'), isFalse);
      expect(entries.any((e) => e.path == 'added.txt'), isTrue);
    });

    test('更新原归档前创建备份，失败格式明确拒绝', () async {
      if (!await engine.isAvailable()) return;
      final source = File('${tmp.path}/only.txt')..writeAsStringSync('x');
      final archive = '${tmp.path}/update.zip';
      await engine.create(
        inputs: [source.path],
        outputPath: archive,
        format: 'zip',
      );
      final add = File('${tmp.path}/extra.txt')..writeAsStringSync('extra');
      final result = await engine.editArchive(ArchiveEditRequest(
        archivePath: archive,
        outputPath: '',
        addPaths: [add.path],
        updateOriginal: true,
      ));
      expect(result.success, isTrue, reason: result.message);
      final backups = await ArchiveVersionService.list(archive);
      expect(backups, hasLength(1));
      expect(backups.single.central, isTrue);
      expect(backups.single.note, contains('编辑自动备份'));
      expect((await engine.test(archive)).success, isTrue);

      final gz = File('${tmp.path}/single.gz')..writeAsBytesSync([1, 2, 3]);
      final rejected = await engine.editArchive(ArchiveEditRequest(
        archivePath: gz.path,
        outputPath: '${tmp.path}/single.edited.gz',
        deleteEntries: const ['payload'],
      ));
      expect(rejected.success, isFalse);
      expect(rejected.message, contains('单流'));
    });

    test('编辑加密文件名的 7z 时不会意外暴露目录结构', () async {
      if (!await engine.isAvailable()) return;
      final source = File('${tmp.path}/private.txt')
        ..writeAsStringSync('private');
      final archive = '${tmp.path}/private.7z';
      await engine.create(
        inputs: [source.path],
        outputPath: archive,
        format: '7z',
        password: 'secret',
        encryptContent: true,
        encryptNames: true,
      );
      final add = File('${tmp.path}/new.txt')..writeAsStringSync('new');
      final output = '${tmp.path}/private-edited.7z';
      final result = await engine.editArchive(ArchiveEditRequest(
        archivePath: archive,
        outputPath: output,
        addPaths: [add.path],
        password: 'secret',
      ));
      expect(result.success, isTrue, reason: result.message);
      await expectLater(engine.listInside(output), throwsA(anything));
      final protected = await engine.listInsideWithPassword(
        output,
        password: 'secret',
      );
      expect(protected.any((e) => e.name == 'new.txt'), isTrue);
    });

    test('原位编辑保留未修改条目时间与执行权限', () async {
      if (!await engine.isAvailable() || Platform.isWindows) return;
      final source = Directory('${tmp.path}/meta')..createSync();
      final script = File('${source.path}/run.sh')
        ..writeAsStringSync('#!/bin/sh\necho ok\n');
      await Process.run('chmod', ['755', script.path]);
      final oldTime = DateTime(2020, 1, 2, 3, 4, 5);
      await script.setLastModified(oldTime);
      final archive = '${tmp.path}/meta.7z';
      await engine.create(
        inputs: [source.path],
        outputPath: archive,
        format: '7z',
      );
      final add = File('${tmp.path}/added.txt')..writeAsStringSync('added');
      final output = '${tmp.path}/meta-edited.7z';
      final result = await engine.editArchive(ArchiveEditRequest(
        archivePath: archive,
        outputPath: output,
        addPaths: [add.path],
      ));
      expect(result.success, isTrue, reason: result.message);
      final extracted = '${tmp.path}/extracted';
      await engine.extract(
        archivePath: output,
        outputDir: extracted,
        createSubFolder: false,
      );
      final restored = File('$extracted/meta/run.sh');
      expect(await restored.exists(), isTrue);
      final stat = await restored.stat();
      expect(stat.mode & 0x49, isNot(0), reason: '执行权限应保留');
      expect(
        stat.modified.difference(oldTime).inSeconds.abs(),
        lessThanOrEqualTo(2),
        reason: '未修改条目时间戳应保留',
      );
    });

    test('ZIP 原位编辑保留归档注释', () async {
      if (!await engine.isAvailable()) return;
      final source = File('${tmp.path}/comment.txt')..writeAsStringSync('x');
      final archive = '${tmp.path}/comment.zip';
      await engine.create(
        inputs: [source.path],
        outputPath: archive,
        format: 'zip',
      );
      final python = Platform.isWindows ? 'python' : 'python3';
      final setComment = await Process.run(python, [
        '-c',
        'import sys,zipfile; z=zipfile.ZipFile(sys.argv[1],"a");'
            'z.comment=b"ARCHIVE7-COMMENT";z.close()',
        archive,
      ]);
      expect(setComment.exitCode, 0);
      final add = File('${tmp.path}/comment-add.txt')..writeAsStringSync('y');
      final output = '${tmp.path}/comment-edited.zip';
      final result = await engine.editArchive(ArchiveEditRequest(
        archivePath: archive,
        outputPath: output,
        addPaths: [add.path],
      ));
      expect(result.success, isTrue, reason: result.message);
      final comment = await Process.run(python, [
        '-c',
        'import sys,zipfile; print(zipfile.ZipFile(sys.argv[1]).comment.decode())',
        output,
      ]);
      expect('${comment.stdout}'.trim(), 'ARCHIVE7-COMMENT');
    });

    test('格式能力矩阵明确区分可编辑与只读格式', () {
      expect(ArchiveFormatCapabilities.forExtension('7z').canEdit, isTrue);
      expect(
        ArchiveFormatCapabilities.forExtension('7z').encryptNames,
        isTrue,
      );
      expect(
          ArchiveFormatCapabilities.forExtension('zip').encryptNames, isFalse);
      expect(ArchiveFormatCapabilities.forExtension('rar').canEdit, isTrue);
      expect(
        ArchiveFormatCapabilities.forExtension('rar')
            .withToolAvailability(false)
            .canEdit,
        isFalse,
      );
      expect(ArchiveFormatCapabilities.forExtension('zst').canEdit, isFalse);
      expect(
          ArchiveFormatCapabilities.forPath('/tmp/a.tar.gz').canEdit, isTrue);
      expect(ArchiveFormatCapabilities.forExtension('wim').canEdit, isTrue);
      expect(ArchiveFormatCapabilities.forExtension('cab').canEdit, isTrue);
      expect(ArchiveFormatCapabilities.forExtension('iso').canEdit, isTrue);
    });

    test('单流压缩支持替换负载并校验结果', () async {
      if (!await engine.isAvailable()) return;
      final first = File('${tmp.path}/first.txt')..writeAsStringSync('first');
      final second = File('${tmp.path}/second.txt')
        ..writeAsStringSync('second payload');
      final gzip = '${tmp.path}/payload.gz';
      await engine.create(
        inputs: [first.path],
        outputPath: gzip,
        format: 'gzip',
      );
      final output = '${tmp.path}/replaced.gz';
      final result = await engine.editArchive(ArchiveEditRequest(
        archivePath: gzip,
        outputPath: output,
        addPaths: [second.path],
      ));
      expect(result.success, isTrue, reason: result.message);
      expect((await engine.test(output)).success, isTrue);
      final extracted = '${tmp.path}/gzip-out';
      await engine.extract(
        archivePath: output,
        outputDir: extracted,
        createSubFolder: false,
      );
      final files = Directory(extracted).listSync().whereType<File>().toList();
      expect(files, hasLength(1));
      expect(files.single.readAsStringSync(), 'second payload');
    });

    test('TAR.GZ 编辑继续保留 ACL 与 xattr', () async {
      final bsdtar = BundledToolResolver.execute('bsdtar');
      if (bsdtar == null || !Platform.isLinux) return;
      final source = Directory('${tmp.path}/tar-src')..createSync();
      final file = File('${source.path}/meta.txt')..writeAsStringSync('meta');
      await Process.run(
        'setfattr',
        ['-n', 'user.tar_meta', '-v', 'yes', file.path],
      );
      await Process.run('setfacl', ['-m', 'u:nobody:r', file.path]);
      await Process.run('ln', [file.path, '${source.path}/meta-hardlink.txt']);
      final archive = '${tmp.path}/meta.tar.gz';
      final packed = await Process.run(
        bsdtar,
        [
          '--format=pax',
          '--acls',
          '--xattrs',
          '-czf',
          archive,
          '-C',
          source.path,
          '.',
        ],
      );
      expect(packed.exitCode, 0, reason: '${packed.stderr}');
      final add = File('${tmp.path}/added.txt')..writeAsStringSync('added');
      final output = '${tmp.path}/meta-edited.tar.gz';
      final result = await engine.editArchive(ArchiveEditRequest(
        archivePath: archive,
        outputPath: output,
        addPaths: [add.path],
      ));
      expect(result.success, isTrue, reason: result.message);
      final extracted = Directory('${tmp.path}/tar-out')..createSync();
      await Process.run(
        bsdtar,
        [
          '-xpf',
          output,
          '-C',
          extracted.path,
          '--acls',
          '--xattrs',
        ],
      );
      final attr = await Process.run(
        'getfattr',
        ['--only-values', '-n', 'user.tar_meta', '${extracted.path}/meta.txt'],
      );
      expect('${attr.stdout}'.trim(), 'yes');
      final acl = await Process.run(
        'getfacl',
        ['-cp', '${extracted.path}/meta.txt'],
      );
      expect('${acl.stdout}', contains('user:nobody:r--'));
      final inodes = await Process.run(
        'stat',
        [
          '-c',
          '%i',
          '${extracted.path}/meta.txt',
          '${extracted.path}/meta-hardlink.txt',
        ],
      );
      final pair = '${inodes.stdout}'.trim().split('\n');
      expect(pair[0], pair[1]);
    }, skip: Cap.reasonIfNoAcl ?? Cap.reasonIfNoMtime);

    test('WIM 可原位添加条目', () async {
      final tool = BundledToolResolver.execute('wimlib-imagex');
      if (tool == null) return;
      final source = Directory('${tmp.path}/wim-src')..createSync();
      File('${source.path}/a.txt').writeAsStringSync('a');
      final archive = '${tmp.path}/base.wim';
      final captured = await Process.run(
        tool,
        ['capture', source.path, archive, '--compress=LZX'],
        environment:
            BundledToolResolver.processEnvironment(tool: 'wimlib-imagex'),
      );
      expect(captured.exitCode, 0, reason: '${captured.stderr}');
      final add = File('${tmp.path}/wim-added.txt')..writeAsStringSync('wim');
      final output = '${tmp.path}/edited.wim';
      final result = await engine.editArchive(ArchiveEditRequest(
        archivePath: archive,
        outputPath: output,
        addPaths: [add.path],
      ));
      expect(result.success, isTrue, reason: result.message);
      final dir = await Process.run(
        tool,
        ['dir', output, '1'],
        environment:
            BundledToolResolver.processEnvironment(tool: 'wimlib-imagex'),
      );
      expect('${dir.stdout}', contains('wim-added.txt'));
    });

    test('多镜像 WIM 可选择目标镜像编辑', () async {
      final tool = BundledToolResolver.execute('wimlib-imagex');
      if (tool == null) return;
      final image1 = Directory('${tmp.path}/wim-image1')..createSync();
      final image2 = Directory('${tmp.path}/wim-image2')..createSync();
      File('${image1.path}/one.txt').writeAsStringSync('one');
      File('${image2.path}/two.txt').writeAsStringSync('two');
      final archive = '${tmp.path}/multi.wim';
      var result = await Process.run(
        tool,
        ['capture', image1.path, archive, '--compress=LZX'],
        environment:
            BundledToolResolver.processEnvironment(tool: 'wimlib-imagex'),
      );
      expect(result.exitCode, 0, reason: '${result.stderr}');
      result = await Process.run(
        tool,
        ['append', image2.path, archive, 'Image2', '--compress=LZX'],
        environment:
            BundledToolResolver.processEnvironment(tool: 'wimlib-imagex'),
      );
      expect(result.exitCode, 0, reason: '${result.stderr}');
      final add = File('${tmp.path}/image2-added.txt')
        ..writeAsStringSync('image2');
      final output = '${tmp.path}/multi-edited.wim';
      final edit = await engine.editArchive(ArchiveEditRequest(
        archivePath: archive,
        outputPath: output,
        addPaths: [add.path],
        imageIndex: 2,
      ));
      expect(edit.success, isTrue, reason: edit.message);
      final dir1 = await Process.run(
        tool,
        ['dir', output, '1'],
        environment:
            BundledToolResolver.processEnvironment(tool: 'wimlib-imagex'),
      );
      final dir2 = await Process.run(
        tool,
        ['dir', output, '2'],
        environment:
            BundledToolResolver.processEnvironment(tool: 'wimlib-imagex'),
      );
      expect('${dir1.stdout}', isNot(contains('image2-added.txt')));
      expect('${dir2.stdout}', contains('image2-added.txt'));
    });

    test('RAR 专用后端可编辑归档', () async {
      final rar = BundledToolResolver.execute('rar');
      if (rar == null) return;
      final source = Directory('${tmp.path}/rar-src')..createSync();
      File('${source.path}/a.txt').writeAsStringSync('a');
      final archive = '${tmp.path}/base.rar';
      final created = await Process.run(
        rar,
        ['a', '-idq', archive, 'a.txt'],
        workingDirectory: source.path,
      );
      expect(created.exitCode, 0, reason: '${created.stderr}');
      final add = File('${tmp.path}/rar-new.txt')..writeAsStringSync('new');
      final output = '${tmp.path}/edited.rar';
      final result = await engine.editArchive(ArchiveEditRequest(
        archivePath: archive,
        outputPath: output,
        addPaths: [add.path],
        deleteEntries: ['a.txt'],
      ));
      expect(result.success, isTrue, reason: result.message);
      final entries = await engine.listInside(output);
      expect(entries.any((e) => e.name == 'rar-new.txt'), isTrue);
      expect(entries.any((e) => e.name == 'a.txt'), isFalse);
    });

    test('CAB 与 ISO 可真实编辑', () async {
      final gcab = BundledToolResolver.execute('gcab');
      final xorriso = BundledToolResolver.execute('xorriso');
      if (gcab == null || xorriso == null) return;
      final src = Directory('${tmp.path}/container-src')..createSync();
      File('${src.path}/a.txt').writeAsStringSync('a');
      final cab = '${tmp.path}/base.cab';
      final cabCreate = await Process.run(
        gcab,
        ['-c', '-z', cab, 'a.txt'],
        workingDirectory: src.path,
        environment: BundledToolResolver.processEnvironment(tool: 'gcab'),
      );
      expect(cabCreate.exitCode, 0, reason: '${cabCreate.stderr}');
      final added = File('${tmp.path}/new.txt')..writeAsStringSync('new');
      final cabOut = '${tmp.path}/edited.cab';
      final cabEdit = await engine.editArchive(ArchiveEditRequest(
        archivePath: cab,
        outputPath: cabOut,
        addPaths: [added.path],
        deleteEntries: ['a.txt'],
      ));
      expect(cabEdit.success, isTrue, reason: cabEdit.message);
      final cabList = await engine.listInside(cabOut);
      expect(cabList.any((e) => e.name == 'new.txt'), isTrue);
      expect(cabList.any((e) => e.name == 'a.txt'), isFalse);

      final iso = '${tmp.path}/base.iso';
      final genisoimage = BundledToolResolver.execute('genisoimage');
      final isoinfo = BundledToolResolver.execute('isoinfo');
      if (genisoimage == null || isoinfo == null) return;
      final isoCreate = await Process.run(
        genisoimage,
        ['-quiet', '-R', '-J', '-V', 'A7TEST', '-o', iso, src.path],
      );
      expect(isoCreate.exitCode, 0, reason: '${isoCreate.stderr}');
      final isoOut = '${tmp.path}/edited.iso';
      final isoEdit = await engine.editArchive(ArchiveEditRequest(
        archivePath: iso,
        outputPath: isoOut,
        addPaths: [added.path],
        deleteEntries: ['a.txt'],
      ));
      expect(isoEdit.success, isTrue, reason: isoEdit.message);
      final isoList = await engine.listInside(isoOut);
      expect(isoList.any((e) => e.name == 'new.txt'), isTrue);
      expect(isoList.any((e) => e.name == 'a.txt'), isFalse);
      final label = await Process.run(isoinfo, ['-d', '-i', isoOut]);
      expect('${label.stdout}', contains('A7TEST'));
    }, skip: Cap.reasonIfNoMtime);

    test('CPIO 可通过 bsdtar 后端编辑', () async {
      final bsdtar = BundledToolResolver.execute('bsdtar');
      if (bsdtar == null) return;
      final source = Directory('${tmp.path}/cpio-src')..createSync();
      File('${source.path}/a.txt').writeAsStringSync('a');
      final archive = '${tmp.path}/base.cpio';
      final created = await Process.run(
        bsdtar,
        ['--format=cpio', '-cf', archive, '-C', source.path, '.'],
      );
      expect(created.exitCode, 0, reason: '${created.stderr}');
      final add = File('${tmp.path}/cpio-new.txt')..writeAsStringSync('new');
      final output = '${tmp.path}/edited.cpio';
      final result = await engine.editArchive(ArchiveEditRequest(
        archivePath: archive,
        outputPath: output,
        addPaths: [add.path],
        deleteEntries: ['a.txt'],
      ));
      expect(result.success, isTrue, reason: result.message);
      final entries = await engine.listInside(output);
      expect(entries.any((e) => e.name == 'cpio-new.txt'), isTrue);
      expect(entries.any((e) => e.name == 'a.txt'), isFalse);
    }, skip: Cap.reasonIfNoMtime);

    test('DEB 与 ARJ 可选后端可安装并编辑', () async {
      final dpkg = BundledToolResolver.execute('dpkg-deb');
      final arj = BundledToolResolver.execute('arj');
      if (dpkg == null || arj == null) return;

      final debRoot = Directory('${tmp.path}/deb-root')..createSync();
      Directory('${debRoot.path}/DEBIAN').createSync();
      Directory('${debRoot.path}/usr/share/a7').createSync(recursive: true);
      File('${debRoot.path}/DEBIAN/control').writeAsStringSync(
        'Package: a7-test\nVersion: 1.0\nSection: utils\n'
        'Priority: optional\nArchitecture: all\nMaintainer: A7 <a7@example.com>\n'
        'Description: ARCHIVE 7 test package\n',
      );
      File('${debRoot.path}/usr/share/a7/a.txt').writeAsStringSync('a');
      final deb = '${tmp.path}/base.deb';
      final debCreate = await Process.run(dpkg, ['--build', debRoot.path, deb]);
      expect(debCreate.exitCode, 0, reason: '${debCreate.stderr}');
      final added = File('${tmp.path}/deb-added.txt')..writeAsStringSync('new');
      final debOut = '${tmp.path}/edited.deb';
      final debEdit = await engine.editArchive(ArchiveEditRequest(
        archivePath: deb,
        outputPath: debOut,
        addPaths: [added.path],
        deleteEntries: ['usr/share/a7/a.txt'],
      ));
      expect(debEdit.success, isTrue, reason: debEdit.message);
      final debList = await engine.listInside(debOut);
      expect(debList.any((e) => e.name == 'deb-added.txt'), isTrue);
      expect(debList.any((e) => e.name == 'a.txt'), isFalse);

      final arjRoot = Directory('${tmp.path}/arj-src')..createSync();
      File('${arjRoot.path}/a.txt').writeAsStringSync('a');
      final arjArchive = '${tmp.path}/base.arj';
      final arjCreate = await Process.run(
        arj,
        ['a', arjArchive, 'a.txt'],
        workingDirectory: arjRoot.path,
      );
      expect(arjCreate.exitCode, 0, reason: '${arjCreate.stderr}');
      final arjOut = '${tmp.path}/edited.arj';
      final arjEdit = await engine.editArchive(ArchiveEditRequest(
        archivePath: arjArchive,
        outputPath: arjOut,
        addPaths: [added.path],
        deleteEntries: ['a.txt'],
      ));
      expect(arjEdit.success, isTrue, reason: arjEdit.message);
      final arjList = await engine.listInside(arjOut);
      expect(arjList.any((e) => e.name == 'deb-added.txt'), isTrue);
    });

    test('原归档多次更新保留版本并可恢复', () async {
      if (!await engine.isAvailable()) return;
      final source = File('${tmp.path}/base.txt')..writeAsStringSync('base');
      final archive = '${tmp.path}/history.7z';
      await engine.create(
        inputs: [source.path],
        outputPath: archive,
        format: '7z',
      );
      for (var i = 0; i < 2; i++) {
        final add = File('${tmp.path}/v$i.txt')..writeAsStringSync('$i');
        final result = await engine.editArchive(ArchiveEditRequest(
          archivePath: archive,
          outputPath: '',
          addPaths: [add.path],
          updateOriginal: true,
        ));
        expect(result.success, isTrue, reason: result.message);
      }
      final versions = await ArchiveVersionService.list(archive);
      expect(versions.length, greaterThanOrEqualTo(2));
      await ArchiveVersionService.rollbackLatest(archive);
      expect((await engine.test(archive)).success, isTrue);
    });

    test('ZIP 可通过 FUSE 挂载并实时写回归档', () async {
      if (!ArchiveMountService.supported || !await engine.isAvailable()) return;
      final source = File('${tmp.path}/mounted.txt')
        ..writeAsStringSync('mounted');
      final archive = '${tmp.path}/mounted.zip';
      await engine.create(
        inputs: [source.path],
        outputPath: archive,
        format: 'zip',
      );
      final mount = await ArchiveMountService.mount(archive);
      try {
        File('${mount.mountPath}/live.txt').writeAsStringSync('live edit');
        await Future<void>.delayed(const Duration(milliseconds: 200));
      } finally {
        await ArchiveMountService.unmount(archive);
      }
      final entries = await engine.listInside(archive);
      expect(entries.any((e) => e.name == 'live.txt'), isTrue);
    }, skip: Cap.reasonIfNoFuse);

    test('真实检索文本、PDF、OOXML 与媒体元数据', () async {
      if (!await engine.isAvailable()) return;
      final source = Directory('${tmp.path}/docs')..createSync();
      File('${source.path}/notes.txt').writeAsStringSync(
        '这里包含唯一的正文标记 A7_TEXT_SECRET',
      );
      final docxDir = Directory('${source.path}/office/word')
        ..createSync(recursive: true);
      File('${docxDir.path}/document.xml').writeAsStringSync(
        '<w:document><w:body><w:t>A7_OFFICE_SECRET 季度预算</w:t></w:body></w:document>',
      );
      File('${source.path}/manual.pdf')
          .writeAsBytesSync(_minimalPdf('A7_PDF_SECRET'));
      final wav = File('${source.path}/track.wav');
      final ffmpeg = BundledToolResolver.execute('ffmpeg');
      if (ffmpeg == null) {
        markTestSkipped('ffmpeg is unavailable');
        return;
      }
      late final ProcessResult generated;
      try {
        generated = await Process.run(ffmpeg, [
          '-y',
          '-f',
          'lavfi',
          '-i',
          'sine=frequency=440:duration=0.3',
          '-metadata',
          'title=A7_MEDIA_SECRET',
          wav.path,
        ]);
      } on ProcessException {
        markTestSkipped('ffmpeg is unavailable');
        return;
      }
      if (generated.exitCode != 0) return;

      final archive = '${tmp.path}/search.7z';
      final created = await engine.create(
        inputs: source.listSync().map((e) => e.path).toList(),
        outputPath: archive,
        format: '7z',
      );
      expect(created.success, isTrue, reason: created.message);
      final service = ArchiveService(engine: engine);
      final index = ArchiveTextIndex(root: '${tmp.path}/search-index');

      for (final keyword in [
        'A7_TEXT_SECRET',
        'A7_OFFICE_SECRET',
        'A7_PDF_SECRET',
        'A7_MEDIA_SECRET',
      ]) {
        final report = await ArchiveContentSearchService(
          service,
          textIndex: index,
        ).search(
          archivePaths: [archive],
          query: ArchiveSearchQuery(keyword: keyword),
        );
        expect(report.hits, isNotEmpty,
            reason: '$keyword 未命中：${report.skipped}');
        expect(report.hits.first.snippet, isNotEmpty);
      }

      final cached = await ArchiveContentSearchService(
        service,
        textIndex: index,
      ).search(
        archivePaths: [archive],
        query: const ArchiveSearchQuery(keyword: 'A7_TEXT_SECRET'),
      );
      expect(cached.hits, isNotEmpty);
      expect(cached.indexHits, greaterThan(0));
      expect(cached.reparsedEntries, 0);

      await File(archive).setLastModified(
        DateTime.now().add(const Duration(seconds: 2)),
      );
      final rebuilt = await ArchiveContentSearchService(
        service,
        textIndex: index,
      ).search(
        archivePaths: [archive],
        query: const ArchiveSearchQuery(keyword: 'A7_TEXT_SECRET'),
      );
      expect(rebuilt.hits, isNotEmpty);
      expect(rebuilt.reparsedEntries, greaterThan(0));
    });

    test('OCR 与旧版 Office 文本能够建立真实索引', () async {
      if (!await engine.isAvailable()) return;
      // 该用例依赖可选的外部工具链（LibreOffice / tesseract / catdoc 系列）。
      // 任一缺失即跳过，避免把「环境未安装」误判为产品缺陷。
      final hasSoffice = await hasExecutable('soffice');
      if (!hasSoffice ||
          BundledToolResolver.execute('tesseract') == null ||
          BundledToolResolver.execute('catdoc') == null ||
          BundledToolResolver.execute('xls2csv') == null ||
          BundledToolResolver.execute('catppt') == null) {
        // 测试跳过原因需要出现在 CI 日志里。
        // ignore: avoid_print
        print('SKIP: OCR/Office 索引需要 soffice+tesseract+catdoc+xls2csv+catppt，'
            '当前环境未全部安装');
        return;
      }
      final tesseract = BundledToolResolver.execute('tesseract');
      final catdoc = BundledToolResolver.execute('catdoc');
      expect(tesseract, isNotNull);
      expect(catdoc, isNotNull);
      expect(BundledToolResolver.execute('xls2csv'), isNotNull);
      expect(BundledToolResolver.execute('catppt'), isNotNull);

      final source = Directory('${tmp.path}/legacy')..createSync();
      final fontResult = await Process.run(
        'fc-match',
        ['-f', '%{file}', 'sans'],
      );
      final font = File('${source.path}/font.ttf');
      final systemFont = '${fontResult.stdout}'.trim();
      expect(systemFont.isNotEmpty, isTrue);
      expect(File(systemFont).existsSync(), isTrue);
      await File(systemFont).copy(font.path);
      final image = '${source.path}/scan.png';
      final imageResult = await Process.run('ffmpeg', [
        '-y',
        '-f',
        'lavfi',
        '-i',
        'color=c=white:s=1200x260',
        '-vf',
        'drawtext=fontfile=${font.path}:text=A7 OCR SECRET:'
            'fontcolor=black:fontsize=56:x=40:y=90',
        '-frames:v',
        '1',
        image,
      ]);
      expect(imageResult.exitCode, 0, reason: '${imageResult.stderr}');

      final docxDir = Directory('${source.path}/docx')..createSync();
      Directory('${docxDir.path}/_rels').createSync();
      Directory('${docxDir.path}/word').createSync();
      File('${docxDir.path}/[Content_Types].xml').writeAsStringSync(
        '<?xml version="1.0"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
        '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
        '<Default Extension="xml" ContentType="application/xml"/>'
        '<Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>'
        '</Types>',
      );
      File('${docxDir.path}/_rels/.rels').writeAsStringSync(
        '<?xml version="1.0"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
        '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/>'
        '</Relationships>',
      );
      File('${docxDir.path}/word/document.xml').writeAsStringSync(
        '<?xml version="1.0"?><w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">'
        '<w:body><w:p><w:r><w:t>A7 LEGACY OFFICE SECRET</w:t></w:r></w:p></w:body></w:document>',
      );
      final docx = '${source.path}/legacy.docx';
      final zip = await Process.run(
        '7zz',
        ['a', '-tzip', docx, '[Content_Types].xml', '_rels', 'word'],
        workingDirectory: docxDir.path,
      );
      expect(zip.exitCode, 0, reason: '${zip.stderr}');
      final soffice = await Process.run(
        'soffice',
        [
          '--headless',
          '--convert-to',
          'doc',
          '--outdir',
          source.path,
          docx,
        ],
      );
      expect(soffice.exitCode, 0, reason: '${soffice.stderr}');
      expect(File('${source.path}/legacy.doc').existsSync(), isTrue);

      final archive = '${tmp.path}/legacy.7z';
      final created = await engine.create(
        inputs: source.listSync().map((e) => e.path).toList(),
        outputPath: archive,
        format: '7z',
      );
      expect(created.success, isTrue, reason: created.message);
      final search = ArchiveContentSearchService(
        ArchiveService(engine: engine),
        textIndex: ArchiveTextIndex(root: '${tmp.path}/legacy-index'),
      );
      final ocr = await search.search(
        archivePaths: [archive],
        query: const ArchiveSearchQuery(keyword: 'OCR SECRET'),
      );
      expect(ocr.hits, isNotEmpty, reason: '${ocr.skipped}');
      final legacy = await search.search(
        archivePaths: [archive],
        query: const ArchiveSearchQuery(keyword: 'LEGACY OFFICE SECRET'),
      );
      expect(legacy.hits, isNotEmpty, reason: '${legacy.skipped}');
    });

    test('加密归档安全扫描使用密码检查结构与可执行签名', () async {
      if (!await engine.isAvailable()) return;
      final script = File('${tmp.path}/danger.sh')
        ..writeAsStringSync('#!/bin/sh\necho dangerous\n');
      final archive = '${tmp.path}/secured.7z';
      await engine.create(
        inputs: [script.path],
        outputPath: archive,
        format: '7z',
        password: 'secret',
        encryptContent: true,
        encryptNames: true,
      );
      final result = await const ArchiveSecurityScanner().scan(
        ArchiveService(engine: engine),
        archive,
        password: 'secret',
      );
      expect(result.encrypted, isTrue);
      expect(
        result.findings.any((f) =>
            f.label == '归档结构读取' && f.severity == SecuritySeverity.danger),
        isFalse,
      );
      expect(
        result.findings.any(
          (f) => f.label == '可执行文件签名' && f.severity == SecuritySeverity.danger,
        ),
        isTrue,
      );

      final indexRoot = '${tmp.path}/encrypted-index';
      await ArchiveContentSearchService(
        ArchiveService(engine: engine),
        textIndex: ArchiveTextIndex(root: indexRoot),
      ).search(
        archivePaths: [archive],
        query: const ArchiveSearchQuery(keyword: 'dangerous'),
        password: 'secret',
      );
      expect(
        Directory(indexRoot).existsSync(),
        isFalse,
        reason: '加密归档正文索引不得以明文落盘',
      );
    });
  });
}

class _RecoveryFakeService extends ArchiveService {
  _RecoveryFakeService() : super(engine: ProcessArchiveEngine());

  final List<String> candidates = [];
  final Completer<void> firstAttemptStarted = Completer<void>();
  Completer<void>? gateFirstAttempt;
  int pauseCalls = 0;
  int resumeCalls = 0;
  int cancelCalls = 0;

  int get attempts => candidates.length;

  @override
  Future<ArchiveResult> test(
    String archivePath, {
    String? password,
    String? taskId,
    int speedLimit = 100,
  }) async {
    if (password == null) {
      return const ArchiveResult(success: false, message: '需要密码');
    }
    return const ArchiveResult(success: true, message: 'ok');
  }

  @override
  Future<bool> verifyPassword(
    String archivePath,
    String password, {
    String? taskId,
  }) async {
    candidates.add(password);
    if (!firstAttemptStarted.isCompleted) firstAttemptStarted.complete();
    if (gateFirstAttempt != null && candidates.length == 1) {
      await gateFirstAttempt!.future;
    }
    return password == 'a' || password == '00a' || password == 'secret';
  }

  @override
  Future<bool> pauseTask(String taskId) async {
    pauseCalls++;
    return true;
  }

  @override
  Future<bool> resumeTask(String taskId) async {
    resumeCalls++;
    return true;
  }

  @override
  Future<bool> cancelTask(String taskId) async {
    cancelCalls++;
    return true;
  }
}

List<int> _minimalPdf(String text) {
  final objects = <String>[
    '<< /Type /Catalog /Pages 2 0 R >>',
    '<< /Type /Pages /Kids [3 0 R] /Count 1 >>',
    '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] '
        '/Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>',
    '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>',
    '<< /Length ${text.length + 36} >>\nstream\n'
        'BT /F1 18 Tf 72 720 Td ($text) Tj ET\nendstream',
  ];
  final out = StringBuffer('%PDF-1.4\n');
  final offsets = <int>[];
  for (var i = 0; i < objects.length; i++) {
    offsets.add(utf8.encode(out.toString()).length);
    out.writeln('${i + 1} 0 obj\n${objects[i]}\nendobj');
  }
  final xref = utf8.encode(out.toString()).length;
  out.writeln('xref\n0 ${objects.length + 1}\n0000000000 65535 f ');
  for (final offset in offsets) {
    out.writeln('${offset.toString().padLeft(10, '0')} 00000 n ');
  }
  out.writeln(
    'trailer\n<< /Size ${objects.length + 1} /Root 1 0 R >>\n'
    'startxref\n$xref\n%%EOF',
  );
  return utf8.encode(out.toString());
}
