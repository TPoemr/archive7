/// Web 端平台环境（无 `dart:io`）。
Map<String, String> get platformEnvironment => const {};

/// Web 端不支持文件系统。
bool get platformHasFileSystem => false;
