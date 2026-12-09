import 'benchmark.dart';

/// Web 端基准测试：浏览器沙箱无本地文件系统，返回不支持。
class WebBenchmarkRunner implements BenchmarkRunner {
  const WebBenchmarkRunner();

  @override
  bool get supported => false;

  @override
  Future<BenchmarkResult> run() async => BenchmarkResult.unsupported;
}
