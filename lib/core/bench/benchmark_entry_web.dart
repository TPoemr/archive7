import 'benchmark.dart';
import 'benchmark_web.dart';

/// 基准测试工厂（Web 平台：不支持）。
class BenchmarkFactory {
  const BenchmarkFactory._();

  static BenchmarkRunner get instance => const WebBenchmarkRunner();
}
