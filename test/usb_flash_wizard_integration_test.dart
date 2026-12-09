import 'dart:io';

import 'package:archive7/core/search/bundled_tool_resolver.dart';
import 'package:archive7/core/theme/app_theme.dart';
import 'package:archive7/core/theme/theme_extension.dart';
import 'package:archive7/core/usb/flash_mode.dart';
import 'package:archive7/core/usb/live_iso_flavor.dart';
import 'package:archive7/core/usb/usb_device.dart';
import 'package:archive7/core/usb/usb_device_service.dart';
import 'package:archive7/core/usb/usb_flash_service.dart';
import 'package:archive7/ui/views/usb_flash_wizard.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

enum _WizardMode { dd, iso, windows, wtg, vhd, freedos, nonBoot }

enum _Outcome { success, failure, cancel }

void main() {
  group('USB 向导集成', () {
    late Directory shared;
    late File iso;

    setUpAll(() async {
      shared = await Directory.systemTemp.createTemp('a7_wizard_fixture_');
      final fixture = Directory('${shared.path}/fixture');
      File('${fixture.path}/sources/install.wim')
        ..createSync(recursive: true)
        ..writeAsBytesSync(List<int>.filled(4096, 0x57));
      File('${fixture.path}/efi/microsoft/boot/bcd')
        ..createSync(recursive: true)
        ..writeAsBytesSync(List<int>.filled(1024, 0x42));
      iso = File('${shared.path}/windows.iso');
      final xorriso = BundledToolResolver.execute('xorriso');
      expect(xorriso, isNotNull, reason: '测试需要随包 xorriso');
      final result = await Process.run(
        xorriso!,
        ['-as', 'mkisofs', '-o', iso.path, fixture.path],
        environment: BundledToolResolver.processEnvironment(),
      );
      expect(result.exitCode, 0, reason: '${result.stderr}');
    });

    tearDownAll(() {
      if (shared.existsSync()) shared.deleteSync(recursive: true);
    });

    for (final mode in _WizardMode.values) {
      for (final outcome in _Outcome.values) {
        testWidgets('${mode.name} 向导 ${outcome.name} 流程与参数透传', (tester) async {
          await _runScenario(tester, shared, iso, mode, outcome);
        });
      }
    }
  }, skip: !Platform.isLinux);
}

