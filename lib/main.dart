import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:media_kit/media_kit.dart';
import 'package:provider/provider.dart';

import 'app.dart';
import 'core/diagnostics/crash_reporter.dart';
import 'core/state/app_state.dart';
import 'core/theme/app_theme.dart';

void main(List<String> args) {
  runZonedGuarded(
    () {
      WidgetsFlutterBinding.ensureInitialized();
      CrashReporter.install();
      _initializeMediaKit();

      // Web 端：支持 ?view=…&wizard=…&theme=… 调试路由（自动化截图 / 回归验证）
      if (kIsWeb) {
        mainWithRoute(Uri.base);
        return;
      }
      runApp(Archive7App(arguments: args));
    },
    CrashReporter.recordZone,
  );
}

/// 带调试路由支持的入口。
///
/// 用法：mainWithRoute(Uri.base)
///   ?view=home|browse|tools|tasks|insights|sync|settings
///   &wizard=新建压缩包
///   &theme=light|dark
void mainWithRoute(Uri uri) {
  WidgetsFlutterBinding.ensureInitialized();
  CrashReporter.install();
  _initializeMediaKit();
  final state = AppState();
  state.restoreFromPrefs();
  final route = A7DebugRoute.fromUri(uri, state);
  if (route == null) {
    runApp(const Archive7App());
    return;
  }
  runApp(
    ChangeNotifierProvider<AppState>.value(
      value: state,
      child: MaterialApp(
        title: 'ARCHIVE 7',
        debugShowCheckedModeBanner: false,
        theme: A7ThemeBuilder.build(state.theme(), isDark: state.isDark),
        home: route,
      ),
    ),
  );
}

void _initializeMediaKit() {
  if (kIsWeb) return;
  final executableDir = File(Platform.resolvedExecutable).parent.path;
  final candidates = [
    Platform.environment['LIBMPV_LIBRARY_PATH'],
    '$executableDir/lib/libmpv.so',
    '$executableDir/libmpv.so',
    if (Platform.isWindows) '$executableDir/libmpv.dll',
    if (Platform.isWindows) '$executableDir/lib/libmpv.dll',
  ].whereType<String>();
  for (final candidate in candidates) {
    if (!File(candidate).existsSync()) continue;
    try {
      MediaKit.ensureInitialized(libmpv: candidate);
      return;
    } catch (_) {
      // 继续尝试系统搜索路径；失败时媒体页会给出真实错误。
    }
  }
  try {
    MediaKit.ensureInitialized();
  } catch (_) {
    // 应用其他功能仍可启动；播放页会明确提示缺少 libmpv。
  }
}
