// 应用内安装器：平台入口。
// Linux 使用真实目录替换 + 回滚；其他平台诚实返回「不支持」，不伪造成功。
// 沿用项目惯例：默认导出 Web 桩，VM 侧用条件导出覆盖为真实实现。
export 'update_installer_stub.dart'
    if (dart.library.io) 'update_installer_io.dart';
