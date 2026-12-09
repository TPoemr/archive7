import 'benchmark.dart';
import 'benchmark_io.dart';

/// 基准测试工厂（具备 `dart:io` 的平台）。
class BenchmarkFactory {
  const BenchmarkFactory._();

  static BenchmarkRunner get instance => const IoBenchmarkRunner();
}
