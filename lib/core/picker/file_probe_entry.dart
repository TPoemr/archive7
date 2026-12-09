/// 文件查询的条件导出入口。
///
/// 同时导出 [FileProbe] 接口与 [FileProbeFactory] 工厂，
/// 便于调用方一处引入即可。
library;
export 'file_probe.dart';
export 'file_probe_factory_web.dart'
    if (dart.library.io) 'file_probe_factory_io.dart';
