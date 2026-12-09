import 'archive_engine.dart';
import 'ffi_archive_engine_entry.dart';
import 'platform_env_entry.dart';
import 'process_archive_engine_entry.dart';
import 'pure_dart_archive_engine_entry.dart';

/// 引擎工厂：按平台与运行环境自动选型。
///
/// 选型优先级：
/// 1. HarmonyOS / OpenHarmony → FFI 引擎（沙箱禁止执行外部二进制）
/// 2. Linux / Windows / macOS → 进程引擎（调用系统 7zz）
/// 3. Web 或未装 7-Zip → 纯 Dart 降级引擎
///
/// 鸿蒙判定依据（任一命中即视为鸿蒙）：
/// - `FLUTTER_TARGET` 含 `ohos`
/// - 存在 `OHOS_SDK_HOME` / `OHOS_NDK_HOME` 环境变量
///
/// 平台相关实现（`dart:io` / `dart:ffi`）通过条件导入隔离，
/// 保证 Web 端可编译。
class ArchiveEngineFactory {
  const ArchiveEngineFactory._();

  /// 创建当前平台最合适的引擎。
  static ArchiveEngine create() {
    if (_isHarmonyOS) return createFfiEngine();
    if (platformHasFileSystem) return createProcessEngine();
    return createPureDartEngine();
  }

  /// 是否运行在 HarmonyOS / OpenHarmony。
  static bool get _isHarmonyOS {
    final target = platformEnvironment['FLUTTER_TARGET'] ?? '';
    if (target.contains('ohos')) return true;
    if (platformEnvironment.containsKey('OHOS_SDK_HOME')) return true;
    if (platformEnvironment.containsKey('OHOS_NDK_HOME')) return true;
    return false;
  }

  /// 探测可用的引擎列表（供设置页展示）。
  static Future<List<(ArchiveEngine engine, bool available)>> probeAll() async {
    final engines = <ArchiveEngine>[
      if (_isHarmonyOS) createFfiEngine(),
      if (platformHasFileSystem) createProcessEngine(),
      createPureDartEngine(),
    ];
    final out = <(ArchiveEngine, bool)>[];
    for (final e in engines) {
      out.add((e, await e.isAvailable()));
    }
    return out;
  }
}
