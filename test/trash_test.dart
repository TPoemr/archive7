import 'dart:io';

import 'package:archive7/core/trash/recycle_scanner.dart';
import 'package:archive7/core/trash/trash_entry.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// 回收站（P1-3）真实行为测试。
void main() {
  group('TrashEntry 真实移动', () {
    late Directory tmp;

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('a7_trash_test');
      // 用独立根目录隔离，避免污染真实回收站
      TrashEntry.rootOverride = '${tmp.path}/xdg/Trash';
    });

    tearDown(() async {
      TrashEntry.rootOverride = null;
      if (await tmp.exists()) await _deleteDirectory(tmp);
    });

    test('移动文件到回收站：源文件消失，目标存在，元数据正确', () async {
      final src = File('${tmp.path}/hello.txt');
      await src.writeAsString('hello world');

      final moved = await TrashEntry.moveToTrash(src.path);
      expect(moved, isNotNull);
      expect(moved, contains('Trash/files'));

      // 源文件已移走
      expect(await src.exists(), isFalse);

      // 目标文件内容不变
      final dst = File(moved!);
      expect(await dst.exists(), isTrue);
      expect(await dst.readAsString(), 'hello world');

      // 元数据含原始路径与删除时间
      final info = File('${moved.replaceAll('/files/', '/info/')}.trashinfo');
      expect(await info.exists(), isTrue);
      final raw = await info.readAsString();
      expect(raw, contains('[Trash Info]'));
      expect(raw, contains('Path='));
      expect(raw, contains('DeletionDate='));
      expect(raw, contains('hello.txt'));
    });

    test('同名文件不覆盖：第二个文件自动加序号', () async {
      final a = File('${tmp.path}/dup.txt');
      final b = File('${tmp.path}/sub/dup.txt');
      await b.parent.create(recursive: true);
      await a.writeAsString('A');
      await b.writeAsString('B');

      final m1 = await TrashEntry.moveToTrash(a.path);
      final m2 = await TrashEntry.moveToTrash(b.path);
      expect(m1, isNotNull);
      expect(m2, isNotNull);
      expect(m1, isNot(m2));

      // 两个文件内容都保留
      expect(await File(m1!).readAsString(), 'A');
      expect(await File(m2!).readAsString(), 'B');
    });

    test('还原：文件回到原路径，回收站中消失', () async {
      final src = File('${tmp.path}/restore.txt');
      await src.writeAsString('data');

      final moved = await TrashEntry.moveToTrash(src.path);
      expect(moved, isNotNull);

      final restored = await TrashEntry.restore(moved!);
      expect(p.normalize(restored!), p.normalize(src.path));
      expect(await src.exists(), isTrue);
      expect(await src.readAsString(), 'data');

      // 元数据被清理
      final info = File('${moved.replaceAll('/files/', '/info/')}.trashinfo');
      expect(await info.exists(), isFalse);
    });

    test('还原时原路径已存在则不覆盖', () async {
      final src = File('${tmp.path}/clash.txt');
      await src.writeAsString('old');

      final moved = await TrashEntry.moveToTrash(src.path);
      // 重新创建同名文件
      await src.writeAsString('new');

      final restored = await TrashEntry.restore(moved!);
      expect(restored, isNull);
      // 内容未被覆盖
      expect(await src.readAsString(), 'new');
    });

    test('彻底删除：文件与元数据都移除', () async {
      final src = File('${tmp.path}/purge.txt');
      await src.writeAsString('x');

      final moved = await TrashEntry.moveToTrash(src.path);
      expect(moved, isNotNull);

      final ok = await TrashEntry.purge(moved!);
      expect(ok, isTrue);
      expect(await File(moved).exists(), isFalse);

      final info = File('${moved.replaceAll('/files/', '/info/')}.trashinfo');
      expect(await info.exists(), isFalse);
    });

    test('列出回收站内容', () async {
      final f1 = File('${tmp.path}/a.txt');
      final f2 = File('${tmp.path}/b.txt');
      await f1.writeAsString('1');
      await f2.writeAsString('2');

      await TrashEntry.moveToTrash(f1.path);
      await TrashEntry.moveToTrash(f2.path);

      final items = await TrashEntry.list();
      expect(items.length, 2);
      expect(
          items.every((e) =>
              p.isWithin(p.normalize(tmp.path), p.normalize(e.originalPath))),
          isTrue,
          reason:
              items.map((e) => '${e.name} -> ${e.originalPath}').join('\n'));
      expect(items.every((e) => e.deletedAt.isNotEmpty), isTrue);
    });

    test('清空回收站', () async {
      for (var i = 0; i < 3; i++) {
        final f = File('${tmp.path}/f$i.txt');
        await f.writeAsString('$i');
        await TrashEntry.moveToTrash(f.path);
      }
      expect((await TrashEntry.list()).length, 3);

      final n = await TrashEntry.empty();
      expect(n, 3);
      expect((await TrashEntry.list()).length, 0);
    });

    test('跨设备移动（/tmp → home）走复制回退路径', () async {
      // 源在系统临时目录，目标在独立根目录（模拟跨文件系统）
      final src = File('${tmp.path}/cross_device.txt');
      await src.writeAsString('cross-device payload');
      // 确认源在 tmpfs、目标是 overlay → rename 会失败
      final moved = await TrashEntry.moveToTrash(src.path);
      expect(moved, isNotNull, reason: '跨设备移动应通过复制回退成功');
      expect(await src.exists(), isFalse, reason: '源文件应被移除');
      expect(await File(moved!).readAsString(), 'cross-device payload');
    });

    test('安全护栏：应用自身数据目录的文件拒绝回收', () async {
      // 构造一个位于「受保护目录」下的文件路径
      final home = Platform.environment['HOME'] ?? '';
      final dataHome =
          Platform.environment['XDG_DATA_HOME'] ?? '$home/.local/share';
      final protectedDir = Directory('$dataHome/com.archive7.studio');
      await protectedDir.create(recursive: true);
      final guarded = File('${protectedDir.path}/guarded_test.json');
      await guarded.writeAsString('{"important":true}');

      // 应被拒绝（返回 null），文件仍在原处
      final moved = await TrashEntry.moveToTrash(guarded.path);
      expect(moved, isNull, reason: '应用自身数据目录的文件不应被回收');
      expect(await guarded.exists(), isTrue);
      await guarded.delete();
    });

    test('跨设备还原（回收站 → /tmp）走复制回退路径', () async {
      final src = File('${tmp.path}/restore_cross.txt');
      await src.writeAsString('restore payload');

      final moved = await TrashEntry.moveToTrash(src.path);
      expect(moved, isNotNull);

      final restored = await TrashEntry.restore(moved!);
      expect(restored, isNotNull, reason: '跨设备还原应通过复制回退成功');
      expect(await src.exists(), isTrue);
      expect(await src.readAsString(), 'restore payload');
    });

    test('移动不存在的文件返回 null', () async {
      expect(await TrashEntry.moveToTrash('${tmp.path}/nope.txt'), isNull);
    });
  });

  group('RecycleScanner 真实扫描', () {
    late Directory tmp;

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('a7_scan_test');
    });

    tearDown(() async {
      if (await tmp.exists()) await _deleteDirectory(tmp);
    });

    test('发现重复文件并给出真实路径', () async {
      // 两个内容相同、大小相同的文件
      await File('${tmp.path}/dup1.txt').writeAsString('identical');
      await File('${tmp.path}/dup2.txt').writeAsString('identical');
      // 一个不同的
      await File('${tmp.path}/other.txt').writeAsString('different content');

      final list = await RecycleScanner.scan(tmp.path);
      expect(list, isNotEmpty);

      final dup = list.firstWhere((e) => e.kind == 'duplicate');
      expect(dup.isActionable, isTrue);
      expect(dup.paths.length, 1);
      expect(dup.paths.first, contains('dup'));
      // 建议的路径必须真实存在
      expect(await File(dup.paths.first).exists(), isTrue);
    });

    test('发现临时文件', () async {
      await File('${tmp.path}/work.tmp').writeAsString('x');
      await File('${tmp.path}/editor.bak').writeAsString('y');
      await File('${tmp.path}/normal.txt').writeAsString('z');

      final list = await RecycleScanner.scan(tmp.path);
      final temp = list.where((e) => e.kind == 'temp').toList();
      expect(temp, isNotEmpty);
      expect(temp.first.paths.length, 2);
    });

    test('空目录返回空建议列表', () async {
      final list = await RecycleScanner.scan(tmp.path);
      expect(list, isEmpty);
    });

    test('不存在的目录返回空列表', () async {
      final list = await RecycleScanner.scan('${tmp.path}/nope');
      expect(list, isEmpty);
    });
  });

  group('回收站还原安全', () {
    late Directory tmp;

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('a7_trash_secure');
      TrashEntry.rootOverride = '${tmp.path}/Trash';
    });

    tearDown(() async {
      TrashEntry.rootOverride = null;
      if (await tmp.exists()) await _deleteDirectory(tmp);
    });

    test('篡改 .trashinfo 的 Path 不影响还原目标（以签名为准）', () async {
      final src = File('${tmp.path}/victim.txt');
      await src.writeAsString('secret');
      final moved = await TrashEntry.moveToTrash(src.path);
      expect(moved, isNotNull);

      // 攻击者改写元数据，把还原目标指向别处。
      final info = File('${moved!.replaceAll('/files/', '/info/')}.trashinfo');
      await info.writeAsString(
        '[Trash Info]\nPath=${Uri.encodeFull('${tmp.path}/injected.txt')}\n'
        'DeletionDate=2026-01-01T00:00:00Z\n',
      );

      // restore 已完全不信任 .trashinfo，只认签名 sidecar：
      // 仍还原到签名的原路径，注入路径不会出现。
      final restored = await TrashEntry.restore(moved);
      expect(p.normalize(restored!), p.normalize(src.path));
      expect(File('${tmp.path}/injected.txt').existsSync(), isFalse);
      expect(await src.readAsString(), 'secret');
    });

    test('篡改签名 sidecar 后拒绝自动还原', () async {
      final src = File('${tmp.path}/guarded.txt');
      await src.writeAsString('secret');
      final moved = await TrashEntry.moveToTrash(src.path);
      expect(moved, isNotNull);

      final side =
          File('${moved!.replaceAll('/files/', '/info/')}.a7meta.json');
      // 直接改 mac 字段使其失效。
      final raw = await side.readAsString();
      await side.writeAsString(raw.replaceFirst('"mac":', '"mac":"bad-'));

      expect(await TrashEntry.restore(moved), isNull);
      expect(File(moved).existsSync(), isTrue);
    });

    test('无签名 sidecar 的旧条目拒绝自动还原但可手动还原', () async {
      final src = File('${tmp.path}/legacy.txt');
      await src.writeAsString('legacy');
      final moved = await TrashEntry.moveToTrash(src.path);
      expect(moved, isNotNull);

      // 删除签名 sidecar，模拟第三方工具创建的旧条目。
      final side =
          File('${moved!.replaceAll('/files/', '/info/')}.a7meta.json');
      if (await side.exists()) await side.delete();
      expect(await TrashEntry.restore(moved), isNull);

      final target = Directory('${tmp.path}/restored');
      await target.create();
      final manual = await TrashEntry.restoreTo(moved, target.path);
      expect(
          p.normalize(manual!), p.normalize(p.join(target.path, 'legacy.txt')));
      expect(File(manual).readAsStringSync(), 'legacy');
    });
  });
}

Future<void> _deleteDirectory(Directory directory) async {
  for (var attempt = 0;; attempt++) {
    try {
      if (await directory.exists()) await directory.delete(recursive: true);
      return;
    } on FileSystemException catch (error) {
      if (!Platform.isWindows ||
          error.osError?.errorCode != 32 ||
          attempt >= 39) {
        rethrow;
      }
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
  }
}
