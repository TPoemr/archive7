import 'dart:io';

import 'package:archive7/core/integration/system_integration.dart';
import 'package:archive7/core/platform/private_path.dart';
import 'package:archive7/core/state/app_paths.dart';
import 'package:archive7/core/update/update_archive_safety.dart';
import 'package:archive7/core/update/update_service.dart';
import 'package:archive7/core/sync/syncthing/syncthing_discovery.dart';
import 'package:archive7/core/vault/vault_service.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Windows 路径与 PE 架构', () {
    test('LOCALAPPDATA 优先，USERPROFILE 与当前目录按顺序回退', () {
      expect(
        AppPaths.windowsDataBase(
          localAppData: r'C:\Users\test\AppData\Local',
          profile: r'C:\Users\other',
          fallback: r'D:\fallback',
        ),
        r'C:\Users\test\AppData\Local',
      );
      expect(
        AppPaths.windowsDataBase(
          localAppData: '',
          profile: r'C:\Users\test',
          fallback: r'D:\fallback',
        ),
        p.join(r'C:\Users\test', 'AppData', 'Local'),
      );
      expect(
        AppPaths.windowsDataBase(fallback: r'D:\fallback'),
        r'D:\fallback',
      );
    });

    test('识别 x64 与 ARM64，拒绝非 PE 或截断输入', () {
      final header = List<int>.filled(64, 0)
        ..[0] = 0x4D
        ..[1] = 0x5A
        ..[60] = 0x80;
      expect(UpdateArtifact.peMachine(header, [0x64, 0x86]), 0x8664);
      expect(UpdateArtifact.peMachine(header, [0x64, 0xAA]), 0xAA64);
      expect(UpdateArtifact.peMachine(header, [0x64]), isNull);
      expect(UpdateArtifact.peMachine(header.sublist(0, 32), [0x64, 0x86]),
          isNull);
      expect(
          UpdateArtifact.peMachine(List.filled(64, 0), [0x64, 0x86]), isNull);
    });
  });

  group('更新包安全边界', () {
    test('拒绝 POSIX、Windows、UNC 与驱动盘路径穿越', () {
      for (final entry in [
        '../archive7.exe',
        'data/../../outside',
        r'..\outside',
        r'data\..\outside',
        '/etc/passwd',
        r'\outside',
        r'\\server\share\outside',
        r'C:\outside',
        'C:outside',
        'archive7.exe\u0000ignored',
      ]) {
        expect(isSafeUpdateArchiveEntry(entry), isFalse, reason: entry);
      }
    });

    test('接受普通文件、目录与 Windows 包内路径', () {
      for (final entry in [
        'archive7.exe',
        './archive7.exe',
        'data/flutter_assets/AssetManifest.bin',
        r'data\flutter_assets\AssetManifest.bin',
        'data/file..name',
      ]) {
        expect(isSafeUpdateArchiveEntry(entry), isTrue, reason: entry);
      }
      expect(isSafeUpdateArchiveEntry(''), isFalse);
    });
  });

  group('私有路径保护', () {
    test('POSIX 目录与文件分别请求 0700 和 0600', () async {
      final dir = await Directory.systemTemp.createTemp('a7_private_path_');
      final file = File(p.join(dir.path, 'secret'))
        ..writeAsStringSync('secret');
      addTearDown(() async {
        if (dir.existsSync()) await dir.delete(recursive: true);
      });
      final calls = <List<Object?>>[];
      Future<ProcessResult> runner(
        String executable,
        List<String> arguments, {
        Map<String, String>? environment,
      }) async {
        calls.add([executable, arguments, environment]);
        return ProcessResult(0, 0, '', '');
      }

      await protectPrivatePath(dir, runner: runner);
      await protectPrivatePath(file, runner: runner);
      if (Platform.isWindows) {
        expect(calls.every((call) => call[0] == 'powershell.exe'), isTrue);
        expect(
            calls.every((call) => (call[1] as List<String>).contains(
                  windowsPrivatePathScript,
                )),
            isTrue);
      } else {
        expect(calls[0], [
          'chmod',
          ['700', dir.path],
          null
        ]);
        expect(calls[1], [
          'chmod',
          ['600', file.path],
          null
        ]);
      }
    });

    test('ACL 或 chmod 失败不会被静默忽略', () async {
      final file = File(p.join(Directory.systemTemp.path, 'a7-acl-failure'));
      addTearDown(() {
        if (file.existsSync()) file.deleteSync();
      });
      await expectLater(
        protectPrivatePath(
          file,
          runner: (_, __, {environment}) async =>
              ProcessResult(0, 1, '', 'denied'),
        ),
        throwsA(isA<FileSystemException>()),
      );
    });
  });

  group('Windows 凭据与设置持久化', () {
    late Directory temp;

    setUp(() async {
      temp = await Directory.systemTemp.createTemp('a7_windows_platform_');
      FlutterSecureStorage.setMockInitialValues({});
      VaultService.resetAvailabilityCache();
      VaultService.lookupOverride = null;
      VaultService.listOverride = null;
    });

    tearDown(() async {
      AppPaths.overrideDataDir = null;
      VaultService.lookupOverride = null;
      VaultService.listOverride = null;
      if (temp.existsSync()) await temp.delete(recursive: true);
    });

    test('Windows 路径分隔符都能提取展示名', () {
      expect(
        const VaultEntry(target: r'C:\vault\secret.7z', password: 'x')
            .displayName,
        'secret.7z',
      );
      expect(
        const VaultEntry(target: '/vault/secret.7z', password: 'x').displayName,
        'secret.7z',
      );
    });

    test('重复原子写入设置不残留备份或临时文件', () {
      AppPaths.overrideDataDir = temp.path;
      AppPaths.writeSettings({'theme': 'dark'});
      AppPaths.writeSettings({'theme': 'light', 'count': 2});
      expect(AppPaths.readSettings(), {'theme': 'light', 'count': 2});
      final leftovers = temp.listSync(recursive: true).where((entry) =>
          entry.path.contains('.bak') || entry.path.endsWith('.tmp'));
      expect(leftovers, isEmpty);
    });

    test(
      'Credential Manager 后端保存、读取、列出并删除密码',
      () async {
        const target = r'C:\vault\secret.7z';
        const service = VaultService();
        expect(
            await service.save(target, 'correct horse', note: '项目档案'), isTrue);
        expect(await service.lookup(target), 'correct horse');
        final entries = await service.list();
        expect(entries, hasLength(1));
        expect(entries.single.target, target);
        expect(entries.single.note, '项目档案');
        expect(entries.single.password, 'correct horse');
        final stored = await const FlutterSecureStorage().readAll(
          wOptions: const WindowsOptions(),
        );
        final index =
            stored.values.where((value) => value.contains('项目档案')).single;
        expect(index, isNot(contains('correct horse')));
        expect(await service.remove(target), isTrue);
        expect(await service.lookup(target), isNull);
        expect(await service.list(), isEmpty);
      },
      skip: !Platform.isWindows,
    );

    test(
      'Windows ACL 仅保留当前用户和 SYSTEM，并禁止继承',
      () async {
        final dir = Directory(p.join(temp.path, 'private'))
          ..createSync(recursive: true);
        final file = File(p.join(dir.path, 'secret'))
          ..writeAsStringSync('secret');
        await protectPrivatePath(dir);
        await protectPrivatePath(file);
        for (final entity in [dir, file]) {
          final result = await Process.run(
            'powershell.exe',
            [
              '-NoProfile',
              '-NonInteractive',
              '-Command',
              r'$acl = Get-Acl -LiteralPath $env:A7_PRIVATE_PATH; '
                  r'$rules = $acl.Access | ForEach-Object { $_.IdentityReference.Value }; '
                  r'"protected=$($acl.AreAccessRulesProtected)"; '
                  r'$rules | Sort-Object -Unique',
            ],
            environment: {'A7_PRIVATE_PATH': entity.absolute.path},
          );
          expect(result.exitCode, 0, reason: result.stderr.toString());
          final output = result.stdout.toString();
          expect(output, contains('protected=True'));
          expect(output, isNot(contains('Everyone')));
          expect(output, isNot(contains('Authenticated Users')));
          expect(output, isNot(contains('BUILTIN\\Users')));
          expect(output, anyOf(contains('S-1-5-18'), contains('SYSTEM')));
        }
      },
      skip: !Platform.isWindows,
    );
  });

  test(
    'pinned Windows Syncthing hash matches the assembled executable',
    () async {
      final executable = File(
        '.cache/windows-tools/root/bin/syncthing.exe',
      );
      expect(executable.existsSync(), isTrue);
      final digest = await sha256.bind(executable.openRead()).first;
      expect(digest.toString(), SyncthingDiscovery.pinnedWindowsBundledSha256);
    },
    skip: !Platform.isWindows,
  );

  test(
    'Explorer HKCU 右键菜单可安装、识别并完整卸载',
    () {
      const service = SystemIntegrationService();
      expect(service.install().ok, isTrue);
      expect(service.status()['explorer'], isTrue);
      expect(service.status()['url_scheme'], isTrue);
      expect(service.install(enableContextMenu: false).ok, isTrue);
      expect(service.status()['explorer'], isFalse);
      expect(service.status()['url_scheme'], isTrue);
      expect(service.install().ok, isTrue);
      expect(service.uninstall().ok, isTrue);
      expect(service.status()['explorer'], isFalse);
      expect(service.status()['url_scheme'], isFalse);
    },
    skip: !Platform.isWindows,
  );
}
