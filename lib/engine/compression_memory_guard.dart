import 'dart:math' as math;

import 'compression_runtime_probe_stub.dart'
    if (dart.library.io) 'compression_runtime_probe_io.dart' as runtime;

/// 当前机器的内存快照。
///
/// [availableBytes] 优先使用 Linux 的 `MemAvailable`，它已经考虑了一部分
/// 可回收缓存，比 `MemFree` 更接近应用实际还能申请的容量。
class HostMemorySnapshot {
  const HostMemorySnapshot({
    required this.totalBytes,
    required this.availableBytes,
    required this.source,
    this.exact = true,
  });

  final int totalBytes;
  final int availableBytes;
  final String source;

  /// 是否来自可靠的系统内存查询。false 时会采用保守回退值。
  final bool exact;

  static HostMemorySnapshot detect() => runtime.detectMemory();
}

/// 一次真实压缩将采用的内存与线程预算。
class CompressionMemoryPlan {
  const CompressionMemoryPlan({
    required this.budgetBytes,
    required this.requestedBytes,
    required this.safeCeilingBytes,
    required this.reserveBytes,
    required this.threads,
    required this.snapshot,
    required this.automatic,
    required this.clamped,
    required this.canStart,
    this.detectedProcessors = 1,
    this.manualThreads = false,
  });

  static const int mib = 1024 * 1024;
  static const int gib = 1024 * mib;
  static const int minimumAvailableToStart = 512 * mib;

  final int budgetBytes;
  final int requestedBytes;
  final int safeCeilingBytes;
  final int reserveBytes;
  final int threads;
  final HostMemorySnapshot snapshot;
  final bool automatic;
  final bool clamped;
  final bool canStart;

  /// 检测到的逻辑处理器数，供 UI 生成线程选项上限。
  final int detectedProcessors;

  /// 线程数是否来自用户手动指定（而非按预算自动推荐）。
  final bool manualThreads;

  /// 使用当前系统快照直接生成计划，供设置页和压缩向导展示。
  static CompressionMemoryPlan forCurrentSystem({
    int? requestedLimitMb,
    int? processorCount,
    int? requestedThreads,
  }) =>
      calculate(
        snapshot: HostMemorySnapshot.detect(),
        processorCount: processorCount ?? runtime.detectedProcessorCount,
        requestedLimitMb: requestedLimitMb,
        automatic: requestedLimitMb == null,
        requestedThreads: requestedThreads,
      );

  /// 根据当前系统内存计算安全预算。
  ///
  /// 这不是对归档大小的估算；7-Zip 的压缩内存主要由字典、工作线程和
  /// 内部缓冲区决定。`-mmemuse` 才是约束这些工作内存的正确开关。
  static CompressionMemoryPlan calculate({
    required HostMemorySnapshot snapshot,
    required int processorCount,
    int? requestedLimitMb,
    bool automatic = true,
    int? requestedThreads,
  }) {
    final total = math.max(snapshot.totalBytes, 1 * gib);
    final available = snapshot.availableBytes.clamp(0, total).toInt();

    // 为桌面、文字输入和渲染保留空间。内存越大的机器最小也预留 768 MiB，
    // 最大预留 2 GiB，避免把整个桌面推到交换区。
    final reserve = (total * 0.15).round().clamp(768 * mib, 2 * gib).toInt();
    final safeCeiling = math.min(total * 0.35, available - reserve).toInt();
    final roundedSafe = _roundDown(
      math.max(256 * mib, safeCeiling),
      256 * mib,
    );

    final requested = requestedLimitMb == null
        ? roundedSafe
        : math.max(256 * mib, requestedLimitMb * mib);
    final budget = _roundDown(math.min(requested, roundedSafe), 256 * mib);
    final cpus = math.max(1, processorCount);
    // 手动线程数优先，但钳制在 1..CPU 数；内存安全由按每线程预算
    // 推导的字典上限保证，线程越多字典越小，总开销不超预算。
    final threads = requestedThreads != null
        ? requestedThreads.clamp(1, cpus).toInt()
        : math.min(cpus, math.min(6, math.max(1, budget ~/ (1 * gib))));

    return CompressionMemoryPlan(
      budgetBytes: budget,
      requestedBytes: requested,
      safeCeilingBytes: roundedSafe,
      reserveBytes: reserve,
      threads: threads,
      snapshot: snapshot,
      automatic: automatic,
      clamped: requested > roundedSafe,
      canStart: available >= minimumAvailableToStart && budget >= 256 * mib,
      detectedProcessors: cpus,
      manualThreads: requestedThreads != null,
    );
  }

