/// 性能基准测试抽象：隔离 `dart:io`，让向导在 Web 端也能编译。
///
/// 桌面/鸿蒙：现场生成测试数据，真实压缩与解压并计时；
/// Web：无本地文件系统，返回不支持。
library;

/// 基准测试结果。
class BenchmarkResult {
  /// 压缩吞吐（MB/s）。
  final double compressMbps;

  /// 解压吞吐（MB/s）。
  final double extractMbps;

  /// 综合评分（0–100，相对基准的归一化值）。
  final int score;

  /// 压缩率（节省百分比）。
  final int ratio;

  /// 测试数据量（字节）。
  final int dataBytes;

  /// 失败原因（成功时为空）。
  final String? error;

  const BenchmarkResult({
    this.compressMbps = 0,
    this.extractMbps = 0,
    this.score = 0,
    this.ratio = 0,
    this.dataBytes = 0,
    this.error,
  });

  bool get ok => error == null;

  static const unsupported = BenchmarkResult(error: '当前平台不支持本地基准测试');
}

/// 基准测试执行器。
abstract class BenchmarkRunner {
  /// 当前平台是否支持真实基准测试。
  bool get supported;

  /// 执行一次基准测试（生成数据 → 压缩 → 解压 → 计时 → 清理）。
  Future<BenchmarkResult> run();
}
