import 'dart:io';

import 'package:flutter/foundation.dart' show kIsWeb;

/// 当前平台的环境变量。
///
/// Web 端无 `dart:io`，通过条件导入回退到空实现。
Map<String, String> get platformEnvironment {
  try {
    return Platform.environment;
  } catch (_) {
    return const {};
  }
}

/// 当前平台是否支持文件系统与子进程。
bool get platformHasFileSystem {
  try {
    return !kIsWeb;
  } catch (_) {
    return false;
  }
}
