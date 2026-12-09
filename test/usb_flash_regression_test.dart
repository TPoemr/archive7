import 'dart:convert';
import 'dart:io';

import 'package:archive7/core/usb/flash_mode.dart';
import 'package:archive7/core/usb/usb_device.dart';
import 'package:archive7/core/usb/usb_flash_service.dart';
import 'package:archive7/ui/views/usb_flash_wizard.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter_test/flutter_test.dart';
import 'package:xml/xml.dart';

void main() {
  const device = UsbDisk(
    device: '/dev/sdb',
    sizeBytes: 32 * 1024 * 1024 * 1024,
    removable: true,
  );

  group('USB 安全文案', () {
    test('说明 DBX 是 Ubuntu 等发行版共用的 Secure Boot 机制', () {
      expect(uefiSecurityExplanation, contains('DBX'));
      expect(uefiSecurityExplanation, contains('Ubuntu'));
      expect(uefiSecurityExplanation, contains('shim'));
      expect(uefiSecurityExplanation, contains('GRUB'));
    });
  });

  group('USB 向导写入入口', () {
    test('FreeDOS 和非引导盘无需镜像模式', () {
      expect(canStartFlashWrite(device, null, freedosMode: true), isTrue);
      expect(canStartFlashWrite(device, null, nonBootMode: true), isTrue);
    });

    test('普通镜像仍需检测结果和目标设备', () {
      const mode = FlashModeResult(mode: FlashWriteMode.ddImage);
      expect(canStartFlashWrite(device, mode), isTrue);
      expect(canStartFlashWrite(null, mode), isFalse);
      expect(canStartFlashWrite(device, null), isFalse);
    });
  });

  group('USB 取消生命周期', () {
    testWidgets('关闭已取消的向导不会提前删除取消标记', (tester) async {
      final token = FlashCancel();
      addTearDown(() {
        token.dispose();
        final marker = File(token.cancelFilePath);
        if (marker.existsSync()) marker.deleteSync();
      });

      token.cancel();
      token.dispose();

      expect(File(token.cancelFilePath).existsSync(), isTrue);
      await tester.pump(const Duration(seconds: 31));
      expect(File(token.cancelFilePath).existsSync(), isTrue);
      token.complete();
      expect(File(token.cancelFilePath).existsSync(), isFalse);
    });

    test('正常结束会清理未使用的取消标记', () {
      final token = FlashCancel();
      File(token.cancelFilePath).writeAsStringSync('stale');
      token.dispose();
      expect(File(token.cancelFilePath).existsSync(), isFalse);
    });
  });

  group('排除引导修补区间后的镜像校验', () {
    test('Dart 与 helper 对同一跳过区间计算一致摘要', () async {
      final tmp = await Directory.systemTemp.createTemp('a7_hash_range_');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final image = File('${tmp.path}/image.bin');
      final bytes = List<int>.generate(256, (i) => i);
      image.writeAsBytesSync(bytes);

      final expected = crypto.sha256
          .convert([...bytes.sublist(0, 16), ...bytes.sublist(80)]).toString();
      expect(
        await UsbFlashService.computeImageHash(image.path,
            skipOffset: 16, skipLength: 64),
        expected,
      );
      expect(
        await UsbFlashService.computeImageHash(image.path,
            skipOffset: 256, skipLength: 1),
        '',
      );

      final id = File('${tmp.path}/id');
      await id.writeAsString(
          '#!/bin/sh\nif [ "\$1" = "-u" ]; then echo 0; else exec /usr/bin/id "\$@"; fi\n');
      await Process.run('chmod', ['755', id.path]);
      final r = await Process.run(
        '${Directory.current.path}/tool/a7-flash-helper',
        ['test-hash', image.path, '${bytes.length}', '16', '64'],
        environment: {
          'PATH': '${tmp.path}:/usr/bin:/bin',
          'A7_FLASH_TEST': '1',
        },
        stdoutEncoding: utf8,
        stderrEncoding: utf8,
      );
      expect(r.exitCode, 0, reason: '${r.stderr}');
      expect('${r.stdout}'.trim(), expected);
    });

    test('非混合 ISO 修补后按未替换数据区读回校验', () async {
      final tmp = await Directory.systemTemp.createTemp('a7_patched_verify_');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final image = File('${tmp.path}/image.iso');
      image.writeAsBytesSync(List<int>.filled(128 * 1024, 0x5a));
      final disk = '${tmp.path}/disk.img';
      final grub = UsbFlashService.resolveGrubIsoAssets();
      expect(grub, isNotNull);
      final skipped = 512 + File(grub!.$2).lengthSync();
      final expected = await UsbFlashService.computeImageHash(image.path,
          skipLength: skipped);
      final hashFile = File('${tmp.path}/expected.sha')
        ..writeAsStringSync('$expected\n');
      final logFile = File('${tmp.path}/commands.log');
      final deleteSourceFlag = File('${tmp.path}/delete-source');
      final helper = File('${tmp.path}/fake-helper')
        ..writeAsStringSync('''#!/bin/bash
set -e
if [ "\${1:-}" = "--cancel-file" ]; then shift 2; fi
cmd="\$1"; shift
printf '%s %s\\n' "\$cmd" "\$*" >> "${logFile.path}"
case "\$cmd" in
  write-image)
    cp "\$1" "\$2"
    echo "IMAGE_SIZE \$(stat -c %s "\$1")"
    echo "WRITE_DONE rc=0" ;;
  iso-boot)
    printf 'A7PATCH' | dd of="\$1" bs=1 conv=notrunc status=none
    if [ -f "${deleteSourceFlag.path}" ]; then rm -f "${image.path}"; fi
    echo "BOOT_DONE" ;;
  verify-hash)
    [ "\$#" -eq 4 ]
    [ "\$3" = "0" ]
    [ "\$4" = "$skipped" ]
    cat "${hashFile.path}" ;;
  verify-grub)
    echo "GRUB_OK coreBytes=1024" ;;
  *) exit 9 ;;
esac
''');
      await Process.run('chmod', ['755', helper.path]);

      final result = await UsbFlashService.writeDdImage(
        device: UsbDisk(
          device: disk,
          sizeBytes: image.lengthSync(),
          removable: true,
        ),
        isoPath: image.path,
        onProgress: (_) {},
        config: FlashEngineConfig(
          helperPath: helper.path,
          usePkexec: false,
          validateFinalMedia: false,
        ),
        grubIsoFix: true,
      );

      expect(result.ok, isTrue, reason: result.message);
      expect(logFile.readAsStringSync(), contains('iso-boot'));
      expect(logFile.readAsLinesSync(),
          contains('verify-hash $disk ${image.lengthSync()} 0 $skipped'));
      expect(logFile.readAsLinesSync().last, startsWith('verify-grub '));

      deleteSourceFlag.writeAsStringSync('yes');
      final missingSource = await UsbFlashService.writeDdImage(
        device: UsbDisk(
          device: disk,
          sizeBytes: image.lengthSync(),
          removable: true,
        ),
        isoPath: image.path,
        onProgress: (_) {},
        config: FlashEngineConfig(
          helperPath: helper.path,
          usePkexec: false,
          validateFinalMedia: false,
        ),
        grubIsoFix: true,
      );
      expect(missingSource.ok, isFalse);
      expect(missingSource.message, contains('修补后读取镜像失败'));
    });

    test('DD 写后会执行最终 ISO 安全扫描', () async {
      final tmp = await Directory.systemTemp.createTemp('a7_final_scan_');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final image = File('${tmp.path}/invalid.iso')
        ..writeAsBytesSync(List<int>.filled(128 * 1024, 0x5a));
      final disk = '${tmp.path}/disk.img';
      final helper = File('${tmp.path}/fake-helper')
        ..writeAsStringSync('''#!/bin/bash
set -e
if [ "\${1:-}" = "--cancel-file" ]; then shift 2; fi
cmd="\$1"; shift
case "\$cmd" in
  write-image)
    cp "\$1" "\$2"
    echo "IMAGE_SIZE \$(stat -c %s "\$1")"
    echo "WRITE_DONE rc=0" ;;
  verify-hash)
    head -c "\$2" "\$1" | sha256sum | awk '{print \$1}' ;;
  *) exit 9 ;;
esac
''');
      await Process.run('chmod', ['755', helper.path]);
      final result = await UsbFlashService.writeDdImage(
        device: UsbDisk(
          device: disk,
          sizeBytes: image.lengthSync(),
          removable: true,
        ),
        isoPath: image.path,
        onProgress: (_) {},
        config: FlashEngineConfig(helperPath: helper.path, usePkexec: false),
      );
      expect(result.ok, isFalse);
      expect(result.message, contains('最终介质安全扫描'));
    });

    test('DD 读回校验阶段取消后返回已取消', () async {
      final tmp = await Directory.systemTemp.createTemp('a7_verify_cancel_');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final image = File('${tmp.path}/image.iso')
        ..writeAsBytesSync(List<int>.filled(128 * 1024, 0x5a));
      final disk = '${tmp.path}/disk.img';
      final helper = File('${tmp.path}/fake-helper')
        ..writeAsStringSync('''#!/bin/bash
set -e
if [ "\${1:-}" = "--cancel-file" ]; then shift 2; fi
cmd="\$1"; shift
case "\$cmd" in
  write-image)
    cp "\$1" "\$2"
    echo "IMAGE_SIZE \$(stat -c %s "\$1")"
    echo "WRITE_DONE rc=0" ;;
  verify-hash)
    exec sleep 5 ;;
  *) exit 9 ;;
esac
''');
      await Process.run('chmod', ['755', helper.path]);
      final token = FlashCancel();
      addTearDown(token.complete);
      var scheduled = false;

      final result = await UsbFlashService.writeDdImage(
        device: UsbDisk(
          device: disk,
          sizeBytes: image.lengthSync(),
          removable: true,
        ),
        isoPath: image.path,
        onProgress: (progress) {
          if (progress.stage == FlashStage.verifying && !scheduled) {
            scheduled = true;
            Future<void>.delayed(
                const Duration(milliseconds: 100), token.cancel);
          }
        },
        config: FlashEngineConfig(
          helperPath: helper.path,
          usePkexec: false,
          validateFinalMedia: false,
        ),
        cancelToken: token,
      );

      expect(scheduled, isTrue);
      expect(result.cancelled, isTrue, reason: result.message);
    });
  }, skip: !Platform.isLinux);

  group('写前空间与设备身份预检', () {
    test('缺少序列号或目标容量不足时在写入前拒绝', () async {
      const noSerial = UsbDisk(
        device: '/dev/sdb',
        sizeBytes: 8 * 1024 * 1024 * 1024,
        removable: true,
      );
      const serial = UsbDisk(
        device: '/dev/sdb',
        serial: 'TEST123',
        sizeBytes: 8 * 1024 * 1024 * 1024,
        removable: true,
      );
      const config = FlashEngineConfig(usePkexec: false);
      final missing = await UsbFlashService.preflightWrite(
        device: noSerial,
        config: config,
      );
      final tooSmall = await UsbFlashService.preflightWrite(
        device: serial,
        config: config,
        requiredTargetBytes: 16 * 1024 * 1024 * 1024,
      );
      expect(missing.ok, isFalse);
      expect(missing.message, contains('序列号'));
      expect(tooSmall.ok, isFalse);
      expect(tooSmall.message, contains('容量不足'));
    });

    test('预检与整盘容量验证强制注入设备身份', () async {
      final tmp = await Directory.systemTemp.createTemp('a7_identity_inject_');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final log = File('${tmp.path}/args.log');
      final helper = File('${tmp.path}/fake-helper')
        ..writeAsStringSync('''#!/bin/sh
printf '%s\\n' "\$@" > "${log.path}"
for arg in "\$@"; do
  case "\$arg" in
    preflight) echo PREFLIGHT_OK; exit 0 ;;
    verify-cap) echo 'CAP_DONE rc=0 badBytes=0'; exit 0 ;;
  esac
done
exit 9
''');
      await Process.run('chmod', ['755', helper.path]);
      const device = UsbDisk(
        device: '/dev/sdb',
        serial: 'TEST123',
        sizeBytes: 8 * 1024 * 1024 * 1024,
        removable: true,
      );
      final config = FlashEngineConfig(
        helperPath: helper.path,
        usePkexec: false,
      );
      final preflight = await UsbFlashService.preflightWrite(
        device: device,
        config: config,
      );
      expect(preflight.ok, isTrue, reason: preflight.message);
      expect(
          log.readAsLinesSync(), containsAll(['--expect-device', 'TEST123']));
      log.writeAsStringSync('');
      final capacity = await UsbFlashService.verifyCapacity(
        device: device,
        onProgress: (_) {},
        config: config,
      );
      expect(capacity?.ok, isTrue);
      expect(
          log.readAsLinesSync(), containsAll(['--expect-device', 'TEST123']));
    }, skip: !Platform.isLinux);
  });

  group('polkit 绑定', () {
    test('生产 helper 挂载白名单不包含临时目录', () {
      expect(const FlashEngineConfig().allowedMountPrefixes,
          isNot(contains('/tmp/a7usb.')));
    });

    test('action 绑定系统包安装的 helper 路径', () {
      final document = XmlDocument.parse(
        File('packaging/polkit/com.archive7.usbflash.policy')
            .readAsStringSync(),
      );
      final annotation = document.findAllElements('annotate').singleWhere(
            (node) =>
                node.getAttribute('key') ==
                'org.freedesktop.policykit.exec.path',
          );
      expect(annotation.innerText,
          '/usr/lib/archive7/resources/tools/bin/a7-flash-helper');
    });
  }, skip: !Platform.isLinux);

  group('helper 设备路径', () {
    late Directory tmp;
    late String helper;

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('a7_helper_policy_');
      helper = '${Directory.current.path}/tool/a7-flash-helper';
      final id = File('${tmp.path}/id');
      await id.writeAsString('''#!/bin/sh
if [ "\$1" = "-u" ]; then echo 0; else exec /usr/bin/id "\$@"; fi
''');
      final lsblk = File('${tmp.path}/lsblk');
      await lsblk.writeAsString('''#!/bin/sh
printf '%s\\n' "\${A7_TEST_LSBLK:-}"
''');
      final blockdev = File('${tmp.path}/blockdev');
      await blockdev.writeAsString('''#!/bin/sh
case "\$1" in
  --getsize64) echo 32000000000 ;;
  --getss) echo 512 ;;
  *) exit 9 ;;
esac
''');
      await Process.run('chmod', ['755', id.path, lsblk.path, blockdev.path]);
    });

    tearDown(() {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });

    Future<ProcessResult> run(List<String> args,
            {String listing = '', List<String> prefix = const []}) =>
        Process.run(
          helper,
          [...prefix, ...args],
          environment: {
            'PATH': '${tmp.path}:/usr/bin:/bin',
            'LANG': 'C',
            'A7_FLASH_TEST': '1',
            'A7_HELPER_TEST': '1',
            'A7_TEST_LSBLK': listing,
          },
          stdoutEncoding: utf8,
          stderrEncoding: utf8,
        );

    test('FreeDOS 与非引导盘在取消标记存在时拒绝继续', () async {
      final marker = File('${tmp.path}/cancel.marker')
        ..writeAsStringSync('CANCEL');
      final prefix = ['--cancel-file', marker.path];
      final format = await run(
        ['format-disk', '/dev/sdz', 'fat32', 'mbr', 'A7USB', '4', '1'],
        prefix: prefix,
      );
      final freedos = await run(
        [
          'freedos',
          '/dev/sdz',
          '/tmp/bs',
          '/tmp/kernel',
          '/tmp/command',
          '/tmp/boot',
          '/tmp/core'
        ],
        prefix: prefix,
      );
      expect(format.exitCode, 130);
      expect(format.stdout, contains('CANCELLED'));
      expect(freedos.exitCode, 130);
      expect(freedos.stdout, contains('CANCELLED'));
    });

    test('取消标记会终止可取消的写盘子进程', () async {
      final image = File('${tmp.path}/source.img')
        ..writeAsBytesSync(List<int>.filled(16 * 1024 * 1024, 0x5a));
      final marker = File('${tmp.path}/cancel.marker')
        ..writeAsStringSync('CANCEL');
      final r = await run(
        ['test-write', image.path, '${tmp.path}/output.img'],
        prefix: ['--cancel-file', marker.path],
      );
      expect(r.exitCode, 130);
      expect(r.stdout, contains('CANCELLED'));
    });

    test('统一监视进程能取消未单独包装的同步命令', () async {
      final marker = File('${tmp.path}/cancel.marker');
      final proc = await Process.start(
        helper,
        ['--cancel-file', marker.path, 'test-sync-command'],
        environment: {
          'PATH': '${tmp.path}:/usr/bin:/bin',
          'A7_FLASH_TEST': '1',
        },
      );
      final output = proc.stdout.transform(utf8.decoder).join();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      marker.writeAsStringSync('CANCEL');
      final code = await proc.exitCode
          .timeout(const Duration(seconds: 15), onTimeout: () => -999);
      expect(code, 130);
      expect(await output, contains('CANCELLED'));
      expect(await output, isNot(contains('SYNC_DONE')));
    });

    test('校验读取过程中收到取消会立即终止', () async {
      final image = File('${tmp.path}/image.img')
        ..writeAsBytesSync(List<int>.filled(128 * 1024, 0x5a));
      final slowDd = File('${tmp.path}/dd')
        ..writeAsStringSync('#!/bin/sh\nexec sleep 5\n');
      await Process.run('chmod', ['755', slowDd.path]);
      final marker = File('${tmp.path}/cancel.marker');
      final proc = await Process.start(
        helper,
        ['--cancel-file', marker.path, 'test-hash', image.path, '131072'],
        environment: {
          'PATH': '${tmp.path}:/usr/bin:/bin',
          'LANG': 'C',
          'A7_FLASH_TEST': '1',
        },
      );
      final output = proc.stdout.transform(utf8.decoder).join();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      marker.writeAsStringSync('CANCEL');
      final code = await proc.exitCode
          .timeout(const Duration(seconds: 20), onTimeout: () => -999);
      expect(code, 130);
      expect(await output, contains('CANCELLED'));
    });

    test('root 端复核序列号、容量与逻辑扇区', () async {
      final prefix = [
        '--expect-device',
        '/dev/sdb',
        'TEST123',
        '32000000000',
        '512'
      ];
      final ok = await run(['test-device-identity', '/dev/sdb'],
          prefix: prefix, listing: 'TEST123');
      final changed = await run(['test-device-identity', '/dev/sdb'],
          prefix: prefix, listing: 'OTHER456');
      expect(ok.exitCode, 0, reason: '${ok.stderr}');
      expect(ok.stdout, contains('IDENTITY_OK'));
      expect(changed.exitCode, isNot(0));
      expect(changed.stderr, contains('序列号已变化'));
    });

    test('关键文件与路径穿越校验', () async {
      final mp = await Directory.systemTemp.createTemp('a7usb.verify_');
      addTearDown(() => mp.deleteSync(recursive: true));
      File('${mp.path}/bootx64.efi').writeAsBytesSync([1, 2, 3]);
      final ok = await run(['verify-files', mp.path, 'bootx64.efi']);
      final missing = await run(['verify-files', mp.path, 'missing.efi']);
      final traversal = await run(['verify-files', mp.path, '../secret']);
      expect(ok.exitCode, 0, reason: '${ok.stderr}');
      expect(ok.stdout, contains('FILES_OK'));
      expect(missing.exitCode, isNot(0));
      expect(traversal.exitCode, isNot(0));
      expect(traversal.stderr, contains('非法验证路径'));
    });

    test('GRUB MBR 前缀与 core 字节校验', () async {
      final boot = File('${tmp.path}/boot.img')
        ..writeAsBytesSync(List<int>.filled(512, 0x11));
      final core = File('${tmp.path}/core.img')
        ..writeAsBytesSync(List<int>.filled(1024, 0x22));
      final disk = File('${tmp.path}/disk.img')
        ..writeAsBytesSync(List<int>.filled(4096, 0));
      final random = File(disk.path).openSync(mode: FileMode.writeOnly);
      random.writeFromSync(boot.readAsBytesSync().sublist(0, 446));
      random.setPositionSync(510);
      random.writeFromSync([0x55, 0xaa]);
      random.setPositionSync(512);
      random.writeFromSync(core.readAsBytesSync());
      random.closeSync();
      final ok = await run(['verify-grub', disk.path, boot.path, core.path]);
      expect(ok.exitCode, 0, reason: '${ok.stderr}');
      expect(ok.stdout, contains('GRUB_OK'));
      final changed = File(core.path).openSync(mode: FileMode.writeOnly);
      changed.setPositionSync(10);
      changed.writeFromSync([0x33]);
      changed.closeSync();
      final corrupt =
          await run(['verify-grub', disk.path, boot.path, core.path]);
      expect(corrupt.exitCode, isNot(0));
      expect(corrupt.stderr, contains('core.img 校验失败'));
    });

    test('SFD 文件系统超级块校验', () async {
      final disk = File('${tmp.path}/data.img');
      await Process.run('truncate', ['-s', '32M', disk.path]);
      final mkfs = await Process.run('mkfs.ext4', ['-q', '-F', disk.path]);
      expect(mkfs.exitCode, 0, reason: '${mkfs.stderr}');
      final ok = await run(['verify-layout', disk.path, 'sfd', 'ext4', '0']);
      expect(ok.exitCode, 0, reason: '${ok.stderr}');
      expect(ok.stdout, contains('LAYOUT_OK'));
    });

    test('MBR 分区表与 ext4 超级块组合校验', () async {
      final disk = File('${tmp.path}/mbr.img');
      final part = File('${tmp.path}/part.img');
      await Process.run('truncate', ['-s', '64M', disk.path]);
      await Process.run('truncate', ['-s', '32M', part.path]);
      final mkfs = await Process.run('mkfs.ext4', ['-q', '-F', part.path]);
      expect(mkfs.exitCode, 0, reason: '${mkfs.stderr}');
      final partition = await Process.run('bash', [
        '-c',
        "printf 'label: dos\\nstart=2048, size=65536, type=83\\n' | sfdisk -q '${disk.path}'",
      ]);
      expect(partition.exitCode, 0, reason: '${partition.stderr}');
      final ok = await run(['verify-layout', disk.path, 'mbr', 'ext4', '1'],
          listing: 'mbr.img ${disk.path}\nmbr.img1 ${part.path}');
      expect(ok.exitCode, 0, reason: '${ok.stderr}');
      expect(ok.stdout, contains('LAYOUT_OK'));
    });

    test('NBD 仅在显式授权时进入设备白名单', () async {
      expect((await run(['test-device-policy', '/dev/sdb'])).exitCode, 0);
      expect((await run(['test-device-policy', '/dev/nbd0'])).exitCode, 65);
      expect((await run(['test-device-policy', '/dev/nbd0', '1'])).exitCode, 0);
      expect(
          (await run(['test-device-policy', '/dev/nbd0p1', '1'])).exitCode, 0);
      expect(
          (await run(['test-device-policy', '/dev/sda1', '1'])).exitCode, 65);
    });

    test('NVMe 第一分区不会误选整盘', () async {
      final r = await run(
        ['test-first-partition', '/dev/nvme0n1'],
        listing: 'nvme0n1 /dev/nvme0n1\nnvme0n1p1 /dev/nvme0n1p1',
      );
      expect(r.exitCode, 0, reason: '${r.stderr}');
      expect('${r.stdout}'.trim(), '/dev/nvme0n1p1');
    });

    test('NVMe 分区节点尚未出现时回退到 p1 命名', () async {
      final r = await run(['test-first-partition', '/dev/nvme0n1'],
          listing: 'nvme0n1 /dev/nvme0n1');
      expect(r.exitCode, 0, reason: '${r.stderr}');
      expect('${r.stdout}'.trim(), '/dev/nvme0n1p1');
    });

    test('SD 与 MMC 仍按各自分区命名选择', () async {
      final sd = await run(['test-first-partition', '/dev/sdb'],
          listing: 'sdb /dev/sdb\nsdb1 /dev/sdb1');
      final mmc = await run(['test-first-partition', '/dev/mmcblk0'],
          listing: 'mmcblk0 /dev/mmcblk0\nmmcblk0p1 /dev/mmcblk0p1');
      expect('${sd.stdout}'.trim(), '/dev/sdb1');
      expect('${mmc.stdout}'.trim(), '/dev/mmcblk0p1');
    });
  }, skip: !Platform.isLinux);
}
