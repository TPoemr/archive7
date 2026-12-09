import 'dart:convert';
import 'dart:io';

import 'compression_memory_guard.dart';

int get detectedProcessorCount => Platform.numberOfProcessors;

HostMemorySnapshot detectMemory() {
  if (Platform.isLinux) {
    final linux = _readLinuxMemInfo();
    if (linux != null) return linux;
  } else if (Platform.isMacOS) {
    final mac = _readMacMemory();
    if (mac != null) return mac;
  }

  // Windows 和受限平台不执行外部脚本探测。回退到保守的 8 GiB 假设，
  // 自动预算仍会限制在约 2.5 GiB，不会因为读不到内存而放开限制。
  const fallbackTotal = 8 * 1024 * 1024 * 1024;
  return const HostMemorySnapshot(
    totalBytes: fallbackTotal,
    availableBytes: fallbackTotal ~/ 2,
    source: '保守回退值',
    exact: false,
  );
}

HostMemorySnapshot? _readLinuxMemInfo() {
  try {
    final text = File('/proc/meminfo').readAsStringSync();
    final values = <String, int>{};
    for (final line in const LineSplitter().convert(text)) {
      final match =
          RegExp(r'^([^:]+):\s+(\d+)(?:\s+kB)?$').firstMatch(line.trim());
      if (match == null) continue;
      values[match.group(1)!] = (int.tryParse(match.group(2)!) ?? 0) * 1024;
    }
    final total = values['MemTotal'] ?? 0;
    if (total <= 0) return null;
    var available = values['MemAvailable'] ?? 0;
    if (available <= 0) {
      available = (values['MemFree'] ?? 0) +
          (values['Buffers'] ?? 0) +
          (values['Cached'] ?? 0);
    }
    return HostMemorySnapshot(
      totalBytes: total,
      availableBytes: available.clamp(0, total).toInt(),
      source: '/proc/meminfo',
    );
  } catch (_) {
    return null;
  }
}

HostMemorySnapshot? _readMacMemory() {
  try {
    final totalResult = Process.runSync('sysctl', ['-n', 'hw.memsize']);
    final total = int.tryParse('${totalResult.stdout}'.trim()) ?? 0;
    if (total <= 0) return null;

    final vm = Process.runSync('vm_stat', const []);
    final text = '${vm.stdout}';
    final pageSize = int.tryParse(
          RegExp(r'page size of (\d+) bytes').firstMatch(text)?.group(1) ??
              '4096',
        ) ??
        4096;
    int pages(String key) {
      final match = RegExp('$key:\\s+(\\d+)').firstMatch(text);
      return int.tryParse(match?.group(1) ?? '') ?? 0;
    }

    final available = (pages('Pages free') +
            pages('Pages inactive') +
            pages('Pages speculative') +
            pages('Pages purgeable')) *
        pageSize;
    return HostMemorySnapshot(
      totalBytes: total,
      availableBytes: available.clamp(0, total).toInt(),
      source: 'sysctl + vm_stat',
    );
  } catch (_) {
    return null;
  }
}
