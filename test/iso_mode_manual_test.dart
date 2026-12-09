import 'dart:convert';
import 'dart:io';

import 'package:archive7/core/usb/flash_mode.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/env_capabilities.dart';

/// 手动 ISO 模式（Rufus 允许对未知 ISO 手选 ISO/DD）的判定与 helper 行为。
///
/// 覆盖两层：
/// - 纯函数 `detectIsoModeSupport`：能否解包重建引导链；
/// - helper 的 `iso-stage1` / `iso-copy` 在 `flavor=none` 下的真实行为，
///   包括 GRUB 配置归一与「不注入持久化参数」。
void main() {
  group('ISO 模式可用性判定', () {
    test('boot/grub/grub.cfg：可用（Ubuntu/Debian 同款布局）', () {
      final r = FlashModeDetector.detectIsoModeSupport([
        ('boot/grub/grub.cfg', 1024),
        ('casper/vmlinuz', 2048),
      ]);
      expect(r.available, isTrue);
      expect(r.grubConfig, 'boot/grub/grub.cfg');
      expect(r.blockReason, isEmpty);
    });

    test('boot/grub2/grub.cfg：可用（Fedora / openSUSE 布局）', () {
      final r = FlashModeDetector.detectIsoModeSupport([
        ('boot/grub2/grub.cfg', 1024),
        ('LiveOS/squashfs.img', 2000000000),
      ]);
      expect(r.available, isTrue);
      expect(r.grubConfig, 'boot/grub2/grub.cfg');
    });

    test('大写 EFI/BOOT/grub.cfg：大小写与反斜杠归一后可用', () {
      final r = FlashModeDetector.detectIsoModeSupport([
        (r'EFI\BOOT\grub.cfg', 1024),
      ]);
      expect(r.available, isTrue);
      expect(r.grubConfig, 'efi/boot/grub.cfg');
    });

    test('没有 GRUB 配置：不可用，并指向 DD 模式', () {
      final r = FlashModeDetector.detectIsoModeSupport([
        ('isolinux/isolinux.cfg', 1024),
        ('images/efiboot.img', 2048),
      ]);
      expect(r.available, isFalse);
      expect(r.grubConfig, isNull);
      expect(r.blockReason, contains('DD'));
    });

    test('含超过 4GiB 单文件：不可用（FAT32 单文件上限）', () {
      final r = FlashModeDetector.detectIsoModeSupport([
        ('boot/grub/grub.cfg', 1024),
        ('LiveOS/squashfs.img', 0x100000000),
      ]);
      expect(r.available, isFalse);
      expect(r.blockReason, contains('4GB'));
    });

    test('FlashModeResult 默认不允许 ISO 模式（Windows 路线不受影响）', () {
      const r = FlashModeResult(mode: FlashWriteMode.windowsIso);
      expect(r.isoModeAvailable, isFalse);
      expect(r.isoModeBlockReason, isEmpty);
      expect(r.isoGrubConfig, isNull);
    });
  });

  // helper 启动即校验 `id -u == 0`（exit 71）。容器内以普通用户跑时
  // 这些用例无法执行，按既有约定 SKIP 而不是制造假失败。
  group('helper：手动 ISO 模式参数校验', () {
    late String helper;

    setUp(() {
      helper = '${Directory.current.path}/tool/a7-flash-helper';
    });

    Future<ProcessResult> run(List<String> args) => Process.run(
          helper,
          args,
          environment: <String, String>{
            'PATH': Platform.environment['PATH'] ?? '/usr/bin:/bin',
            'LANG': 'C',
            'A7_HELPER_TEST': '1',
          },
          stdoutEncoding: utf8,
          stderrEncoding: utf8,
        );

    test('flavor=none 且持久化 > 0：明确拒绝', () async {
      final r = await run(
          ['iso-stage1', '/dev/sdz', '4096', 'A7USB', '1', 'mbr', 'none']);
      expect(r.exitCode, isNot(0));
      expect('${r.stderr}', contains('手动 ISO 模式不支持持久化分区'));
    });

    test('flavor=none 且持久化 = 0：通过参数校验后才检查设备', () async {
      final r =
          await run(['iso-stage1', '/dev/sdz', '0', 'A7USB', '1', 'mbr', 'none']);
      expect(r.exitCode, isNot(0));
      // 走到 check_device 说明校验链已放行（不存在的设备在此被拒）。
      expect('${r.stderr}', contains('拒绝不存在的块设备'));
    });

    test('Ubuntu 风味仍要求持久化 ≥ 512 MiB', () async {
      final r = await run(
          ['iso-stage1', '/dev/sdz', '0', 'A7USB', '1', 'mbr', 'ubuntu']);
      expect(r.exitCode, isNot(0));
      expect('${r.stderr}', contains('512-131072'));
    });

    test('非法风味被拒绝', () async {
      final r = await run(
          ['iso-stage1', '/dev/sdz', '0', 'A7USB', '1', 'mbr', 'gentoo']);
      expect(r.exitCode, isNot(0));
      expect('${r.stderr}', contains('非法 Live 风味'));
    });
  }, skip: Cap.isRoot ? null : 'helper 需要 root（容器内为普通用户，exit 71）');

  group('helper：iso-copy 的 flavor=none 行为', () {
    late Directory tmp;
    late String helper;
    late String iso;
    late String mp;
    late String sevenZip;
    late Directory fixture;

    setUp(() async {
      tmp = await Directory('/tmp').createTemp('a7usb.manual_');
      mp = '${tmp.path}/a7usb.mp';
      await Directory(mp).create(recursive: true);
      iso = '${tmp.path}/unknown.iso';
      await File(iso).writeAsString('fake iso');
      fixture = Directory('${tmp.path}/fixture')..createSync(recursive: true);
      helper = '${Directory.current.path}/tool/a7-flash-helper';

      // fake 7zz：`l` 报小文件清单，`x` 把夹具树复制到 -o 目录。
      sevenZip = '${tmp.path}/fake7z.sh';
      await File(sevenZip).writeAsString('''
#!/usr/bin/env bash
cmd="\$1"
case "\$cmd" in
  l)
    printf 'Path = boot/grub/grub.cfg\\nSize = 1024\\n'
    ;;
  x)
    out=""
    for a in "\$@"; do
      case "\$a" in -o*) out="\${a#-o}" ;; esac
    done
    [ -n "\$out" ] || exit 9
    cp -R "${fixture.path}/." "\$out/" || exit 8
    echo "100%"
    ;;
  *) exit 7 ;;
esac
''');
      await Process.run('chmod', ['755', sevenZip]);
    });

    tearDown(() {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });

    Future<ProcessResult> runCopy(String flavor) => Process.run(
          helper,
          ['iso-copy', iso, mp, sevenZip, flavor],
          environment: <String, String>{
            'PATH': Platform.environment['PATH'] ?? '/usr/bin:/bin',
            'LANG': 'C',
            'A7_HELPER_TEST': '1',
          },
          stdoutEncoding: utf8,
          stderrEncoding: utf8,
        );

    test('grub2 布局归一到 boot/grub/grub.cfg，且不注入持久化参数', () async {
      final dir = Directory('${fixture.path}/boot/grub2')
        ..createSync(recursive: true);
      File('${dir.path}/grub.cfg')
          .writeAsStringSync("menuentry 'live' {\n  linux /vmlinuz boot=live quiet\n}\n");

      final r = await runCopy('none');
      expect(r.exitCode, 0, reason: '${r.stderr}');
      expect('${r.stdout}', contains('ISO_GRUB_NORMALIZED'));

      final normalized = File('$mp/boot/grub/grub.cfg');
      expect(normalized.existsSync(), isTrue);
      expect(normalized.readAsStringSync(), contains('boot=live'));
      // 手动模式不得改动内核参数。
      expect(normalized.readAsStringSync(), isNot(contains('persistence')));
    });

    test('Debian 风味仍然追加 persistence（回归）', () async {
      final dir = Directory('${fixture.path}/boot/grub')
        ..createSync(recursive: true);
      File('${dir.path}/grub.cfg')
          .writeAsStringSync('linux /live/vmlinuz boot=live quiet\n');

      final r = await runCopy('debian');
      expect(r.exitCode, 0, reason: '${r.stderr}');
      final cfg = File('$mp/boot/grub/grub.cfg').readAsStringSync();
      expect(cfg, contains('boot=live quiet persistence'));
    });

    test('既无 boot/grub 也无 grub2：明确失败而不是产出不可引导的盘', () async {
      Directory('${fixture.path}/isolinux').createSync(recursive: true);
      final r = await runCopy('none');
      expect(r.exitCode, isNot(0));
      expect('${r.stderr}', contains('无法建立 BIOS 引导链'));
    });
  }, skip: Cap.isRoot ? null : 'helper 需要 root（容器内为普通用户，exit 71）');
}
