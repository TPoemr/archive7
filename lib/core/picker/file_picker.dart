/// 文件选择相关的公共模型与抽象接口。
///
/// 本文件**不导入任何平台相关库**（`dart:io` / `file_selector`），
/// 以便在 Web 端与鸿蒙端都能编译。具体实现通过条件导入注入：
/// - `file_picker_entry.dart` → 按平台分发到 native / ohos / web 实现。
library;

/// 文件选择结果。
class PickedPath {
  /// 完整路径（Web 端可能为空——浏览器不授予真实磁盘路径）。
  final String path;

  /// 文件名（含扩展名）。
  final String name;

  /// 所在目录（Web 端可能为空）。
  final String directory;

  /// 文件大小（字节）；未知时为 -1。
  final int size;

  const PickedPath({
    required this.path,
    required this.name,
    this.directory = '',
    this.size = -1,
  });

  /// 是否拿到了可用的真实路径。
  bool get hasPath => path.isNotEmpty;

  @override
  String toString() => 'PickedPath($name, $path)';
}

/// 文件选择模式。
enum PickerMode {
  /// 选择单个文件。
  file,

  /// 选择多个文件。
  multiple,

  /// 选择目录。
  directory,

  /// 另存为（指定输出文件名）。
  save,
}

/// 文件选择请求参数。
class PickerRequest {
  /// 允许的扩展名（不含点，如 `['zip', '7z']`）；为空表示不限。
  final List<String> extensions;

  /// 对话框标题。
  final String title;

  /// 初始目录。
  final String? initialDirectory;

  /// 另存为时的建议文件名。
  final String? suggestedName;

  /// 确认按钮文案。
  final String? confirmLabel;

  const PickerRequest({
    this.extensions = const [],
    this.title = '选择文件',
    this.initialDirectory,
    this.suggestedName,
    this.confirmLabel,
  });
}

/// 文件选择器抽象接口。
///
/// 平台实现：
/// - Linux / Windows / macOS：系统原生对话框（`file_selector` 插件，
///   Linux 走 GTK `GtkFileChooserNative`）
/// - HarmonyOS / OpenHarmony：ArkTS `DocumentViewPicker`（MethodChannel）
/// - Web：应用内文件浏览器（浏览器安全模型不提供真实磁盘路径）
abstract class FilePicker {
  /// 当前平台是否支持原生系统对话框。
  bool get supportsNativeDialog;

  /// 打开选择器。
  ///
  /// 返回空列表表示用户取消。
  Future<List<PickedPath>> pick(PickerRequest request, PickerMode mode);
}
