import 'dart:convert';
import 'dart:io';

import '../search/bundled_tool_resolver.dart';
import 'live_iso_flavor.dart';

/// 镜像写入模式。
enum FlashWriteMode {
  /// 原始字节写入（dd 模式）：Linux / BSD / 各发行版 hybrid ISO，
  /// 以及任何「整个文件就是磁盘镜像」的情况。
  ddImage,

  /// Windows 镜像：ISO 内容复制到 FAT32 分区（install.wim 超限则拆 swm），
  /// UEFI / Secure Boot 引导。
  windowsIso,
}

/// 模式检测结果。
class FlashModeResult {
  final FlashWriteMode mode;

  /// ISO 内部的 wim/esd 路径（Windows 模式才有）。
  final String? wimPath;

  /// wim/esd 原始大小。
  final int wimSizeBytes;

  /// wim 超过 FAT32 上限、需要 wimlib 拆分为 install.swm。
  final bool needsSplit;

  /// 安装镜像为 .esd（可能为加密 ESD）。FAT32 路线会先尝试导出为 WIM，
  /// 是否可行由写入阶段依据 wimlib 的真实返回码决定。
  final bool isEsd;

  /// 镜像是否为可引导 ISO（含 El Torito / 引导文件特征）。
  final bool bootable;

  /// 镜像包含 UEFI 引导文件（efi/boot/*.efi 或 efi/microsoft/boot）。
  final bool supportsUefi;

  /// 镜像包含 BIOS 引导文件（bootmgr / boot/bcd）。
  final bool supportsBios;

  /// Ubuntu 家族 Live ISO（含 casper/vmlinuz + boot/grub/grub.cfg）。
  /// 保留字段以兼容既有 UI 与测试；新逻辑请用 [liveFlavor]。
  final bool isUbuntuLive;

  /// 识别出的 Live 发行版风味；null 表示只走 dd。
  final LiveIsoFlavor? liveFlavor;

  /// 是否为混合 ISO（首扇区含 55AA 签名与分区表条目）。
  ///
  /// 非混合镜像 dd 写入后 BIOS 大概率无法引导（无 MBR 引导代码），
  /// 仅 UEFI 侧可能可用 —— 用于 UI 诚实警告。
  final bool hybrid;

  /// 判定依据（UI 展示，让用户知道为什么选了这种模式）。
  final List<String> reasons;

  /// 诚实降级说明：镜像无法可靠写入时的原因（空 = 可写）。
  ///
  /// 典型：镜像结构无法识别；ESD 转换失败会在这里给出明确提示。
  final String unsupportedReason;

  /// 是否可手动选择 ISO 模式（解包写入）。
  ///
  /// 条件：镜像带 GRUB 配置（`boot/grub`、`boot/grub2`、`EFI/BOOT` 任一处），
  /// 且没有超过 FAT32 单文件上限的条目。满足即可解包到独立 FAT32 分区并
  /// 用内嵌 core-iso.img 重建 BIOS 引导链 —— Rufus 同样允许对未知 ISO
  /// 手选 ISO 模式；差异只在于内核参数与卷标不会做发行版适配。
  final bool isoModeAvailable;

  /// ISO 内 GRUB 配置的相对路径（小写），无则为 null。
  final String? isoGrubConfig;

  /// ISO 模式不可用的原因（可用时为空串，UI 直接展示）。
  final String isoModeBlockReason;

  const FlashModeResult({
    required this.mode,
    this.wimPath,
    this.wimSizeBytes = 0,
    this.needsSplit = false,
    this.isEsd = false,
    this.bootable = false,
    this.supportsUefi = false,
    this.supportsBios = false,
    this.hybrid = true,
    this.isUbuntuLive = false,
    this.liveFlavor,
    this.reasons = const [],
    this.unsupportedReason = '',
    this.isoModeAvailable = false,
    this.isoGrubConfig,
    this.isoModeBlockReason = '',
  });

  bool get writable => unsupportedReason.isEmpty;
}

/// 判断镜像首扇区是否具备混合 ISO 特征：55AA 签名 + 至少一个
/// 分区表条目（type 字节非零）。公开为纯函数供测试与 UI 使用。
bool isHybridImageHeader(List<int> header) =>
    header.length >= 512 &&
    header[510] == 0x55 &&
    header[511] == 0xAA &&
    header[450] != 0;

/// 镜像模式检测。
///
/// 用随包 7zz（`l -slt`）读取 ISO 条目清单（不解包），按特征判定：
/// - 存在 `sources/install.wim` / `sources/install.esd` 或 `bootmgr`
///   → Windows 镜像，走 FAT32 复制模式；
/// - 其余 → dd 模式（对 Linux 发行版 hybrid ISO 恒有效）。
///
/// 检测只读不解包，几 GB 的 ISO 也是秒级返回。
class FlashModeDetector {
  const FlashModeDetector._();

