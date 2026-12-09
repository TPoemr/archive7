import 'package:file_selector/file_selector.dart';

import 'file_picker.dart';

/// 桌面端原生文件选择器（Linux / Windows / macOS）。
///
/// 依赖 `file_selector` 官方插件：
/// - Linux：GTK 原生 `GtkFileChooserNative`（走 GTK 内部实现，非 zenity 子进程）
/// - Windows：系统 Common Item Dialog
/// - macOS：系统 NSOpenPanel / NSSavePanel
///
/// `file_selector` 全链路不依赖 `dart:io`，因此本文件也可在 Web 端编译
/// （Web 走 `file_selector_web`，仅能拿到文件名而没有真实磁盘路径）。
class NativeFilePicker implements FilePicker {
  const NativeFilePicker();

  @override
  bool get supportsNativeDialog => true;

  @override
  Future<List<PickedPath>> pick(PickerRequest request, PickerMode mode) async {
    final groups = _typeGroups(request.extensions);

    switch (mode) {
      case PickerMode.file:
        final f = await openFile(
          acceptedTypeGroups: groups,
          initialDirectory: request.initialDirectory,
          confirmButtonText: request.confirmLabel,
        );
        return f == null ? const [] : [_toPicked(f)];
      case PickerMode.multiple:
        final fs = await openFiles(
          acceptedTypeGroups: groups,
          initialDirectory: request.initialDirectory,
          confirmButtonText: request.confirmLabel,
        );
        return fs.map(_toPicked).toList();
      case PickerMode.directory:
        final d = await getDirectoryPath(
          initialDirectory: request.initialDirectory,
          confirmButtonText: request.confirmLabel,
        );
        if (d == null || d.isEmpty) return const [];
        return [
          PickedPath(path: d, name: _basename(d), directory: _dirname(d))
        ];
      case PickerMode.save:
        final loc = await getSaveLocation(
          acceptedTypeGroups: groups,
          initialDirectory: request.initialDirectory,
          suggestedName: request.suggestedName,
          confirmButtonText: request.confirmLabel,
        );
        if (loc == null || loc.path.isEmpty) return const [];
        return [
          PickedPath(
            path: loc.path,
            name: _basename(loc.path),
            directory: _dirname(loc.path),
          ),
        ];
    }
  }

  /// 构造扩展名过滤器组。
  ///
  /// 空列表表示不限类型（Linux 下 `*` 表示全部文件）。
  List<XTypeGroup> _typeGroups(List<String> extensions) {
    if (extensions.isEmpty) {
      return const [
        XTypeGroup(label: '所有文件', extensions: ['*'])
      ];
    }
    return [
      XTypeGroup(
        label: '归档文件',
        extensions: extensions.map((e) => '.$e').toList(),
      ),
    ];
  }

  static PickedPath _toPicked(XFile f) {
    final path = f.path;
    final name = f.name.isNotEmpty ? f.name : _basename(path);
    return PickedPath(
      path: path,
      name: name,
      directory: _dirname(path),
      size: _sizeOf(f),
    );
  }

  /// 文件大小；`XFile.length()` 在 Web 端为异步，故此处无法同步获取。
  static int _sizeOf(XFile f) => -1;

  static String _basename(String p) {
    if (p.isEmpty) return '';
    final i = p.lastIndexOf('/');
    final j = p.lastIndexOf(r'\');
    final k = i > j ? i : j;
    return k < 0 ? p : p.substring(k + 1);
  }

  static String _dirname(String p) {
    if (p.isEmpty) return '';
    final i = p.lastIndexOf('/');
    final j = p.lastIndexOf(r'\');
    final k = i > j ? i : j;
    return k <= 0 ? '/' : p.substring(0, k);
  }
}