  /// 实际传给 7-Zip 的限制参数。
  ///
  /// `-mmt` 从旧版 p7zip 到 7-Zip 25 都支持；`-mmemuse` 只在支持它的
  /// 新版 7-Zip 上加入，避免旧后端把参数误判为未知开关。
  ///
  /// 7z 额外显式传 `-md` 字典上限：实测 7-Zip 25.01 在 `-mx=9`
  /// 下不遵守 `-mmemuse`（512m 上限实测峰值 2.7 GiB），只有显式字典参数
  /// 能可靠约束工作内存。其他格式的编码器不吃 `-md`，不传。
  List<String> switchArguments({
    required bool supportsMemoryUse,
    String format = '7z',
  }) {
    final args = <String>['-mmt=$threads'];
    if (supportsMemoryUse && budgetBytes > 0) {
      final budgetMb = math.max(256, budgetBytes ~/ mib);
      args.add('-mmemuse=${budgetMb}m');
    }
    if (format == '7z') {
      args.add('-md=${dictionaryCapMb}m');
    }
    return args;
  }

  /// 按每线程预算推导的 LZMA2 字典上限（MiB，2 的幂）。
  ///
  /// 实测峰值 RSS 约为字典的 11–12 倍（64m→682 MiB、32m→378 MiB、
  /// 16m→194 MiB），取 13 倍安全系数；上限 64 MiB 保持 `-mx=9` 的
  /// 默认字典不降级，下限 1 MiB 保证极小预算仍可压缩。
  int get dictionaryCapMb {
    final perThreadMb = budgetBytes ~/ mib ~/ math.max(1, threads);
    final raw = math.max(1, perThreadMb ~/ 13);
    var cap = 1;
    while (cap * 2 <= raw && cap < 64) {
      cap *= 2;
    }
    return cap;
  }

  String get budgetLabel => formatBytes(budgetBytes);

  String get requestedLabel => formatBytes(requestedBytes);

  String get reserveLabel => formatBytes(reserveBytes);

  String get policyLabel => automatic ? '自动保护' : '手动上限';

  static int _roundDown(int value, int unit) {
    if (value <= unit) return unit;
    return (value ~/ unit) * unit;
  }

  static String formatBytes(int bytes) {
    if (bytes >= gib) {
      final value = bytes / gib;
      return value == value.roundToDouble()
          ? '${value.round()} GiB'
          : '${value.toStringAsFixed(1)} GiB';
    }
    final value = bytes / mib;
    return value == value.roundToDouble()
        ? '${value.round()} MiB'
        : '${value.toStringAsFixed(0)} MiB';
  }
}

/// 7-Zip 内存限制开关的能力探测。
class SevenZipMemoryCapability {
  const SevenZipMemoryCapability._();

  static bool supportsMemoryUseFromVersion(String output) {
    final match =
        RegExp(r'7-Zip\s+(?:\([^)]+\)\s+)?(\d+)\.(\d+)').firstMatch(output);
    if (match == null) return false;
    final major = int.tryParse(match.group(1) ?? '') ?? 0;
    final minor = int.tryParse(match.group(2) ?? '') ?? 0;
    return major > 25 || (major == 25 && minor >= 1);
  }
}