  /// FAT32 单文件实际上限：4 GiB - 1 字节。
  /// 拆分阈值留出余量（与 helper 里 wimlib split 的 3800 MiB 对齐）。
  static const int defaultSplitThresholdBytes = 3800 * 1024 * 1024;

  static bool get supported => Platform.isLinux || Platform.isMacOS;

  static Future<FlashModeResult> detect(
    String isoPath, {
    int splitThresholdBytes = defaultSplitThresholdBytes,
    String? sevenZipPath,
  }) async {
    final sevenZip = sevenZipPath ??
        BundledToolResolver.executeAny(
            BundledToolResolver.archiveBackendCandidates);
    if (sevenZip == null) {
      return const FlashModeResult(
        mode: FlashWriteMode.ddImage,
        reasons: ['未找到 7zz，无法识别镜像类型'],
        unsupportedReason: '应用组件不完整（缺少 7zz），请重新安装',
      );
    }
    final result = await Process.run(sevenZip, ['l', '-slt', isoPath],
        environment: BundledToolResolver.processEnvironment());
    if (result.exitCode != 0) {
      return FlashModeResult(
        mode: FlashWriteMode.ddImage,
        reasons: ['无法读取镜像内容：${result.stderr}'],
        unsupportedReason: '不是有效的 ISO9660 镜像，无法写入',
      );
    }
    final entries = _parseListing('${result.stdout}');
    final reasons = <String>[];

    // 混合 ISO 判定：读首扇区查 55AA + 分区表条目。
    var hybrid = true;
    try {
      final raf = File(isoPath).openSync();
      final header = raf.readSync(512);
      raf.closeSync();
      hybrid = isHybridImageHeader(header);
    } catch (_) {
      hybrid = true; // 读取失败不误报
    }

    // Windows 特征：wim/esd（安装镜像）与 bootmgr（引导管理器）。
    final wim = entries.firstWhere(
      (e) {
        final p = e.$1.toLowerCase().replaceAll('\\', '/');
        return p == 'sources/install.wim' || p == 'sources/install.esd';
      },
      orElse: () => ('', 0),
    );
    final hasBootmgr = entries.any((e) {
      final p = e.$1.toLowerCase().replaceAll('\\', '/');
      return p == 'bootmgr' || p == 'boot/bcd' || p == 'efi/microsoft/boot/bcd';
    });
    final bootable = entries.any((e) {
      final p = e.$1.toLowerCase().replaceAll('\\', '/');
      return p == 'efi/boot/bootx64.efi' ||
          p == 'boot/grub/i386-pc' ||
          p.startsWith('isolinux') ||
          hasBootmgr;
    });

    // 固件支持：Windows 安装镜像用 bootmgr（BIOS）与
    // efi/microsoft/boot（UEFI）判定；与 Rufus 的检测语义一致。
    final supportsBios = entries.any((e) {
      final p = e.$1.toLowerCase().replaceAll('\\', '/');
      return p == 'bootmgr' || p == 'boot/bcd';
    });
    final supportsUefi = entries.any((e) {
      final p = e.$1.toLowerCase().replaceAll('\\', '/');
      return p == 'efi/boot/bootx64.efi' ||
          p == 'efi/boot/bootia32.efi' ||
          p == 'efi/microsoft/boot/bcd' ||
          p == 'efi/microsoft/boot/efisys.bin' ||
          p == 'efi/microsoft/boot/cdboot.efi';
    });

    // Live 风味识别：Ubuntu/Mint（casper）与 Debian（live）；
    // Fedora / openSUSE / Arch 的内核参数与引导模块不统一，保持 dd 降级。
    final liveFlavor = detectLiveFlavor(entries, supportsUefi: supportsUefi);
    final isUbuntuLive = liveFlavor?.id == 'ubuntu';

    if (wim.$1.isNotEmpty) {
      final needsSplit = wim.$2 > splitThresholdBytes;
      if (needsSplit) {
        reasons.add('install 镜像 ${_fmtSize(wim.$2)} 超过 FAT32 单文件上限，'
            '写入时自动拆分为 install.swm 系列');
      }
      final isEsd = wim.$1.toLowerCase().endsWith('.esd');
      // ESD 超限不再按扩展名提前拒绝：FAT32 路线先用 wimlib 导出为 WIM
      // 再拆分；真正的加密 ESD 会由写入阶段依据 wimlib 返回码诚实失败。
      if (isEsd && needsSplit) {
        reasons.add('install.esd 超过 FAT32 上限：将尝试导出为 WIM 后拆分'
            '（加密 ESD 不支持，失败时会明确提示）');
      }
      return FlashModeResult(
        mode: FlashWriteMode.windowsIso,
        wimPath: wim.$1,
        wimSizeBytes: wim.$2,
        needsSplit: needsSplit,
        isEsd: isEsd,
        bootable: true,
        supportsUefi: supportsUefi,
        supportsBios: supportsBios,
        reasons: [
          ...reasons,
          '检测到 Windows 安装镜像特征（sources/install.*${hasBootmgr ? ' + bootmgr' : ''}）',
          if (supportsUefi) '镜像含 UEFI 引导文件，支持 GPT + UEFI（含 Secure Boot）',
          if (supportsBios) '镜像含 BIOS 引导文件（bootmgr），支持 MBR + BIOS',
        ],
        unsupportedReason: '',
      );
    }

    reasons.add(bootable ? '镜像包含引导结构，原始字节写入后可直接引导' : '未识别到引导特征（仍可写入，但可能无法启动）');
    if (bootable && !hybrid) {
      reasons.add('该镜像非混合 ISO（无 MBR 分区表）：dd 写入后 BIOS 大概率无法引导；'
          'UEFI 可能可用，或选择 GRUB BIOS 修补');
    }
    if (liveFlavor != null) {
      reasons.add('检测到 ${liveFlavor.label} Live 镜像：可选 ISO 模式'
          '（解包 + GRUB 引导 + ${liveFlavor.param} 持久化分区）');
    }

    // ISO 模式（手动）可用性：只看能否重建 BIOS 引导链，与持久化无关。
    final isoMode = detectIsoModeSupport(entries);
    if (isoMode.available && liveFlavor == null) {
      reasons.add('镜像自带 GRUB 配置（${isoMode.grubConfig}）：可手动选择 ISO 模式'
          '（解包到独立 FAT32 分区 + 内嵌 GRUB；无持久化）');
    }
    return FlashModeResult(
      mode: FlashWriteMode.ddImage,
      bootable: bootable,
      hybrid: hybrid,
      isUbuntuLive: isUbuntuLive,
      liveFlavor: liveFlavor,
      reasons: reasons,
      isoModeAvailable: isoMode.available,
      isoGrubConfig: isoMode.grubConfig,
      isoModeBlockReason: isoMode.blockReason,
    );
  }