Future<void> _runScenario(
  WidgetTester tester,
  Directory shared,
  File iso,
  _WizardMode mode,
  _Outcome outcome,
) async {
  await tester.binding.setSurfaceSize(const Size(1400, 1200));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  final tmp = await tester.runAsync(
      () => Directory.systemTemp.createTemp('a7_wizard_${mode.name}_'));
  expect(tmp, isNotNull);
  final dir = tmp!;
  addTearDown(() => dir.deleteSync(recursive: true));
  final disk = File('${dir.path}/disk.img')..createSync();
  final mountDir = await tester
      .runAsync(() => Directory.systemTemp.createTemp('a7usb.wizard_'));
  expect(mountDir, isNotNull);
  final mp = mountDir!;
  addTearDown(() => mp.deleteSync(recursive: true));
  final esp = Directory('${mp.path}/esp')..createSync();
  final ntfs = Directory('${mp.path}/ntfs')..createSync();
  final vhd = Directory('${mp.path}/vhd')..createSync();
  final log = File('${dir.path}/commands.log');
  final rawLog = File('${dir.path}/raw.log');
  final mainCommand = switch (mode) {
    _WizardMode.dd => 'write-image',
    _WizardMode.iso => 'iso-copy',
    _WizardMode.windows => 'win-copy',
    _WizardMode.wtg || _WizardMode.vhd => 'wtg-apply',
    _WizardMode.freedos => 'freedos',
    _WizardMode.nonBoot => 'format-disk',
  };
  final helper = File('${dir.path}/fake-helper')
    ..writeAsStringSync('''#!/bin/bash
set -u
printf '%s\\n' "\$*" >> "${rawLog.path}"
cancel=""
if [ "\${1:-}" = "--cancel-file" ]; then cancel="\$2"; shift 2; fi
if [ "\${1:-}" = "--expect-device" ]; then shift 5; fi
cmd="\$1"; shift
printf '%s %s\\n' "\$cmd" "\$*" >> "${log.path}"
if [ "\$cmd" = "$mainCommand" ]; then
  if [ "${outcome.name}" = "cancel" ]; then
    for _i in {1..400}; do
      if [ -n "\$cancel" ] && [ -e "\$cancel" ]; then echo CANCELLED; exit 130; fi
      sleep 0.05
    done
    exit 1
  fi
  if [ "${outcome.name}" = "failure" ]; then exit 1; fi
fi
case "\$cmd" in
  preflight) echo PREFLIGHT_OK ;;
  write-image)
    cp "\$1" "\$2"
    echo "IMAGE_SIZE \$(stat -c %s "\$1")"
    echo "WRITE_DONE rc=0" ;;
  verify-hash)
    head -c "\$2" "\$1" | sha256sum | awk '{print \$1}' ;;
  format-disk) echo "FORMAT_DONE fs=\$2 scheme=\$3 target=\$1" ;;
  freedos) echo "FREEDOS_DONE rc=0" ;;
  iso-stage1) echo "ISO_STAGE1_DONE part1=\$1 part2=" ;;
  iso-copy) echo "ISO_COPY_DONE rc=0" ;;
  iso-boot|win-boot) echo BOOT_DONE ;;
  win-stage1) echo "STAGE1_DONE part=\$1 fs=fat32 mode=\$2" ;;
  win-mount) echo "${mp.path}" ;;
  win-copy) echo "COPY_DONE rc=0" ;;
  win-grubcfg) echo GRUB_CFG_DONE ;;
  win-customize) echo "CUSTOM_DONE rc=0" ;;
  win-ca2023) echo "CA2023_DONE count=1" ;;
  ami-prealloc) echo "AMI_PREALLOC count=1" ;;
  msg-mbr) echo MSG_DONE ;;
  wtg-stage1) echo "WTG_STAGE1_DONE esp=\$1 ntfs=\$1 guid=12345678-1234-1234-1234-123456789abc scheme=\$3" ;;
  wtg-mount) echo "ESP_MP=${esp.path}"; echo "NTFS_MP=${ntfs.path}" ;;
  wtg-apply)
    case "\$1" in
      */sources/install.wim) ;;
      *) echo "unexpected WIM path: \$1" >&2; exit 8 ;;
    esac
    [ -s "\$1" ] || exit 9
    echo "APPLY_DONE rc=0" ;;
  wtg-boot) echo BOOT_DONE ;;
  wtg-bcd) echo "BCD_DONE default=default" ;;
  wtg-umount) echo WTG_UMOUNT_DONE ;;
  vhd-create) echo "VHD_CREATED path=\$1 sizeMiB=\$2 fmt=\$3" ;;
  vhd-attach) echo "NBD_DEV=/dev/nbd0" ;;
  vhd-detach) echo "VHD_DETACHED /dev/nbd0" ;;
  mount-one) echo "MP=${vhd.path}" ;;
  umount-one) echo UMOUNT_DONE ;;
  win-cleanup) echo CLEANUP_DONE ;;
  verify-layout) echo "LAYOUT_OK scheme=\$2 fs=\$3 target=\$1" ;;
  verify-files) echo "FILES_OK count=\$#" ;;
  verify-windows-files) echo "WINDOWS_FILES_OK fs=\$2 target=\$3 mode=\$4" ;;
  verify-mbr) echo MBR_OK ;;
  verify-grub) echo "GRUB_OK coreBytes=1024" ;;
  *) echo "unexpected command: \$cmd" >&2; exit 9 ;;
esac
''');
  await tester.runAsync(() => Process.run('chmod', ['755', helper.path]));

  final device = UsbDisk(
    device: disk.path,
    serial: 'TEST123',
    model: 'USB Disk',
    vendor: 'Test',
    sizeBytes: 64 * 1024 * 1024 * 1024,
    removable: true,
  );
  final modeResult = switch (mode) {
    _WizardMode.dd => const FlashModeResult(
        mode: FlashWriteMode.ddImage, bootable: true, hybrid: true),
    _WizardMode.iso => const FlashModeResult(
        mode: FlashWriteMode.ddImage,
        bootable: true,
        hybrid: true,
        liveFlavor: ubuntuLiveFlavor),
    _WizardMode.windows ||
    _WizardMode.wtg ||
    _WizardMode.vhd =>
      const FlashModeResult(
          mode: FlashWriteMode.windowsIso,
          wimPath: 'sources/install.wim',
          wimSizeBytes: 4096,
          supportsUefi: true,
          supportsBios: true),
    _WizardMode.freedos ||
    _WizardMode.nonBoot =>
      const FlashModeResult(mode: FlashWriteMode.ddImage),
  };

  await tester.pumpWidget(MaterialApp(
    theme: A7ThemeBuilder.build(A7Theme.dark, isDark: true),
    home: Scaffold(
      body: UsbFlashWizardDialog(
        initialImagePath:
            mode == _WizardMode.freedos || mode == _WizardMode.nonBoot
                ? null
                : iso.path,
        deviceLoader: () async => UsbEnumeration(disks: [device]),
        modeDetector: (_) async => modeResult,
        engineConfig: FlashEngineConfig(
          helperPath: helper.path,
          usePkexec: false,
          validateFinalMedia: false,
          allowedMountPrefixes: const ['/tmp/a7usb.'],
        ),
      ),
    ),
  ));
  await _pumpFrames(tester);

  switch (mode) {
    case _WizardMode.dd:
    case _WizardMode.windows:
      break;
    case _WizardMode.iso:
      await _tapText(tester, 'ISO 模式（持久化）');
    case _WizardMode.wtg:
      await _tapText(tester, 'Windows To Go（分区）');
      await _tapCheckboxLabel(tester, '我已准备 UEFI 真机验收，接受引导未验证风险');
    case _WizardMode.vhd:
      await _tapText(tester, 'VHD（盘内虚拟磁盘）');
      await _tapText(tester, '30 GiB');
      await _tapCheckboxLabel(tester, '我已准备 UEFI 真机验收，接受引导未验证风险');
    case _WizardMode.freedos:
      await _tapText(tester, '或创建 FreeDOS 引导盘（无需镜像）');
    case _WizardMode.nonBoot:
      await _tapText(tester, '或创建非引导盘（纯格式化）');
  }

  await _tapText(tester, '下一步');
  await _pumpFrames(tester);
  final deviceCard = find.textContaining('Test USB Disk');
  expect(deviceCard, findsOneWidget);
  await tester.ensureVisible(deviceCard);
  await tester.tap(deviceCard);
  await _pumpFrames(tester);
  await _tapText(tester, '下一步');
  await tester.enterText(
      find.byKey(const Key('usb-confirm-node')), disk.path.split('/').last);
  await _pumpFrames(tester);
  final confirm = find.widgetWithText(FilledButton, '确认写入');
  expect(confirm, findsOneWidget);
  await tester.ensureVisible(confirm);
  await tester.tap(confirm);
  await _pumpFrames(tester);

  if (outcome == _Outcome.cancel) {
    for (var i = 0; i < 100; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump(const Duration(milliseconds: 50));
      if (log.existsSync() &&
          log
              .readAsLinesSync()
              .any((line) => line.startsWith('$mainCommand '))) {
        break;
      }
    }
    expect(log.existsSync(), isTrue,
        reason: 'raw=${rawLog.existsSync()}\n${helper.readAsStringSync()}');
    expect(log.readAsStringSync(), contains(mainCommand));
    await _tapText(tester, '取消写入');
  }

  for (var i = 0; i < 200; i++) {
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pump(const Duration(milliseconds: 50));
    if (find.text('启动盘制作完成').evaluate().isNotEmpty ||
        find.text('制作失败').evaluate().isNotEmpty) {
      break;
    }
  }

  final commands = log.readAsStringSync();
  expect(commands, contains('preflight ${disk.path}'));
  expect(commands, contains('$mainCommand '),
      reason: tester
          .widgetList<Text>(find.byType(Text))
          .map((widget) => widget.data)
          .whereType<String>()
          .join('\n'));
  expect(rawLog.readAsStringSync(), contains('--expect-device'));
  expect(rawLog.readAsStringSync(), contains('TEST123'));
  switch (mode) {
    case _WizardMode.dd:
      expect(commands, contains('write-image ${iso.path} ${disk.path}'));
    case _WizardMode.iso:
      expect(commands, contains('iso-stage1 ${disk.path} 4096 '));
      expect(commands, contains('iso-copy ${iso.path} '));
    case _WizardMode.windows:
      expect(commands, contains('win-stage1 ${disk.path} gpt-uefi '));
      expect(commands, contains('win-copy ${iso.path} '));
    case _WizardMode.wtg:
      expect(commands, contains('wtg-stage1 ${disk.path} 300 gpt'));
    case _WizardMode.vhd:
      expect(commands, contains('vhd-create '));
      expect(commands, contains(' 30720 vhdx'));
      expect(commands, contains('format-disk /dev/nbd0 ntfs mbr '));
    case _WizardMode.freedos:
      expect(commands, contains('freedos ${disk.path} '));
    case _WizardMode.nonBoot:
      expect(commands, contains('format-disk ${disk.path} fat32 mbr '));
  }

  switch (outcome) {
    case _Outcome.success:
      expect(find.text('启动盘制作完成'), findsOneWidget);
    case _Outcome.failure:
      expect(find.text('制作失败'), findsOneWidget);
    case _Outcome.cancel:
      expect(find.text('制作失败'), findsOneWidget);
      expect(find.textContaining('已取消'), findsOneWidget,
          reason: tester
              .widgetList<Text>(find.byType(Text))
              .map((widget) => widget.data)
              .whereType<String>()
              .join('\n'));
  }
}

Future<void> _pumpFrames(WidgetTester tester) async {
  for (var i = 0; i < 12; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

Future<void> _tapText(WidgetTester tester, String text) async {
  final finder = find.text(text);
  expect(finder, findsOneWidget,
      reason: tester
          .widgetList<Text>(find.byType(Text))
          .map((widget) => widget.data)
          .whereType<String>()
          .join('\n'));
  await tester.ensureVisible(finder);
  await tester.tap(finder);
  await _pumpFrames(tester);
}

Future<void> _tapCheckboxLabel(WidgetTester tester, String label) async {
  final row = find
      .ancestor(
        of: find.text(label),
        matching: find.byType(Row),
      )
      .first;
  final checkbox = find.descendant(of: row, matching: find.byType(Checkbox));
  expect(checkbox, findsOneWidget);
  await tester.ensureVisible(checkbox);
  await tester.tap(checkbox);
  await _pumpFrames(tester);
}
