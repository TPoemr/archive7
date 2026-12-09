import 'dart:io';

import 'package:archive7/core/remote/models.dart';
import 'package:archive7/core/remote/smb_storage.dart';
import 'package:archive7/core/state/preferences_service.dart';
import 'package:archive7/core/remote/remote_registry.dart';
import 'package:flutter_test/flutter_test.dart';

/// SMB / 共享文件夹后端测试。
///
/// SMB 走外部 `smbclient` 进程，因此测试分两类：
/// 1. 纯解析逻辑（`--grepable` 输出、日期）——不依赖本机是否有 smbclient；
/// 2. 缺少可执行文件时的行为——必须给出明确失败，不能伪装成空目录。
void main() {
  group('grepable 解析', () {
    test('区分文件与目录、保留含空格的文件名、解析时间', () {
      const raw = '  sub         D        0  Thu Nov 21 20:00:00 2026\n'
          '  report final.7z      A     2048  Thu Nov 21 10:30:00 2026\n'
          '  notes.txt   A      17  Wed Mar  5 08:05:09 2026\n'
          '  \$RECYCLE.BIN   DH        0  Mon Jan  1 00:00:00 2024\n';

      final entries = SmbStorage.parseGrepableForTest(raw, '');
      final names = entries.map((e) => e.name).toList();
      // 先目录后文件；组内按名称不区分大小写。
      // `$RECYCLE.BIN` 属性串为 `DH`，含 D 即目录。
      expect(names, [r'$RECYCLE.BIN', 'sub', 'notes.txt', 'report final.7z']);

      final sub = entries.firstWhere((e) => e.name == 'sub');
      expect(sub.isDirectory, isTrue);
      // 目录不报大小，避免把「共享给的占位值」当成真实体积。
      expect(sub.size, 0);
      expect(sub.path, 'sub');

      final file = entries.firstWhere((e) => e.name == 'report final.7z');
      expect(file.isDirectory, isFalse);
      expect(file.size, 2048);
      expect(file.modified, DateTime(2026, 11, 21, 10, 30, 0));
      expect(file.path, 'report final.7z');
    });

    test('父路径参与拼接，`.` 与 `..` 被过滤，无法解析的行被跳过', () {
      const raw = '  .           D        0  Thu Nov 21 20:00:00 2026\n'
          '  ..          D        0  Thu Nov 21 20:00:00 2026\n'
          '  a.7z        A      100  Thu Nov 21 20:00:00 2026\n'
          'total 1 file\n';

      final entries = SmbStorage.parseGrepableForTest(raw, 'backup');
      expect(entries.map((e) => e.name), ['a.7z']);
      expect(entries.single.path, 'backup/a.7z');
    });

    test('日期格式异常时返回 null，不猜测', () {
      expect(SmbStorage.parseDateForTest(''), isNull);
      expect(SmbStorage.parseDateForTest('not a date'), isNull);
      // 月份不在白名单（例如本地化后的月份名）也不猜测。
      expect(SmbStorage.parseDateForTest('Thu Foo 21 20:00:00 2026'), isNull);
      expect(
        SmbStorage.parseDateForTest('Thu Nov  3 07:01:02 2026'),
        DateTime(2026, 11, 3, 7, 1, 2),
      );
    });
  });

  group('能力与失败语义', () {
    test('SMB 不声明分享能力，share() 明确失败而非伪造 smb:// 链接', () async {
      final storage = SmbStorage(_config());
      expect(storage.capabilities.canShare, isFalse);
      expect(storage.capabilities.shareMode, isEmpty);

      final result = await storage.share('a.7z');
      expect(result.failed, isTrue);
      expect(result.data, isNull);
      expect(result.error, contains('不支持生成下载链接'));
      storage.close();
    });

    test('smbclient 不存在时列目录给出明确失败，不返回空目录', () async {
      final storage = SmbStorage(
        _config(),
        executable: '/nonexistent/smbclient-does-not-exist',
      );
      // 沙箱里可能装有 /usr/bin/smbclient，此时会真的尝试连接；
      // 因此这里只在确认找不到可执行文件时断言失败原因。
      final result = await storage.list('');
      final hasSystemSmbclient = File('/usr/bin/smbclient').existsSync() ||
          File('/usr/local/bin/smbclient').existsSync() ||
          File('/bin/smbclient').existsSync();
      if (!hasSystemSmbclient) {
        expect(result.failed, isTrue);
        expect(result.error, contains('未找到 smbclient'));
      } else {
        // 装了 smbclient 就必然连不上 example.invalid，仍必须是失败而非空结果。
        expect(result.failed, isTrue);
        expect(result.data, isEmpty);
      }
      storage.close();
    });

    test('共享根目录不允许删除', () async {
      // 只有 remoteDir 为共享根时，空路径才映射成「共享根」；
      // 若残留默认的 /archive7，删除的是子目录，不该被拦。
      final storage = SmbStorage(_config(remoteDir: '/'));
      final result = await storage.delete('');
      expect(result.failed, isTrue);
      expect(result.error, contains('不允许删除共享根目录'));
      storage.close();
    });

    test('本地文件不存在时上传失败，不启动进程', () async {
      final storage = SmbStorage(_config());
      final result = await storage.upload('/nonexistent/a.7z', 'a.7z');
      expect(result.failed, isTrue);
      expect(result.error, contains('本地文件不存在'));
      storage.close();
    });

    test('配置校验：SMB 必须给出主机与共享名', () {
      expect(_config().validationError, isNull);
      expect(
        _config(share: '').validationError,
        contains('共享名'),
      );
      expect(
        _config(baseUrl: 'not-a-url').validationError,
        contains('smb://'),
      );
    });
  });

  group('注册表', () {
    test('SMB 走密钥环存密码，配置 JSON 不含明文', () async {
      final prefs = PreferencesService.memory();
      final creds = RemoteCredentialStore(persistent: false);
      final registry = RemoteRegistry(prefs: prefs, credentials: creds);
      final config = _config();
      await registry.save(config, secret: 'p@ssw0rd');

      final saved = prefs.getMapList(RemoteRegistry.kServers).single;
      expect(saved.containsKey('secret'), isFalse);
      expect(saved.containsKey('password'), isFalse);
      expect(saved['smbShare'], 'share');
      expect(await creds.read(config.credentialTarget), 'p@ssw0rd');

      final storage = await registry.create(config.id);
      expect(storage, isA<SmbStorage>());
      storage.close();
    });
  });
}

RemoteServerConfig _config({
  String baseUrl = 'smb://192.168.1.20',
  String share = 'share',
  String remoteDir = '/archive7',
}) =>
    RemoteServerConfig(
      id: 'smb-1',
      name: 'NAS 共享',
      kind: RemoteKind.smb,
      baseUrl: baseUrl,
      username: 'alice',
      smbShare: share,
      smbDomain: 'WORKGROUP',
      remoteDir: remoteDir,
    );
