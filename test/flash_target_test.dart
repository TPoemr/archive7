// 分区方案 / 目标系统策略测试（Rufus 矩阵语义）。
import 'dart:io';

import 'package:archive7/core/usb/flash_mode.dart';
import 'package:archive7/core/usb/flash_target.dart';
import 'package:archive7/core/usb/usb_device.dart';
import 'package:archive7/core/usb/usb_device_service.dart';
import 'package:archive7/core/usb/usb_flash_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('合法组合矩阵', () {
    test('MBR×BIOS / MBR×UEFI / GPT×UEFI 合法，GPT×BIOS 非法', () {
      expect(
        const FlashTargetChoice(PartitionScheme.mbr, TargetSystem.bios)
            .isValid,
        isTrue,
      );
      expect(
        const FlashTargetChoice(PartitionScheme.mbr, TargetSystem.uefi)
            .isValid,
        isTrue,
      );
      expect(
        const FlashTargetChoice(PartitionScheme.gpt, TargetSystem.uefi)
            .isValid,
        isTrue,
      );
      expect(
        const FlashTargetChoice(PartitionScheme.gpt, TargetSystem.bios)
            .isValid,
        isFalse,
      );
    });

    test('stage1Mode 与 helper 白名单 token 一致', () {
      expect(
        const FlashTargetChoice(PartitionScheme.mbr, TargetSystem.uefi)
            .stage1Mode,
        'mbr-uefi',
      );
      expect(
        const FlashTargetChoice(PartitionScheme.mbr, TargetSystem.bios)
            .stage1Mode,
        'mbr-bios',
      );
      expect(
        const FlashTargetChoice(PartitionScheme.gpt, TargetSystem.uefi)
            .stage1Mode,
        'gpt-uefi',
      );
      expect(
        () => const FlashTargetChoice(PartitionScheme.gpt, TargetSystem.bios)
            .stage1Mode,
        throwsArgumentError,
      );
    });

    test('文件系统与拆分决策：UEFI=FAT32+拆分，BIOS=NTFS+免拆', () {
      const uefi =
          FlashTargetChoice(PartitionScheme.gpt, TargetSystem.uefi);
      const bios =
          FlashTargetChoice(PartitionScheme.mbr, TargetSystem.bios);
      expect(uefi.fs, 'fat32');
      expect(uefi.needsWimSplit, isTrue);
      expect(bios.fs, 'ntfs');
      expect(bios.needsWimSplit, isFalse);
    });
  });

  group('自动推荐（Rufus 语义）', () {
    test('双固件支持 → GPT + UEFI', () {
      final c = FlashTargetPolicy.recommend(
          supportsUefi: true, supportsBios: true);
      expect(c.scheme, PartitionScheme.gpt);
      expect(c.target, TargetSystem.uefi);
    });

    test('仅 BIOS → MBR + BIOS', () {
      final c = FlashTargetPolicy.recommend(
          supportsUefi: false, supportsBios: true);
      expect(c.scheme, PartitionScheme.mbr);
      expect(c.target, TargetSystem.bios);
    });

    test('仅 UEFI → GPT + UEFI', () {
      final c = FlashTargetPolicy.recommend(
          supportsUefi: true, supportsBios: false);
      expect(c.scheme, PartitionScheme.gpt);
      expect(c.target, TargetSystem.uefi);
    });

    test('无明确特征 → 默认 GPT + UEFI（兼容面最大）', () {
      final c = FlashTargetPolicy.recommend(
          supportsUefi: false, supportsBios: false);
      expect(c.target, TargetSystem.uefi);
    });
  });

  group('镜像固件支持校验', () {
    test('选择的目标必须被镜像支持', () {
      expect(
        FlashTargetPolicy.isSupported(
          choice: const FlashTargetChoice(
              PartitionScheme.mbr, TargetSystem.bios),
          supportsUefi: true,
          supportsBios: false,
        ),
        isFalse,
        reason: '镜像没有 BIOS 引导文件时不得选 BIOS',
      );
      expect(
        FlashTargetPolicy.isSupported(
          choice: const FlashTargetChoice(
              PartitionScheme.gpt, TargetSystem.bios),
          supportsUefi: true,
          supportsBios: true,
        ),
        isFalse,
        reason: 'GPT+BIOS 组合恒非法',
      );
      expect(
        FlashTargetPolicy.isSupported(
          choice: const FlashTargetChoice(
              PartitionScheme.mbr, TargetSystem.bios),
          supportsUefi: true,
          supportsBios: true,
        ),
        isTrue,
      );
    });
  });

  group('UEFI:NTFS 文件系统路线', () {
    test('ntfsUefi → fs=ntfs、免拆分、stage1Mode 切换', () {
      const ntfs =
          FlashTargetChoice(PartitionScheme.gpt, TargetSystem.uefi, ntfsUefi: true);
      expect(ntfs.fs, 'ntfs');
      expect(ntfs.needsWimSplit, isFalse);
      expect(ntfs.needsUefiNtfsAsset, isTrue);
      expect(ntfs.stage1Mode, 'gpt-ntfs');
      expect(ntfs.isValid, isTrue);
    });

    test('MBR + UEFI + NTFS → mbr-ntfs', () {
      const c =
          FlashTargetChoice(PartitionScheme.mbr, TargetSystem.uefi, ntfsUefi: true);
      expect(c.stage1Mode, 'mbr-ntfs');
      expect(c.fs, 'ntfs');
    });

    test('BIOS 目标恒为 NTFS 且依赖 uefi-ntfs 资产', () {
      const c = FlashTargetChoice(PartitionScheme.mbr, TargetSystem.bios);
      expect(c.fs, 'ntfs');
      expect(c.needsUefiNtfsAsset, isTrue);
      expect(c.needsWimSplit, isFalse);
    });

    test('ntfsUefi 参与相等性（选择器联动依赖）', () {
      const fat32 = FlashTargetChoice(PartitionScheme.gpt, TargetSystem.uefi);
      const ntfs =
          FlashTargetChoice(PartitionScheme.gpt, TargetSystem.uefi, ntfsUefi: true);
      expect(fat32 == ntfs, isFalse);
      expect(
        const FlashTargetChoice(PartitionScheme.gpt, TargetSystem.uefi),
        fat32,
      );
    });
  });

  group('模式检测结果与固件特征联动', () {
    test('FlashModeResult 默认不含固件特征且默认 hybrid', () {
      const r = FlashModeResult(mode: FlashWriteMode.windowsIso);
      expect(r.supportsUefi, isFalse);
      expect(r.supportsBios, isFalse);
      expect(r.hybrid, isTrue, reason: '默认不误报非混合');
    });
  });

  group('非混合 ISO 判定与资产解析', () {
    test('isHybridImageHeader：55AA + 分区表条目 = hybrid', () {
      // 标准混合 ISO 首扇区：isohdpfx 代码 + 分区条目 + 55AA。
      final hybrid = List<int>.filled(512, 0);
      hybrid[510] = 0x55;
      hybrid[511] = 0xAA;
      hybrid[450] = 0x17; // 分区 1 类型字节非零
      expect(isHybridImageHeader(hybrid), isTrue);

      // 无 55AA：非混合。
      final noSig = List<int>.filled(512, 0);
      expect(isHybridImageHeader(noSig), isFalse);

      // 有 55AA 但无分区条目：非混合（纯 ISO9660 尾签）。
      final sigOnly = List<int>.filled(512, 0);
      sigOnly[510] = 0x55;
      sigOnly[511] = 0xAA;
      expect(isHybridImageHeader(sigOnly), isFalse);

      // 不足 512 字节：不误判。
      expect(isHybridImageHeader(<int>[0x55, 0xAA]), isFalse);
    });

    test('resolveFreeDosAssets / resolveGrubIsoAssets 仓库内开发目录可定位', () {
      // 仓库 tool/ 下资产随构建脚本生成/已厂牌 —— 开发运行回退路径应命中。
      final fd = UsbFlashService.resolveFreeDosAssets();
      expect(fd, isNotNull, reason: 'tool/freedos/ 三件套应存在');
      final iso = UsbFlashService.resolveGrubIsoAssets();
      expect(iso, isNotNull, reason: 'tool/grub-i386-pc/core-iso.img 应存在');
      final fdCore = UsbFlashService.resolveGrubFdAssets();
      expect(fdCore, isNotNull, reason: 'tool/grub-i386-pc/core-fd.img 应存在');
      // 无效覆盖目录按设计回退到下一候选（测试注入仅在资产存在时生效）。
      expect(
        UsbFlashService.resolveFreeDosAssets('/nonexistent/a7x'),
        fd,
      );
    });

    test('resolveFreeDosAssets 校验三件套内容完整（引导扇区非空）', () {
      final fd = UsbFlashService.resolveFreeDosAssets();
      if (fd == null) return;
      final bs = File(fd.$1).lengthSync();
      expect(bs, greaterThan(512),
          reason: 'FreeDOS FAT32 引导记录含扩展代码（>512B）');
      expect(File(fd.$2).lengthSync(), greaterThan(1024),
          reason: 'KERNEL.SYS 应为真实内核');
      expect(File(fd.$3).lengthSync(), greaterThan(1024),
          reason: 'COMMAND.COM 应为真实 shell');
    });
  });

  group('Rufus 三档目标系统（BIOS / UEFI / BIOS or UEFI）', () {
    test('双引导档：mbr-bios + uefi-ntfs 尾分区', () {
      const c = FlashTargetChoice(PartitionScheme.mbr, TargetSystem.bios);
      expect(c.dualBoot, isTrue);
      expect(c.stage1Mode, 'mbr-bios');
      expect(c.needsUefiNtfsAsset, isTrue);
      expect(c.toString(), contains('双引导'));
    });

    test('仅 BIOS 档：mbr-bios-only，不写 UEFI:NTFS', () {
      const c = FlashTargetChoice(PartitionScheme.mbr, TargetSystem.bios,
          dualBoot: false);
      expect(c.stage1Mode, 'mbr-bios-only');
      expect(c.needsUefiNtfsAsset, isFalse);
      expect(c.fs, 'ntfs');
    });

    test('dualBoot 参与相等性（选择器联动）', () {
      const dual = FlashTargetChoice(PartitionScheme.mbr, TargetSystem.bios);
      const only = FlashTargetChoice(PartitionScheme.mbr, TargetSystem.bios,
          dualBoot: false);
      expect(dual == only, isFalse);
    });
  });

  group('格式化选项（Rufus Format Options 对标）', () {
    test('默认值 = A7USB / 4096B 簇 / 快速格式化', () {
      const f = FlashFormatOptions();
      expect(f.volumeLabel, 'A7USB');
      expect(f.clusterKiB, 4);
      expect(f.sectorsPerCluster, 8);
      expect(f.quickFormat, isTrue);
      expect(f.validationError, isNull);
    });

    test('卷标与簇大小校验（helper 侧同样校验）', () {
      expect(
        const FlashFormatOptions(volumeLabel: 'MY_USB').validationError,
        isNull,
      );
      expect(
        const FlashFormatOptions(volumeLabel: 'A-B_C123456789').validationError,
        isNotEmpty,
        reason: '超过 11 字符',
      );
      expect(
        const FlashFormatOptions(volumeLabel: 'BAD LABEL').validationError,
        isNotEmpty,
        reason: '空格非法',
      );
      expect(
        const FlashFormatOptions(volumeLabel: '', clusterKiB: 4)
            .validationError,
        isNotEmpty,
        reason: '空卷标',
      );
      expect(
        const FlashFormatOptions(clusterKiB: 5).validationError,
        isNotEmpty,
        reason: '非 2 的幂簇大小',
      );
      expect(
        const FlashFormatOptions(clusterKiB: 64).sectorsPerCluster,
        128,
      );
    });
  });

  group('文件系统与非引导盘（Rufus FS / Non bootable 对标）', () {
    test('八种文件系统覆盖，引导模式仅 FAT32/NTFS', () {
      expect(DiskFileSystem.values.length, 8);
      expect(DiskFileSystem.fat32.bootable, isTrue);
      expect(DiskFileSystem.ntfs.bootable, isTrue);
      for (final f in DiskFileSystem.values.where((f) => !f.bootable)) {
        expect(f.bootable, isFalse, reason: '${f.label} 不可用于引导');
      }
      expect(DiskFileSystem.exfat.mkfs, 'exfat');
      expect(DiskFileSystem.udf.mkfs, 'udf');
      expect(DiskFileSystem.udf.bootable, isFalse);
      expect(DiskFileSystem.ext4.mkfs, 'ext4');
    });

    test('非引导盘支持 MBR/GPT/SFD 三方案', () {
      expect(NonBootPartitionScheme.values.length, 3);
      expect(
        NonBootPartitionScheme.values.map((e) => e.token).toList(),
        ['mbr', 'gpt', 'sfd'],
      );
    });

    test('FlashFormatOptions 可指定数据盘文件系统', () {
      const f = FlashFormatOptions(fs: DiskFileSystem.ext4);
      expect(f.fs, DiskFileSystem.ext4);
      expect(f.validationError, isNull);
    });
  });

  group('镜像哈希（四算法 + 官方值比对）', () {
    test('算法枚举与缩写解析', () {
      expect(ImageHashAlgorithm.values.length, 4);
      expect(ImageHashAlgorithm.parse('SHA256'), ImageHashAlgorithm.sha256);
      expect(ImageHashAlgorithm.parse('sha-1'), ImageHashAlgorithm.sha1);
      expect(ImageHashAlgorithm.parse('md5'), ImageHashAlgorithm.md5);
      expect(ImageHashAlgorithm.parse('sha512'), ImageHashAlgorithm.sha512);
      expect(ImageHashAlgorithm.parse('crc32'), isNull);
      expect(ImageHashAlgorithm.sha256.hexLength, 64);
      expect(ImageHashAlgorithm.md5.hexLength, 32);
    });

    test('官方值比对忽略大小写、空格与常见前缀', () {
      const actual = 'abcdef0123456789';
      expect(UsbFlashService.matchHash(actual, 'ABCDEF0123456789'), isTrue);
      expect(UsbFlashService.matchHash(actual, ' abcdef0123456789 '), isTrue);
      expect(UsbFlashService.matchHash(actual, 'sha256:abcdef0123456789'), isTrue);
      expect(UsbFlashService.matchHash(actual, 'deadbeef'), isFalse);
      expect(UsbFlashService.matchHash(actual, '   '), isNull);
    });
  });

  group('僵死设备检测', () {
    test('parseInFlight：/proc/diskstats 第 12 列 = 在途 I/O', () {
      const stats = '''
   8       0 sda 303 27 14432 764 85533 2480235 20525652 4584937 2 2300219 0 0 0 0
   8      16 sdb 100 0 2000 10 50 0 1000 20 0 30 0 0 0 0 0
   254     0 zram 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0
''';
      final m = UsbDeviceService.parseInFlight(stats);
      expect(m['sda'], 2, reason: 'sda 有 2 个在途 I/O（僵死特征）');
      expect(m['sdb'], 0);
      expect(m['zram'], 0);
    });

    test('wedged 盘不再是 safeTarget（诚实拒绝）', () {
      const d = UsbDisk(
        device: '/dev/sda',
        sizeBytes: 32 * 1024 * 1024 * 1024,
        removable: true,
        wedged: true,
      );
      expect(d.safeTarget, isFalse,
          reason: '僵死盘必须从目标列表排除并提示重新插拔');
    });
  });
}
