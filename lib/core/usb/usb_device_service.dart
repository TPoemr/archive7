import 'dart:convert';
import 'dart:io';

import 'usb_device.dart';

/// USB 磁盘枚举服务。
///
/// 基于 `lsblk -J`（util-linux，桌面发行版必装），把 **disk 层级**的设备
/// 整理成 [UsbDisk]；分区挂载点向上汇聚到所属盘。系统盘判定读取内核
/// `/proc/mounts`，比单看 lsblk 的 RM 位更可靠（RM 位偶发误报，且
/// 固定硬盘被误标 removable 的后果是毁灭性的——宁可多杀目标）。
class UsbDeviceService {
  const UsbDeviceService._();

  static bool get supported => Platform.isLinux;

  /// lsblk 列集：LOG-SEC = 逻辑扇区大小（4Kn 盘为 4096）。
  static const _columns = 'PATH,TYPE,SIZE,MODEL,VENDOR,SERIAL,RM,TRAN,MOUNTPOINT,LOG-SEC';
  static const _legacyColumns = 'PATH,TYPE,SIZE,MODEL,VENDOR,SERIAL,RM,TRAN,MOUNTPOINT';

  /// 枚举全部整盘设备（含固定盘；UI 用 [UsbDisk.safeTarget] 过滤）。
  ///
  /// 枚举失败（无 lsblk / 权限异常）返回空列表并带原因，不抛异常。
  static Future<UsbEnumeration> listAll() async {
    if (!supported) {
      return const UsbEnumeration(disks: [], reason: '当前平台不支持（仅 Linux）');
    }
    final systemDisks = _systemDiskNames();
    try {
      // LOG-SEC 需要 util-linux ≥ 2.30；老系统整条命令会失败，
      // 此时退回不带该列的列集（扇区大小按 512 处理）。
      var result = await Process.run('lsblk', ['-J', '-b', '-o', _columns]);
      if (result.exitCode != 0) {
        result = await Process.run('lsblk', ['-J', '-b', '-o', _legacyColumns]);
      }
      if (result.exitCode != 0) {
        return UsbEnumeration(disks: const [], reason: 'lsblk 退出码 ${result.exitCode}');
      }
      final root = jsonDecode('${result.stdout}');
      if (root is! Map || root['blockdevices'] is! List) {
        return const UsbEnumeration(disks: [], reason: 'lsblk 输出格式异常');
      }
      final disks = <UsbDisk>[];
      for (final node in root['blockdevices'] as List) {
        if (node is! Map || node['type']?.toString() != 'disk') continue;
        final device = node['path']?.toString() ?? '';
        if (!device.startsWith('/dev/')) continue;
        // 虚拟块设备（内存压缩盘/ram/loop）不是物理目标。
        // 注意 lsblk -o 未请求 NAME，用 PATH 的末段判断。
        final name = device.split('/').last;
        if (name.startsWith('zram') ||
            name.startsWith('ram') ||
            name.startsWith('loop')) {
          continue;
        }
        // 排除 zram / 内存盘等无 MODEL 无 SIZE 的虚拟块设备。
        final size = int.tryParse('${node['size'] ?? ''}') ?? 0;
        final rm = node['rm'] == true || node['rm']?.toString() == '1';
        final tran = node['tran']?.toString();
        // 非 removable 且非 USB 传输的盘仍然列出（供诊断），UI 过滤即可；
        // 但 zram/loop 类型已在上面按 type=disk 排除。
        final mounts = <String>[];
        _collectMounts(node, mounts);
        disks.add(UsbDisk(
          device: device,
          model: _cleanOrNull(node['model']),
          vendor: _cleanOrNull(node['vendor']),
          serial: _cleanOrNull(node['serial']),
          sizeBytes: size,
          removable: rm || tran == 'usb',
          transport: tran,
          mountedPoints: mounts,
          systemDisk: systemDisks.contains(device),
          logicalSector: logicalSectorFromNode(node),
        ));
      }
      await _markWedged(disks);
      disks.sort((a, b) {
        if (a.safeTarget != b.safeTarget) return a.safeTarget ? -1 : 1;
        return a.device.compareTo(b.device);
      });
      return UsbEnumeration(disks: disks);
    } catch (e) {
      return UsbEnumeration(disks: const [], reason: '$e');
    }
  }

  /// 僵死设备检测：间隔采样两次 /proc/diskstats，在途 I/O 两次均 > 0
  /// 的盘判定为僵死（写入永远无法完成，任何访问都会卡死在内核
  /// D 状态且不可中断，包括我们的 helper）。典型成因：U 盘写入中途
  /// 被拔出 / 掉电 / 闪存控制器挂死。判定为 wedged 后 UI 拒绝作为
  /// 目标并提示重新插拔。
  static Future<void> _markWedged(List<UsbDisk> disks) async {
    if (disks.isEmpty) return;
    try {
      final first = parseInFlight(File('/proc/diskstats').readAsStringSync());
      await Future<void>.delayed(const Duration(milliseconds: 250));
      final second = parseInFlight(File('/proc/diskstats').readAsStringSync());
      for (var i = 0; i < disks.length; i++) {
        final name = disks[i].device.split('/').last;
        if ((first[name] ?? 0) > 0 && (second[name] ?? 0) > 0) {
          final d = disks[i];
          disks[i] = UsbDisk(
            device: d.device,
            model: d.model,
            vendor: d.vendor,
            serial: d.serial,
            sizeBytes: d.sizeBytes,
            removable: d.removable,
            transport: d.transport,
            mountedPoints: d.mountedPoints,
            systemDisk: d.systemDisk,
            wedged: true,
            logicalSector: d.logicalSector,
          );
        }
      }
    } catch (_) {
      // diskstats 读取失败不阻塞枚举（宁可不标记，不误伤）。
    }
  }

