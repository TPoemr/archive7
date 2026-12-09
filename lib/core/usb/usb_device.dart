/// USB 磁盘数据模型。
///
/// 与 [UsbDeviceService] 配套：只表达「整块盘」的视角（disk 层级），
/// 分区/挂载点作为附属信息挂在盘上。命名 `UsbDisk` 而非 `UsbDevice`，
/// 与系统层的 block device 概念对齐。
library;

/// 一块候选目标磁盘。
class UsbDisk {
  /// 整盘设备节点，如 `/dev/sdb`、`/dev/nvme0n1`。
  final String device;

  /// 设备型号（可能为空，部分 U 盘不上报）。
  final String? model;

  /// 厂商（可能为空）。
  final String? vendor;

  /// 序列号（可能为空；用于向用户证明「就是这块盘」）。
  final String? serial;

  /// 整盘容量（字节；来自 lsblk -b）。
  final int sizeBytes;

  /// 是否可移动设备（lsblk RM）。
  final bool removable;

  /// 传输类型（usb / mmc / sata …），用于 UI 提示。
  final String? transport;

  /// 盘上所有分区的挂载点（用于「写入前将卸载这些目录」提示）。
  final List<String> mountedPoints;

  /// 是否系统盘（根分区 / swap / /boot 所在盘）。
  ///
  /// 由 [UsbDeviceService] 根据内核挂载表判定；判定为 true 时
  /// UI 必须拒绝作为写入目标，即使它自称 removable。
  final bool systemDisk;

  /// 设备是否僵死（在途 I/O 持续不完成）。
  ///
  /// 由 [UsbDeviceService] 两次采样 /proc/diskstats 判定；僵死设备
  /// 上任何访问（blockdev/dd）都会卡死在内核 D 状态且不可中断，
  /// 必须在 UI 层拒绝并提示重新插拔。
  final bool wedged;

  /// 逻辑扇区大小（字节）：512 或 4096（4Kn 盘）。
  ///
  /// 来自 `lsblk LOG-SEC`。4Kn 盘上 `mkfs.fat` 必须显式 `-S 4096`，
  /// 否则生成的 BPB 按 512 字节扇区描述几何，固件与 Windows 都会
  /// 认不出文件系统；NTFS 的簇字节数也必须按真实扇区换算。
  final int logicalSector;

  const UsbDisk({
    required this.device,
    this.model,
    this.vendor,
    this.serial,
    required this.sizeBytes,
    required this.removable,
    this.transport,
    this.mountedPoints = const [],
    this.systemDisk = false,
    this.wedged = false,
    this.logicalSector = 512,
  });

  /// 是否 4Kn（4096 字节逻辑扇区）设备。
  bool get is4Kn => logicalSector >= 4096;

  bool get mounted => mountedPoints.isNotEmpty;

  /// 是否可作为写入目标：可移动、不是系统盘、且未僵死。
  bool get safeTarget => removable && !systemDisk && !wedged;

  /// UI 展示名：`SanDisk Ultra 32 GB`。
  String get displayName {
    final who = [vendor, model].whereType<String>().where((s) => s.isNotEmpty).join(' ').trim();
    return who.isEmpty ? device : who;
  }

  /// 人类可读容量（GB 保留一位小数，<1GB 显示 MB）。
  String get sizeLabel {
    if (sizeBytes <= 0) return '未知';
    final gb = sizeBytes / (1024 * 1024 * 1024);
    if (gb >= 1) return gb >= 100 ? '${gb.round()} GB' : '${gb.toStringAsFixed(1)} GB';
    return '${(sizeBytes / (1024 * 1024)).round()} MB';
  }

  /// 从整盘设备推导第一分区节点（`/dev/sdb` → `/dev/sdb1`，
  /// `/dev/nvme0n1` → `/dev/nvme0n1p1`，`/dev/mmcblk0` → `/dev/mmcblk0p1`）。
  String get firstPartition {
    if (device.startsWith('/dev/mmcblk') || device.contains('nvme')) {
      return '${device}p1';
    }
    return '${device}1';
  }

  /// 防呆展示串：让用户明确知道要销毁的是哪块盘。
  String get dangerLabel => '$displayName（$sizeLabel，$device${serial == null ? '' : '，序列号 ${serial!}'}）';

  /// 反序列化（测试与跨进程传递用）。
  static UsbDisk? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final device = raw['device']?.toString() ?? '';
    if (!device.startsWith('/dev/')) return null;
    final size = int.tryParse('${raw['sizeBytes']}') ?? 0;
    if (size < 0) return null;
    return UsbDisk(
      device: device,
      model: raw['model']?.toString(),
      vendor: raw['vendor']?.toString(),
      serial: raw['serial']?.toString(),
      sizeBytes: size,
      removable: raw['removable'] == true,
      transport: raw['transport']?.toString(),
      mountedPoints: [
        if (raw['mountedPoints'] is List)
          for (final m in raw['mountedPoints'] as List)
            if (m.toString().isNotEmpty) m.toString(),
      ],
      systemDisk: raw['systemDisk'] == true,
      wedged: raw['wedged'] == true,
      logicalSector: int.tryParse('${raw['logicalSector']}') ?? 512,
    );
  }

  Map<String, Object> toJson() => {
        'device': device,
        'model': model ?? '',
        'vendor': vendor ?? '',
        'serial': serial ?? '',
        'sizeBytes': sizeBytes,
        'removable': removable,
        'transport': transport ?? '',
        'mountedPoints': mountedPoints,
        'systemDisk': systemDisk,
        'wedged': wedged,
        'logicalSector': logicalSector,
      };
}