  /// ISO 模式可用性判定结果。
  ///
  /// [grubConfig] 为找到的 GRUB 配置相对路径；[blockReason] 为不可用原因。
  static ({bool available, String? grubConfig, String blockReason})
      detectIsoModeSupport(List<(String, int)> entries) {
    const candidates = [
      'boot/grub/grub.cfg',
      'boot/grub2/grub.cfg',
      'efi/boot/grub.cfg',
    ];
    final paths =
        entries.map((e) => e.$1.toLowerCase().replaceAll('\\', '/')).toList();
    String? grub;
    for (final c in candidates) {
      if (paths.contains(c)) {
        grub = c;
        break;
      }
    }
    // FAT32 单文件上限：4 GiB - 1 字节。
    final oversize = entries.any((e) => e.$2 > 0xFFFFFFFF);
    if (grub == null) {
      return (
        available: false,
        grubConfig: null,
        blockReason: '镜像没有 GRUB 引导配置（boot/grub、boot/grub2、EFI/BOOT），只能用 DD 模式',
      );
    }
    if (oversize) {
      return (
        available: false,
        grubConfig: grub,
        blockReason: '镜像含超过 4GB 的单文件，FAT32 分区放不下，只能用 DD 模式',
      );
    }
    return (available: true, grubConfig: grub, blockReason: '');
  }

  /// 解析 `7zz l -slt` 输出：`Path = ...` 与 `Size = ...` 成对出现。
  /// 返回 (path, sizeBytes) 列表。
  static List<(String, int)> _parseListing(String text) {
    final out = <(String, int)>[];
    String? path;
    for (final rawLine in const LineSplitter().convert(text)) {
      final line = rawLine.trim();
      if (line.startsWith('Path = ')) {
        path = line.substring(7).trim();
      } else if (line.startsWith('Size = ') && path != null) {
        final size = int.tryParse(line.substring(7).trim()) ?? 0;
        out.add((path, size));
        path = null;
      }
    }
    return out;
  }

  static String _fmtSize(int bytes) {
    final gb = bytes / (1024 * 1024 * 1024);
    if (gb >= 1) return '${gb.toStringAsFixed(1)} GB';
    return '${(bytes / (1024 * 1024)).round()} MB';
  }
}