  /// 解析 /proc/diskstats：设备名 → 在途 I/O 数（第 12 列）。
  /// 提取为顶级函数以便单元测试。
  static Map<String, int> parseInFlight(String diskstats) {
    final out = <String, int>{};
    for (final line in const LineSplitter().convert(diskstats)) {
      final parts = line.trim().split(RegExp(r'\s+'));
      if (parts.length < 12) continue;
      final n = int.tryParse(parts[11]) ?? 0;
      out[parts[2]] = n;
    }
    return out;
  }

  /// 只返回可作为写入目标的设备。
  static Future<List<UsbDisk>> listTargets() async =>
      (await listAll()).disks.where((d) => d.safeTarget).toList();

  static String? _cleanOrNull(Object? raw) {
    final s = raw?.toString().trim() ?? '';
    return s.isEmpty ? null : s;
  }

  static void _collectMounts(Map node, List<String> out) {
    final mp = node['mountpoint']?.toString();
    if (mp != null && mp.isNotEmpty && mp != '[SWAP]') out.add(mp);
    final children = node['children'];
    if (children is List) {
      for (final c in children) {
        if (c is Map) _collectMounts(c, out);
      }
    }
  }

  /// 从内核挂载表推断系统盘（根分区 / swap / /boot / /efi 所在整盘）。
  ///
  /// 返回整盘设备名集合，如 `{/dev/sda, /dev/nvme0n1}`。
  /// 提取为顶级函数以便直接注入测试（[listAll] 与防呆判定共用）。
  static Set<String> _systemDiskNames() {
    final disks = systemDisksFromMounts(_readMounts());
    // /proc/mounts 不含 swap 设备——它们在 /proc/swaps。
    try {
      for (final line in File('/proc/swaps').readAsLinesSync()) {
        final fields = line.split(RegExp(r'\s+'));
        if (fields.isNotEmpty && fields.first.startsWith('/dev/')) {
          disks.add(_wholeDiskOf(fields.first));
        }
      }
    } catch (_) {
      // 无 swaps 文件（swap 关闭）时忽略。
    }
    return disks;
  }

  static String _readMounts() {
    try {
      return File('/proc/mounts').readAsStringSync();
    } catch (_) {
      return '';
    }
  }
}

/// 一次枚举结果：设备列表 + 失败原因（成功时为空）。
class UsbEnumeration {
  final List<UsbDisk> disks;

  /// 枚举失败的原因；空串表示成功。
  final String reason;

  const UsbEnumeration({required this.disks, this.reason = ''});

  bool get ok => reason.isEmpty;
}

/// 由 `lsblk -J` 的单个设备节点读取逻辑扇区大小（纯函数，便于测试）。
///
/// lsblk 的 JSON 键名是列名小写：`LOG-SEC` → `log-sec`。缺列（老版
/// util-linux）或取值异常时按传统 512 字节处理 —— 宁可当普通盘处理，
/// 也不能把 512 盘误判成 4Kn（那样 mkfs -S 4096 会直接失败）。
int logicalSectorFromNode(Map node) {
  final raw = node['log-sec'] ?? node['log_sec'] ?? node['logicalSector'];
  final value = raw is int ? raw : int.tryParse('${raw ?? ''}');
  if (value == null) return 512;
  // 只有明确的 4096（及 2048/1024 这类合法值）才采信。
  return const {1024, 2048, 4096}.contains(value) ? value : 512;
}

/// 由挂载表内容计算系统盘集合（纯函数，便于测试）。
///
/// 规则：挂载点为 `/`、`/boot`、`/boot/efi`、`/efi` 的块设备，
/// 以及 swap 设备，向上取整盘名（剥掉分区号）。
Set<String> systemDisksFromMounts(String mountsText) {
  const criticalMounts = {'/', '/boot', '/boot/efi', '/efi'};
  final disks = <String>{};
  for (final line in mountsText.split('\n')) {
    final fields = line.split(RegExp(r'\s+'));
    if (fields.length < 3) continue;
    final source = fields[0];
    final mountPoint = fields[1];
    final fsType = fields[2];
    if (!source.startsWith('/dev/')) continue;
    // 跳过虚拟文件系统（tmpfs / overlay 等 source 不是块设备）。
    const virtualFs = {'tmpfs', 'devtmpfs', 'proc', 'sysfs', 'overlay', 'squashfs', 'efivarfs'};
    if (virtualFs.contains(fsType)) continue;
    final isSwap = mountPoint == '[SWAP]' || fsType == 'swap';
    if (criticalMounts.contains(mountPoint) || isSwap) {
      disks.add(_wholeDiskOf(source));
    }
  }
  return disks;
}

/// `/dev/sda3` → `/dev/sda`；`/dev/nvme0n1p3` → `/dev/nvme0n1`；
/// `/dev/mmcblk0p2` → `/dev/mmcblk0`。
String _wholeDiskOf(String partPath) {
  final name = partPath.substring('/dev/'.length);
  // NVMe / MMC 分区形如 xxxpN。
  final pMatch = RegExp(r'^(.*[0-9])p[0-9]+$').firstMatch(name);
  if (pMatch != null) return '/dev/${pMatch.group(1)}';
  // 传统 sdXN / hdXN / vdXN。
  final m = RegExp(r'^(.*[a-z])[0-9]+$').firstMatch(name);
  if (m != null) return '/dev/${m.group(1)}';
  return '/dev/$name';
}
