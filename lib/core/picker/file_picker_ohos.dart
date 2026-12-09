import 'dart:async';

import 'package:flutter/services.dart';

import 'file_picker.dart';

/// 鸿蒙端文件选择器：通过 MethodChannel 调 ArkTS 的 `DocumentViewPicker`。
///
/// ArkTS 侧实现位于 `ohos/entry/src/main/ets/`，
/// 通过 `MethodChannel('com.archive7.studio/file_picker')` 通信。
///
/// 通道方法：
/// - `pickFile` → `{ path, name, directory, size }`
/// - `pickFiles` → `{ paths: [{ path, name, directory, size }] }`
/// - `pickDirectory` → `{ path, name, directory }`
///
/// 任一方法在 ArkTS 侧未实现或用户取消时返回 `null`。
class OhosFilePicker implements FilePicker {
  const OhosFilePicker();

  /// MethodChannel 名称（与 ArkTS 侧保持一致）。
  static const String channelName = 'com.archive7.studio/file_picker';

  @override
  bool get supportsNativeDialog => true;

  @override
  Future<List<PickedPath>> pick(PickerRequest request, PickerMode mode) async {
    const channel = MethodChannel(channelName);

    try {
      switch (mode) {
        case PickerMode.file:
          final r = await channel.invokeMethod<Map<Object?, Object?>>(
            'pickFile',
            _args(request),
          );
          return _one(r);

        case PickerMode.multiple:
          final r = await channel.invokeMethod<Map<Object?, Object?>>(
            'pickFiles',
            _args(request),
          );
          final list = r?['paths'];
          if (list is! List) return const [];
          return list.whereType<Map<Object?, Object?>>().map(_fromMap).toList();

        case PickerMode.directory:
          final r = await channel.invokeMethod<Map<Object?, Object?>>(
            'pickDirectory',
            _args(request),
          );
          return _one(r);

        case PickerMode.save:
          final r = await channel.invokeMethod<Map<Object?, Object?>>(
            'pickSaveLocation',
            _args(request),
          );
          return _one(r);
      }
    } on MissingPluginException {
      // ArkTS 侧未实现该方法（鸿蒙打包未包含 picker 能力）
      return const [];
    } on PlatformException {
      return const [];
    }
  }

  static Map<String, Object?> _args(PickerRequest request) => {
        'title': request.title,
        'extensions': request.extensions,
        'initialDirectory': request.initialDirectory,
        'suggestedName': request.suggestedName,
        'confirmLabel': request.confirmLabel,
      };

  static List<PickedPath> _one(Map<Object?, Object?>? r) {
    if (r == null) return const [];
    final p = _fromMap(r);
    if (p.path.isEmpty) return const [];
    return [p];
  }

  static PickedPath _fromMap(Map<Object?, Object?> m) {
    return PickedPath(
      path: (m['path'] as String?) ?? '',
      name: (m['name'] as String?) ?? '',
      directory: (m['directory'] as String?) ?? '',
      size: (m['size'] as int?) ?? -1,
    );
  }
}
