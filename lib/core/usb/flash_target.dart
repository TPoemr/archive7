/// 分区方案与目标系统类型 —— 对标 Rufus 的「分区方案 × 目标系统」矩阵。
///
/// 合法组合（与 Rufus 一致）：
/// - MBR + BIOS（传统 Legacy/CSM）
/// - MBR + UEFI
/// - GPT + UEFI（非 CSM）
///
/// GPT + BIOS 不提供：Windows 安装器的 bootmgr 不支持从 GPT 盘
/// BIOS 引导（微软官方约束），Rufus 亦不提供该组合。
library;

/// 分区表方案。
enum PartitionScheme {
  /// MBR（msdos）：兼容性最广，BIOS 唯一选择。
  mbr,

  /// GPT：现代 UEFI 标准方案。
  gpt;

  String get label => switch (this) {
        PartitionScheme.mbr => 'MBR',
        PartitionScheme.gpt => 'GPT',
      };
}

/// 目标机器引导固件类型。
enum TargetSystem {
  /// 传统 BIOS（Legacy / CSM）。
  bios,

  /// UEFI（含 Secure Boot 能力，BIOS 路线除外）。
  uefi;

  String get label => switch (this) {
        TargetSystem.bios => 'BIOS（Legacy）',
        TargetSystem.uefi => 'UEFI',
      };
}

/// 「分区方案 + 目标系统 + 文件系统」选择结果。
class FlashTargetChoice {
  final PartitionScheme scheme;
  final TargetSystem target;

  /// UEFI 路线是否使用 NTFS + UEFI:NTFS（免拆分，需签名引导资产）。
  ///
  /// BIOS 目标恒为 NTFS 且自带 UEFI:NTFS 尾分区（盘尾 2MiB 小 FAT），
  /// 使同一布局 BIOS/UEFI 双引导 —— 与 Rufus「BIOS or UEFI」组合一致。
  final bool ntfsUefi;

  /// BIOS 目标是否为「BIOS 或 UEFI」双引导（盘尾附 UEFI:NTFS）。
  /// 与 Rufus 的 TT_BIOS / TT_BIOS+UEFI(dual) 两档对应。
  final bool dualBoot;

  const FlashTargetChoice(this.scheme, this.target,
      {this.ntfsUefi = false, this.dualBoot = true});

  /// 是否为 Rufus 矩阵中的合法组合（GPT+BIOS 非法）。
  bool get isValid =>
      !(scheme == PartitionScheme.gpt && target == TargetSystem.bios);

  /// helper `win-stage1` 的模式 token（白名单参数）。
  String get stage1Mode => switch ((scheme, target)) {
        (PartitionScheme.mbr, TargetSystem.uefi) =>
          ntfsUefi ? 'mbr-ntfs' : 'mbr-uefi',
        (PartitionScheme.mbr, TargetSystem.bios) =>
          dualBoot ? 'mbr-bios' : 'mbr-bios-only',
        (PartitionScheme.gpt, TargetSystem.uefi) =>
          ntfsUefi ? 'gpt-ntfs' : 'gpt-uefi',
        _ => throw ArgumentError('非法组合：GPT 不支持 BIOS 引导'),
      };

  /// 主分区文件系统：UEFI+FAT32 路线 FAT32（超限 wim 拆分 swm）；
  /// NTFS 路线（BIOS 或 UEFI:NTFS）无 4GB 单文件限制。
  String get fs =>
      (target == TargetSystem.bios || ntfsUefi) ? 'ntfs' : 'fat32';

  /// win-copy 是否需要 wimlib 拆分（NTFS 无 4GB 上限，免拆）。
  bool get needsWimSplit => fs == 'fat32';

  /// 是否依赖随包 uefi-ntfs.img（所有 NTFS 路线的盘尾 FAT 均由它填充）。
  bool get needsUefiNtfsAsset =>
      fs == 'ntfs' && !(target == TargetSystem.bios && !dualBoot);

  @override
  bool operator ==(Object other) =>
      other is FlashTargetChoice &&
      other.scheme == scheme &&
      other.target == target &&
      other.ntfsUefi == ntfsUefi &&
      other.dualBoot == dualBoot;

  @override
  int get hashCode => Object.hash(scheme, target, ntfsUefi, dualBoot);

  @override
  String toString() => target == TargetSystem.bios
      ? '${scheme.label} + ${dualBoot ? 'BIOS 或 UEFI（双引导）' : '仅 BIOS（Legacy）'}'
      : '${scheme.label} + ${target.label}${ntfsUefi ? '（UEFI:NTFS）' : ''}';
}

/// 引导选择策略：推荐、合法性校验与用户可读说明。
///
/// 纯逻辑无 IO，供向导 UI 与单元测试使用。
abstract final class FlashTargetPolicy {
  /// 根据镜像检测结果给出推荐组合（Rufus 语义）：
  /// - 支持 UEFI → GPT + UEFI（现代机器标准，Win10/11 默认）；
  /// - 仅 BIOS 引导文件 → MBR + BIOS；
  /// - dd 模式不适用（镜像自带分区表）。
  static FlashTargetChoice recommend({
    required bool supportsUefi,
    required bool supportsBios,
  }) {
    if (supportsUefi) return const FlashTargetChoice(PartitionScheme.gpt, TargetSystem.uefi);
    if (supportsBios) return const FlashTargetChoice(PartitionScheme.mbr, TargetSystem.bios);
    // 镜像无明确固件特征：UEFI 兼容面最大（多数 Win 安装镜像两者都支持）。
    return const FlashTargetChoice(PartitionScheme.gpt, TargetSystem.uefi);
  }

