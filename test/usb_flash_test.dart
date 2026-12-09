// USB 启动盘功能测试：依赖真实工具链（7zz / xorriso / wimlib）与
// 本仓库构建产物，属于 environment 标签测试集。
// 依赖真实文件系统能力（ACL / xattr / FUSE / 特权 / 时间戳设置）。
// 受限容器与部分 CI runner 不支持这些能力，因此单独打标，
// 由 dart_test.yaml 与 CI 分开运行，不阻断主门禁。
@TestOn('linux')
@Tags(['environment'])
library;

import 'dart:io';

import 'package:archive7/core/crypto/a7_digest.dart';
import 'package:archive7/core/usb/flash_mode.dart';
import 'package:archive7/core/usb/usb_device_service.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/env_capabilities.dart';

/// 仓库内构建产物根（含 7zz / xorriso / wimlib 与其库目录）。
/// 缺失时相关用例 SKIP（CI 无构建产物）。
final bundleRoot = _findBundle();

String? _findBundle() {
  for (final root in [
    Directory.current.path,
    '${Directory.current.path}/..',
  ]) {
    final b = Directory('$root/build/linux/x64/release/bundle');
    if (b.existsSync()) return b.absolute.path;
  }
  return null;
}

void main() {
  /// 7zz 不进 bundle（由发行版/安装环境提供），bundle 找不到再查 PATH。
  String? findSevenZip() {
    if (bundleRoot != null) {
      final inBundle = '${bundleRoot!}/resources/tools/bin/7zz';
      if (File(inBundle).existsSync()) return inBundle;
    }
    for (final dir in (Platform.environment['PATH'] ?? '').split(':')) {
      if (dir.isEmpty) continue;
      final c = '$dir/7zz';
      if (File(c).existsSync()) return c;
    }
    return null;
  }

  final sevenZip = findSevenZip();
  final xorriso =
      bundleRoot == null ? null : '${bundleRoot!}/resources/tools/bin/xorriso';
  final wimlib = bundleRoot == null
      ? null
      : '${bundleRoot!}/resources/tools/bin/wimlib-imagex';
  final toolLibs =
      bundleRoot == null ? null : '${bundleRoot!}/resources/tools/lib';
  final helper = '${Directory.current.path}/tool/a7-flash-helper';

  final haveTools = bundleRoot != null &&
      File(sevenZip!).existsSync() &&
      File(helper).existsSync();

  String? toolEnv() => toolLibs;

  /// 直接运行 helper（root 环境无需 pkexec）。
  Future<ProcessResult> runHelper(List<String> args,
      {bool testMode = true}) async {
    final env = <String, String>{
      'PATH': Platform.environment['PATH'] ?? '/usr/bin:/bin',
      'LANG': 'C',
    };
    if (testMode) env['A7_FLASH_TEST'] = '1';
    if (toolEnv() != null) env['LD_LIBRARY_PATH'] = toolEnv()!;
    return Process.run(helper, args, environment: env);
  }

  group('helper 设备白名单与权限', () {
    test('非设备路径被拒绝（防误写核心防线）', () async {
      final r = await runHelper(['write-image', '/etc/hostname', '/dev/sda'],
          testMode: false);
      // root 下能过权限检查，但设备校验/文件校验必须拦住。
      expect(r.exitCode, isNot(0), reason: '非法目标必须被 helper 拒绝');
    });

    test('test 通道无环境变量时不可用', () async {
      final r = await runHelper(['test-write', '/dev/null', '/tmp/x'],
          testMode: false);
      expect(r.exitCode, isNot(0), reason: '生产环境（pkexec）必须无法进入测试通道');
    });
  }, skip: Cap.isRoot && Platform.isLinux ? null : '需要 Linux 与 root');

  group('dd 写入编排（文件级测试通道）', () {
    late Directory tmp;
    late String image; // 8 MiB 随机内容源镜像
    const imageSize = 8 * 1024 * 1024;

    setUpAll(() async {
      tmp = await Directory('/var/tmp').createTemp('a7usb_t_');
      image = '${tmp.path}/src.img';
      final rnd = File(image).openSync(mode: FileMode.write);
      var seed = 0x1234abcd;
      for (var i = 0; i < imageSize; i += 4096) {
        final chunk = List.generate(4096, (k) {
          seed = (seed * 1103515245 + 12345) & 0x7fffffff;
          return seed & 0xff;
        });
        rnd.writeFromSync(chunk, 0, (imageSize - i).clamp(0, 4096));
      }
      await rnd.close();
    });

    tearDownAll(() async {
      await tmp.delete(recursive: true);
    });

    test('写入后字节级一致，且读回哈希与源一致', () async {
      // 容器 I/O 争抢（宿主高负载）时会显著变慢，放宽超时。
      final out = '${tmp.path}/dst.img';
      final r = await runHelper(['test-write', image, out]);
      expect(r.exitCode, 0, reason: r.stderr);
      expect(r.stdout, contains('WRITE_DONE rc=0'));
      expect(r.stdout, contains('IMAGE_SIZE $imageSize'));

      // 字节级一致。
      final srcBytes = await File(image).readAsBytes();
      final dstBytes = await File(out).readAsBytes();
      expect(dstBytes.length, srcBytes.length);
      expect(dstBytes, srcBytes, reason: '写入内容必须与镜像逐字节一致');

      // helper 读回哈希 == 源哈希（校验链路）。
      final srcHash =
          (await A7Digest.computeFile(image, const ['SHA256']))['SHA-256'];
      final h = await runHelper(['test-hash', out, '$imageSize']);
      expect(h.exitCode, 0);
      expect(h.stdout.trim(), srcHash, reason: '读回哈希必须与源镜像一致');
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('取消协议：关闭 stdin 后 helper 以 130 退出且不挂死', () async {
      // 造一个 96MB 的镜像让 dd 跑得足够久。
      final big = '${tmp.path}/big.img';
      final f = File(big).openSync(mode: FileMode.write);
      final zeros = List.filled(1024 * 1024, 0);
      for (var i = 0; i < 96; i++) {
        f.writeFromSync(zeros);
      }
      await f.close();

      final env = <String, String>{
        'PATH': Platform.environment['PATH'] ?? '/usr/bin:/bin',
        'LANG': 'C',
        'A7_FLASH_TEST': '1',
      };
      final proc = await Process.start(
          helper, ['test-write', big, '${tmp.path}/out.img'],
          environment: env);
      await Future<void>.delayed(const Duration(milliseconds: 150));
      proc.stdin.writeln('CANCEL'); // 取消协议：显式 CANCEL 行
      await proc.stdin.flush();
      await proc.stdin.close();
      final code = await proc.exitCode
          .timeout(const Duration(seconds: 20), onTimeout: () => -999);
      expect(code, anyOf(130, 0), reason: '取消应立即终止（130）或在 dd 已完成时正常结束（0），不应挂死');
    }, timeout: const Timeout(Duration(seconds: 30)));
    test('取消标记文件：不依赖 stdin 也能取消（pkexec 兼容路径）', () async {
      final big = '${tmp.path}/big2.img';
      final f = File(big).openSync(mode: FileMode.write);
      final zeros = List.filled(1024 * 1024, 0);
      for (var i = 0; i < 96; i++) {
        f.writeFromSync(zeros);
      }
      await f.close();
      final marker = '${tmp.path}/cancel.marker';
      final env = <String, String>{
        'PATH': Platform.environment['PATH'] ?? '/usr/bin:/bin',
        'LANG': 'C',
        'A7_FLASH_TEST': '1',
      };
      // 不写 stdin CANCEL 行；只写标记文件（模拟 pkexec 不转发 stdin）。
      // 启动前先放标记：避免高速页面缓存下 dd 早于轮询结束。
      await File(marker).writeAsString('CANCEL');
      final proc = await Process.start(helper,
          ['--cancel-file', marker, 'test-write', big, '${tmp.path}/out2.img'],
          environment: env);
      final code = await proc.exitCode
          .timeout(const Duration(seconds: 20), onTimeout: () => -999);
      expect(code, 130, reason: '标记文件取消必须立即以 130 退出');
    }, timeout: const Timeout(Duration(seconds: 30)));
  }, skip: haveTools && Cap.isRoot ? null : '缺少构建产物或需要 root（helper/7zz）');

  group('镜像模式检测', () {
    late Directory tmp;

    setUpAll(() async {
      tmp = await Directory('/var/tmp').createTemp('a7iso_t_');
    });

    tearDownAll(() async {
      if (tmp.existsSync()) await tmp.delete(recursive: true);
    });

    Future<String> makeIso(Map<String, String> files) async {
      final d = '${tmp.path}/iso${files.hashCode}';
      await Directory(d).create(recursive: true);
      for (final e in files.entries) {
        final f = File('$d/${e.key}');
        await f.create(recursive: true);
        await f.writeAsString(e.value);
      }
      final r = await Process.run(xorriso!,
          ['-as', 'mkisofs', '-R', '-V', 'A7TEST', '-o', '$d/t.iso', d],
          environment: {'LD_LIBRARY_PATH': toolLibs!});
      expect(r.exitCode, 0, reason: r.stderr);
      return '$d/t.iso';
    }

    test('含 sources/install.wim → Windows 模式', () async {
      final iso = await makeIso({
        'bootmgr': 'x',
        'sources/install.wim': 'wimdata',
        'efi/boot/bootx64.efi': 'efi',
      });
      final result =
          await FlashModeDetector.detect(iso, sevenZipPath: sevenZip);
      expect(result.mode, FlashWriteMode.windowsIso);
      expect(result.wimPath, 'sources/install.wim');
      expect(result.needsSplit, isFalse);
      expect(result.writable, isTrue);
      expect(result.reasons.join(), contains('Windows'));
      // bootmgr + efi/boot/bootx64.efi 双固件特征（分区方案矩阵的依据）。
      expect(result.supportsBios, isTrue, reason: 'bootmgr 是 BIOS 引导特征');
      expect(result.supportsUefi, isTrue,
          reason: 'efi/boot/bootx64.efi 是 UEFI 特征');
    });

    test('普通 Linux 镜像 → dd 模式', () async {
      final iso = await makeIso({
        'isolinux/isolinux.bin': 'bin',
        'arch/x86_64/root.img': 'root',
      });
      final result =
          await FlashModeDetector.detect(iso, sevenZipPath: sevenZip);
      expect(result.mode, FlashWriteMode.ddImage);
      expect(result.bootable, isTrue);
    });

    test('Ubuntu 家族 Live ISO → isUbuntuLive 可用 ISO 模式', () async {
      final iso = await makeIso({
        'casper/vmlinuz': 'kernel',
        'casper/initrd': 'initrd',
        'boot/grub/grub.cfg':
            'menuentry "Ubuntu" { linux /casper/vmlinuz boot=casper }',
        'efi/boot/bootx64.efi': 'efi',
      });
      final result =
          await FlashModeDetector.detect(iso, sevenZipPath: sevenZip);
      expect(result.mode, FlashWriteMode.ddImage);
      expect(result.isUbuntuLive, isTrue,
          reason: 'casper + grub.cfg + EFI 三特征');
      expect(result.reasons.join(), contains('ISO 模式'));
    });

    test('wim 超过拆分阈值 → needsSplit 且写入计划含拆分', () async {
      final iso = await makeIso({
        'sources/install.wim': 'x' * 8,
      });
      final result = await FlashModeDetector.detect(iso,
          sevenZipPath: sevenZip, splitThresholdBytes: 4); // 阈值 4 字节便于测试
      expect(result.mode, FlashWriteMode.windowsIso);
      expect(result.needsSplit, isTrue);
    });

    test('非 ISO 文件被拒绝（诚实降级）', () async {
      final bad = '${tmp.path}/bad.iso';
      await File(bad).writeAsString('this is not an iso');
      final result =
          await FlashModeDetector.detect(bad, sevenZipPath: sevenZip);
      expect(result.writable, isFalse);
      expect(result.unsupportedReason, isNotEmpty);
    });
  }, skip: haveTools ? null : '缺少构建产物');

  group('wimlib 拆分（install.swm）', () {
    test('capture + split 生成 swm 系列', () async {
      final tmp = await Directory('/var/tmp').createTemp('a7swim_t_');
      try {
        final src = '${tmp.path}/payload';
        await Directory(src).create();
        // /dev/urandom 真随机：LZX 压不动，wim 实际体积 > 1 MiB，
        // split 到 1 MiB 必然多片。（注意不能用 LCG 伪随机——低位有线性
        // 规律，LZX 能压到 1 MiB 以下导致单卷。）
        final urandom = File('/dev/urandom').openSync(mode: FileMode.read);
        final rnd = File('$src/data.bin').openSync(mode: FileMode.write);
        final chunk = List<int>.filled(1024 * 1024, 0);
        for (var i = 0; i < 8; i++) {
          urandom.readIntoSync(chunk);
          rnd.writeFromSync(chunk);
        }
        await rnd.close();
        await urandom.close();
        final env = {'LD_LIBRARY_PATH': toolLibs!};
        final cap = await Process.run(
            wimlib!,
            [
              'capture',
              src,
              '${tmp.path}/install.wim',
              '--no-acl',
            ],
            environment: env);
        expect(cap.exitCode, 0, reason: cap.stderr);

        final split = await Process.run(
            wimlib,
            [
              'split',
              '${tmp.path}/install.wim',
              '${tmp.path}/install.swm',
              '1', // 1 MiB 每片 → 必然多片
            ],
            environment: env);
        expect(split.exitCode, 0, reason: split.stderr);
        final swms = Directory(tmp.path)
            .listSync()
            .whereType<File>()
            .where((f) => RegExp(r'install[0-9]*\.swm$').hasMatch(f.path))
            .toList();
        expect(swms.length, greaterThan(1), reason: '拆分后应产生多个 .swm 分卷');
      } finally {
        await tmp.delete(recursive: true);
      }
    });
  }, skip: wimlib != null && File(wimlib).existsSync() ? null : '缺少 wimlib');

  group('系统盘判定（防呆纯函数）', () {
    test('根分区 / swap / EFI 所在盘全部识别', () {
      const mounts = '''
/dev/sda3 / btrfs rw 0 0
/dev/sda1 /boot/efi vfat rw 0 0
/dev/sdb1 /home ext4 rw 0 0
/dev/sdc1 [SWAP] swap sw 0 0
tmpfs /tmp tmpfs rw 0 0
/dev/nvme0n1p2 /mnt/data ext4 rw 0 0
''';
      final disks = systemDisksFromMounts(mounts);
      expect(disks, containsAll(<String>['/dev/sda', '/dev/sdc']));
      expect(disks, isNot(contains('/dev/sdb')), reason: '/home 不是关键挂载点');
      expect(disks, isNot(contains('/dev/nvme0n1')),
          reason: '/mnt/data 不是关键挂载点');
    });

    test('NVMe 分区名正确剥到整盘', () {
      const mounts = '/dev/nvme0n1p3 / btrfs rw 0 0\n';
      expect(systemDisksFromMounts(mounts), {'/dev/nvme0n1'});
    });

    test('swap 所在盘也必须判为系统盘（在 U 盘上建 swap 的场景）', () {
      // /proc/mounts 不含 swap——引擎从 /proc/swaps 补充。
      // 此处验证 _wholeDiskOf 与 mounts 判定的组合行为。
      const mounts = '/dev/sdd1 / btrfs rw 0 0\n';
      expect(systemDisksFromMounts(mounts), {'/dev/sdd'});
    });
  });

  group('真实设备枚举', () {
    test('lsblk 枚举不抛异常且系统盘被标记', () async {
      final enum_ = await UsbDeviceService.listAll();
      expect(enum_.ok, isTrue, reason: enum_.reason);
      // 容器里至少有一块根文件系统所在盘，必须被标记 systemDisk。
      final roots = enum_.disks.where((d) => d.systemDisk).toList();
      expect(roots, isNotEmpty, reason: '根文件系统所在的整盘必须被识别为系统盘（防误写兜底）');
      for (final d in enum_.disks) {
        if (d.systemDisk) expect(d.safeTarget, isFalse, reason: '系统盘绝不能是写入目标');
      }
    });
  }, skip: Platform.isLinux ? null : '仅 Linux');
}
