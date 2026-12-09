import '../../engine/platform_env_entry.dart';
import 'file_picker.dart';
import 'file_picker_native.dart';
import 'file_picker_ohos.dart';

/// 文件选择器工厂：按平台自动选型。
///
/// 选型优先级：
/// 1. HarmonyOS / OpenHarmony → ArkTS `DocumentViewPicker`（MethodChannel）
/// 2. Linux / Windows / macOS → 系统原生对话框（`file_selector`）
/// 3. Web → 原生对话框可弹（`file_selector_web`），但浏览器安全模型
///    不授予真实磁盘路径，应用需回退到「应用内文件浏览器」并明确告知用户
///
/// 鸿蒙判定依据（与 `ArchiveEngineFactory` 保持一致）：
/// - `FLUTTER_TARGET` 含 `ohos`
/// - 存在 `OHOS_SDK_HOME` / `OHOS_NDK_HOME` 环境变量
class FilePickerFactory {
  const FilePickerFactory._();

  /// 当前平台的原生文件选择器实例。
  static FilePicker get instance =>
      _isHarmonyOS ? const OhosFilePicker() : const NativeFilePicker();

  /// 是否运行在 HarmonyOS / OpenHarmony。
  static bool get _isHarmonyOS {
    final target = platformEnvironment['FLUTTER_TARGET'] ?? '';
    if (target.contains('ohos')) return true;
    if (platformEnvironment.containsKey('OHOS_SDK_HOME')) return true;
    if (platformEnvironment.containsKey('OHOS_NDK_HOME')) return true;
    return false;
  }
}