  /// 选择在镜像固件支持下是否可执行。
  static bool isSupported({
    required FlashTargetChoice choice,
    required bool supportsUefi,
    required bool supportsBios,
  }) {
    if (!choice.isValid) return false;
    return switch (choice.target) {
      TargetSystem.uefi => supportsUefi,
      TargetSystem.bios => supportsBios,
    };
  }

  /// 用户可读的写入计划说明（确认页/模式卡展示）。
  static List<String> describe(FlashTargetChoice choice) {
    if (choice.target == TargetSystem.bios) {
      return choice.dualBoot
          ? [
              '分区方案 ${choice.scheme.label} · 文件系统 NTFS · BIOS 或 UEFI（双引导）',
              'GRUB 链式引导 bootmgr（BIOS）；盘尾 UEFI:NTFS 小分区（UEFI）',
              'BIOS 启动无 Secure Boot；NTFS 无 4GB 单文件限制',
            ]
          : [
              '分区方案 ${choice.scheme.label} · 文件系统 NTFS · 仅 BIOS（Legacy）',
              'GRUB 链式引导 bootmgr；不写 UEFI:NTFS 尾分区（Rufus 的纯 BIOS 档）',
              'UEFI 机器无法引导该盘；NTFS 无 4GB 单文件限制',
            ];
    }
    if (choice.ntfsUefi) {
      return [
        '分区方案 ${choice.scheme.label} · 文件系统 NTFS · UEFI 引导（UEFI:NTFS）',
        '微软签名的 UEFI:NTFS 引导器支持 Secure Boot；install.wim/esd 免拆分',
        '盘尾小 FAT 分区承载引导器，主分区为 NTFS',
      ];
    }
    return [
      '分区方案 ${choice.scheme.label} · 文件系统 FAT32 · UEFI 引导（含 Secure Boot）',
      'install.wim 超过 FAT32 上限时自动拆分为 install.swm（微软官方格式）',
    ];
  }
}

/// 格式化选项（对标 Rufus 的 Volume label / Cluster size / Quick format）。
class FlashFormatOptions {
  /// 数据盘文件系统（非引导盘模式生效；引导模式由目标系统决定）。
  final DiskFileSystem fs;

  /// FAT32/NTFS 卷标（1-11 位，字母数字下划线连字符）。
  final String volumeLabel;

  /// 簇大小（KiB）：4 / 8 / 16 / 32 / 64。
  final int clusterKiB;

  /// 快速格式化（仅建文件系统表）；关闭则先清零分区，耗时显著增加。
  final bool quickFormat;

  const FlashFormatOptions({
    this.fs = DiskFileSystem.fat32,
    this.volumeLabel = 'A7USB',
    this.clusterKiB = 4,
    this.quickFormat = true,
  });

  /// mkfs 需要的每簇扇区数（512B/扇区）。
  int get sectorsPerCluster => clusterKiB * 2;

  /// 按目标盘的真实逻辑扇区大小换算每簇扇区数。
  ///
  /// 4Kn 盘上「每簇扇区数」的分母是 4096 字节：4 KiB 簇 = 1 扇区/簇。
  /// 若仍按 512 传 8，mkfs 会生成 32 KiB 簇（浪费且 NTFS 侧簇上限超限）。
  int sectorsPerClusterFor(int logicalSector) {
    final sector = logicalSector >= 1024 ? logicalSector : 512;
    final raw = (clusterKiB * 1024) ~/ sector;
    return raw < 1 ? 1 : raw;
  }

  /// 前置校验（UI 直接展示，helper 侧同样校验）。
  String? get validationError {
    final l = volumeLabel.trim();
    if (l.isEmpty) return '卷标不能为空';
    if (l.length > 11) return '卷标最多 11 个字符';
    if (!RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(l)) {
      return '卷标只允许字母、数字、下划线与连字符';
    }
    if (![4, 8, 16, 32, 64].contains(clusterKiB)) return '簇大小不受支持';
    return null;
  }
}

/// 数据盘文件系统（非引导盘模式可选全集；引导模式仅 FAT32/NTFS）。
enum DiskFileSystem {
  fat16(label: 'FAT16', mkfs: 'fat16'),
  fat32(label: 'FAT32', mkfs: 'fat32'),
  ntfs(label: 'NTFS', mkfs: 'ntfs'),
  exfat(label: 'exFAT', mkfs: 'exfat'),
  udf(label: 'UDF', mkfs: 'udf'),
  ext2(label: 'ext2', mkfs: 'ext2'),
  ext3(label: 'ext3', mkfs: 'ext3'),
  ext4(label: 'ext4', mkfs: 'ext4');

  const DiskFileSystem({required this.label, required this.mkfs});
  final String label;
  final String mkfs;

  /// 引导模式（Windows/Ubuntu ISO）是否可用 —— 引导链只认 FAT32/NTFS。
  bool get bootable => this == DiskFileSystem.fat32 || this == DiskFileSystem.ntfs;
}

/// 分区表方案（非引导盘支持 SFD = 无分区表整盘文件系统）。
enum NonBootPartitionScheme {
  mbr(label: 'MBR', token: 'mbr'),
  gpt(label: 'GPT', token: 'gpt'),
  sfd(label: 'SFD（无分区表）', token: 'sfd');

  const NonBootPartitionScheme({required this.label, required this.token});
  final String label;
  final String token;
}
