import 'dart:convert';
import 'dart:io';

import 'package:archive7/core/usb/flash_target.dart';
import 'package:archive7/core/usb/usb_device.dart';
import 'package:archive7/core/usb/usb_device_service.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/env_capabilities.dart';

/// 4Kn（4096 字节逻辑扇区）设备的识别与格式化对齐。
///
/// 真机验证仍需一块 4Kn U 盘；这里覆盖可在本地闭环的部分：
/// lsblk 取值、模型字段、簇大小换算、helper 参数校验。
void main() {
  group('lsblk LOG-SEC 解析', () {
    test('4096 → 4Kn', () {
      expect(logicalSectorFromNode({'log-sec': 4096}), 4096);
    });

    test('512e 盘按传统扇区处理', () {
      expect(logicalSectorFromNode({'log-sec': 512}), 512);
    });

    test('缺列（老版 util-linux）回退 512', () {
      expect(logicalSectorFromNode({'size': 100}), 512);
    });

    test('字符串取值同样解析', () {
      expect(logicalSectorFromNode({'log-sec': '4096'}), 4096);
    });

    test('异常值回退 512（不能把普通盘误判成 4Kn）', () {
      expect(logicalSectorFromNode({'log-sec': 3000}), 512);
      expect(logicalSectorFromNode({'log-sec': 0}), 512);
      expect(logicalSectorFromNode({'log-sec': null}), 512);
    });

    test('2048 等中间值原样保留', () {
      expect(logicalSectorFromNode({'log-sec': 2048}), 2048);
    });
  });

  group('UsbDisk 扇区字段', () {
    test('is4Kn 判定', () {
      const a = UsbDisk(device: '/dev/sdb', sizeBytes: 1000, removable: true);
      const b = UsbDisk(
          device: '/dev/sdb',
          sizeBytes: 1000,
          removable: true,
          logicalSector: 4096);
      expect(a.is4Kn, isFalse);
      expect(a.logicalSector, 512);
      expect(b.is4Kn, isTrue);
    });

    test('JSON 往返保留 logicalSector', () {
      const disk = UsbDisk(
        device: '/dev/sdb',
        sizeBytes: 32000000000,
        removable: true,
        transport: 'usb',
        logicalSector: 4096,
      );
      final back = UsbDisk.fromJson(disk.toJson());
      expect(back, isNotNull);
      expect(back!.logicalSector, 4096);
      expect(back.is4Kn, isTrue);
    });

    test('旧 JSON（无该字段）默认 512', () {
      final back = UsbDisk.fromJson({
        'device': '/dev/sdb',
        'sizeBytes': 1000,
        'removable': true,
      });
      expect(back!.logicalSector, 512);
    });
  });

  group('簇大小按扇区换算', () {
    test('512 字节扇区：4 KiB 簇 = 8 扇区', () {
      const fmt = FlashFormatOptions(clusterKiB: 4);
      expect(fmt.sectorsPerCluster, 8);
      expect(fmt.sectorsPerClusterFor(512), 8);
    });

    test('4096 字节扇区：4 KiB 簇 = 1 扇区', () {
      const fmt = FlashFormatOptions(clusterKiB: 4);
      expect(fmt.sectorsPerClusterFor(4096), 1);
    });

    test('4096 字节扇区：32 KiB 簇 = 8 扇区', () {
      const fmt = FlashFormatOptions(clusterKiB: 32);
      expect(fmt.sectorsPerClusterFor(4096), 8);
    });

    test('簇小于扇区时仍返回 1，不产生 0', () {
      const fmt = FlashFormatOptions(clusterKiB: 1);
      expect(fmt.sectorsPerClusterFor(4096), 1);
    });
  });

  // helper 要求 root（exit 71）；非 root 环境按既有约定 SKIP。
  group('helper 扇区参数校验', () {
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

    test('win-stage1 拒绝非法扇区值', () async {
      final r = await run(
          ['win-stage1', '/dev/sdz', 'mbr-uefi', '', 'A7USB', '8', '1', '999']);
      expect(r.exitCode, isNot(0));
      expect('${r.stderr}', contains('非法逻辑扇区大小'));
    });

    test('win-stage1 接受 4096 并进入设备检查', () async {
      final r = await run(
          ['win-stage1', '/dev/sdz', 'mbr-uefi', '', 'A7USB', '1', '1', '4096']);
      expect(r.exitCode, isNot(0));
      expect('${r.stderr}', contains('拒绝不存在的块设备'));
      expect('${r.stderr}', isNot(contains('非法逻辑扇区大小')));
    });

    test('format-disk 拒绝非法扇区值', () async {
      final r = await run(
          ['format-disk', '/dev/sdz', 'fat32', 'mbr', 'A7USB', '4', '1', '', '999']);
      expect(r.exitCode, isNot(0));
      expect('${r.stderr}', contains('非法逻辑扇区大小'));
    });
  }, skip: Cap.isRoot ? null : 'helper 需要 root（容器内为普通用户，exit 71）');
}
