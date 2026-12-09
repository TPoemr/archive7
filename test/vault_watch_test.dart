import 'dart:io';

import 'package:archive7/core/vault/vault_service.dart';
import 'package:archive7/core/watch/directory_watcher.dart';
import 'package:archive7/core/watch/watcher_factory_entry.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// 密码本（P2-1）与后台监控（P2-2）测试。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  group('VaultService', () {
    const svc = VaultService();

    setUp(() {
      FlutterSecureStorage.setMockInitialValues({});
      VaultService.resetAvailabilityCache();
    });

    tearDown(() {
      FlutterSecureStorage.setMockInitialValues({});
      VaultService.resetAvailabilityCache();
    });

    test('系统密钥环可用性检测', () {
      // 本机应装有 secret-tool（libsecret）
      expect(VaultService.isAvailable, isTrue);
    });

    test('保存 → 读取 → 列出 → 删除 全链路', () async {
      const target = '/tmp/a7_test_archive_unique.zip';
      const pwd = 'S3cret!Pass';

      // 清理可能存在的旧条目
      await svc.remove(target);

      // 保存
      final saved = await svc.save(target, pwd, note: '单元测试');
      expect(saved, isTrue, reason: '保存到系统密钥环应成功');

      // 读取
      final got = await svc.lookup(target);
      expect(got, pwd);

      // 列出（应包含该条目）
      final list = await svc.list();
      final entry = list.where((e) => e.target == target).firstOrNull;
      expect(entry, isNotNull);
      expect(entry!.password, pwd);
      expect(entry.displayName, 'a7_test_archive_unique.zip');

      // 删除
      final removed = await svc.remove(target);
      expect(removed, isTrue);
      expect(await svc.lookup(target), isNull);
    });

    test('重复保存同一 target 会覆盖旧值', () async {
      const target = '/tmp/a7_test_dup_unique.zip';
      await svc.remove(target);

      expect(await svc.save(target, 'first'), isTrue);
      expect(await svc.save(target, 'second'), isTrue);

      expect(await svc.lookup(target), 'second');

      // 不应出现两条
      final list = await svc.list();
      expect(
        list.where((e) => e.target == target).length,
        1,
        reason: '同一 target 只应保留一条，实际列表: '
            '${list.map((e) => e.target).toList()}',
      );

      await svc.remove(target);
    });

    test('空参数被拒绝', () async {
      expect(await svc.save('', 'x'), isFalse);
      expect(await svc.save('/tmp/x.zip', ''), isFalse);
    });

    test('读取不存在的条目返回 null', () async {
      expect(await svc.lookup('/tmp/definitely_not_here_12345.zip'), isNull);
    });
  });

  group('DirectoryWatcher', () {
    late Directory tmp;

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('a7_watch');
    });

    tearDown(() async {
      if (await tmp.exists()) await _deleteDirectory(tmp);
    });

    test('平台支持文件监控', () {
      expect(WatcherFactory.isSupported, isTrue);
    });

    test('监控目录并收到文件变化事件', () async {
      final w = WatcherFactory.create();
      final events = <WatchEvent>[];
      w.onChanged = (list) => events.addAll(list);

      final ok = w.watch(tmp.path);
      expect(ok, isTrue);
      expect(w.isActive, isTrue);
      expect(w.watchedPaths, contains(tmp.path));

      // 等待订阅建立
      await Future<void>.delayed(const Duration(milliseconds: 300));

      // 创建文件 → 应触发事件
      await File('${tmp.path}/watched.txt').writeAsString('hello');

      // 等待去抖窗口（400ms）+ 余量
      await Future<void>.delayed(const Duration(milliseconds: 1200));

      expect(events, isNotEmpty);
      expect(
        events.any((e) => e.path.contains('watched.txt')),
        isTrue,
        reason: '应收到新文件创建事件，实际: $events',
      );

      w.dispose();
    });

    test('监控不存在的目录返回 false', () {
      final w = WatcherFactory.create();
      expect(w.watch('${tmp.path}/nope'), isFalse);
      expect(w.isActive, isFalse);
      w.dispose();
    });

    test('unwatch 与 stopAll 正确释放订阅', () async {
      final w = WatcherFactory.create();
      w.watch(tmp.path);
      expect(w.isActive, isTrue);

      w.unwatch(tmp.path);
      expect(w.isActive, isFalse);

      w.watch(tmp.path);
      w.stopAll();
      expect(w.isActive, isFalse);
      w.dispose();
    });

    test('事件去抖合并：连续多次修改只回调一次', () async {
      final w = WatcherFactory.create();
      var callbackCount = 0;
      w.onChanged = (_) => callbackCount++;

      w.watch(tmp.path);
      await Future<void>.delayed(const Duration(milliseconds: 300));

      final f = File('${tmp.path}/burst.txt');
      await f.writeAsString('1');
      await Future<void>.delayed(const Duration(milliseconds: 30));
      await f.writeAsString('2');
      await Future<void>.delayed(const Duration(milliseconds: 30));
      await f.writeAsString('3');

      await Future<void>.delayed(const Duration(milliseconds: 1200));

      // 三次快速写入应合并为 1 次回调
      expect(callbackCount, 1);

      w.dispose();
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
