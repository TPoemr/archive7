import 'compression_memory_guard.dart';

int get detectedProcessorCount => 4;

HostMemorySnapshot detectMemory() {
  const fallbackTotal = 8 * 1024 * 1024 * 1024;
  return const HostMemorySnapshot(
    totalBytes: fallbackTotal,
    availableBytes: fallbackTotal ~/ 2,
    source: '保守回退值',
    exact: false,
  );
}
