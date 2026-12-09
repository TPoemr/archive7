import 'package:flutter/material.dart';

import '../../core/picker/file_picker.dart';
import '../../core/picker/dir_reader_entry.dart';
import '../../engine/platform_env_entry.dart';
import '../../core/theme/theme_extension.dart';
import '../../core/theme/tokens.dart';
import '../icons/a7_icons.dart';
import '../views/location_picker_dialog.dart';
import 'controls.dart';

String preferredFilePickerHome(
  Map<String, String> environment,
  bool Function(String path) exists,
) {
  final realHome = environment['HOME'] ?? environment['USERPROFILE'];
  if (realHome != null && realHome.isNotEmpty && exists(realHome)) {
    return realHome;
  }
  for (final candidate in ['/home', '/Users', 'C:\\Users', '/root']) {
    if (exists(candidate)) return candidate;
  }
  return '/';
}

/// 目录中的一个条目。
class _DirEntry {
  final String name;
  final String path;
  final bool isDirectory;
  final int size;

  const _DirEntry({
    required this.name,
    required this.path,
    required this.isDirectory,
    this.size = 0,
  });
}

/// 应用内文件浏览器对话框。
///
/// 用途：
/// 1. **Web 端降级** —— 浏览器不授予真实磁盘路径时，用它列出可选条目
///    （通过 `dart:html` 的 File API 上传，或由用户手动填写路径）
/// 2. **桌面端补充** —— 提供「快速访问」目录（家目录 / 桌面 / 下载 / 文档）
///    与路径直接输入，避免每次都弹系统对话框
///
/// 返回值：用户选中的路径列表；取消返回空列表。
class A7FilePickerDialog extends StatefulWidget {
  /// 选择模式。
  final PickerMode mode;

  /// 允许的扩展名（不含点）。
  final List<String> extensions;

  /// 对话框标题。
  final String title;

  /// 初始目录。
  final String? initialDirectory;

  /// 建议文件名（另存为模式）。
  final String? suggestedName;

  /// 是否允许把「当前所在目录」作为选择结果。
  ///
  /// 用于压缩向导：目录本身可以作为压缩输入，而文件模式下列表项
  /// 点击目录是「进入」而非「选中」，无法选中文件夹。
  final bool allowDirectory;

  const A7FilePickerDialog({
    super.key,
    this.mode = PickerMode.file,
    this.extensions = const [],
    this.title = '选择文件',
    this.initialDirectory,
    this.suggestedName,
    this.allowDirectory = false,
  });

  /// 弹出对话框并返回选中的路径列表。
  static Future<List<PickedPath>> show(
    BuildContext context, {
    PickerMode mode = PickerMode.file,
    List<String> extensions = const [],
    String title = '选择文件',
    String? initialDirectory,
    String? suggestedName,
    bool allowDirectory = false,
  }) async {
    final r = await showDialog<List<PickedPath>>(
      context: context,
      builder: (ctx) => A7FilePickerDialog(
        mode: mode,
        extensions: extensions,
        title: title,
        initialDirectory: initialDirectory,
        suggestedName: suggestedName,
        allowDirectory: allowDirectory,
      ),
    );
    return r ?? const [];
  }

  @override
  State<A7FilePickerDialog> createState() => _A7FilePickerDialogState();
}

class _A7FilePickerDialogState extends State<A7FilePickerDialog> {
  /// 当前目录。
  String _dir = '/';

  /// 当前目录的条目。
  List<_DirEntry> _entries = const [];

  /// 是否正在加载。
  bool _loading = false;

  /// 加载错误。
  String? _error;

  /// 手动输入的路径。
  final TextEditingController _manual = TextEditingController();

  /// 多选模式下已选中的文件。
  final Set<String> _selected = {};

  @override
  void initState() {
    super.initState();
    _dir = widget.initialDirectory ?? _homeDir();
    _manual.text = _dir;
    _load();
  }

  @override
  void dispose() {
    _manual.dispose();
    super.dispose();
  }

  /// 家目录（尽力猜测；Web 端无 dart:io 时回退到根）。
  String _homeDir() {
    return preferredFilePickerHome(platformEnvironment, _dirExists);
  }

  bool _dirExists(String p) => DirReaderFactory.instance.exists(p);

  /// 加载当前目录。
  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final raw = await DirReaderFactory.instance.list(_dir);
      if (raw.isEmpty && !DirReaderFactory.instance.exists(_dir)) {
        if (!mounted) return;
        setState(() {
          _entries = const [];
          _error = '目录不存在或不可读：$_dir';
          _loading = false;
        });
        return;
      }
      final out = raw
          .map((e) => _DirEntry(
                name: e.name,
                path: e.path,
                isDirectory: e.isDirectory,
                size: e.size,
              ))
          .toList();
      if (!mounted) return;
      setState(() {
        _entries = out;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _entries = const [];
        _error = '读取目录失败：$e';
        _loading = false;
      });
    }
  }

  /// 进入子目录。
  void _enter(String path) {
    setState(() {
      _dir = path;
      _manual.text = path;
    });
    _load();
  }

  /// 返回上一级。
  void _up() {
    final p = _dir;
    final i = p.lastIndexOf('/');
    if (i <= 0) return;
    _enter(p.substring(0, i));
  }

  /// 当前模式下允许选中该条目吗。
  bool _selectable(_DirEntry e) {
    if (widget.mode == PickerMode.directory) return e.isDirectory;
    if (e.isDirectory) return false;
    if (widget.extensions.isEmpty) return true;
    final lower = e.name.toLowerCase();
    return widget.extensions.any((x) => lower.endsWith('.$x'));
  }

  /// 是否在当前扩展名过滤下**显示**该条目。
  ///
  /// 目录始终显示（用于导航）；文件仅在匹配过滤条件时显示。
  /// 这与原生文件对话框的行为一致，避免一屏混杂大量无关文件。
  bool _visible(_DirEntry e) {
    if (e.isDirectory) return true;
    if (widget.extensions.isEmpty) return true;
    final lower = e.name.toLowerCase();
    return widget.extensions.any((x) => lower.endsWith('.$x'));
  }

  /// 面包屑路径。
  List<String> get _crumbs {
    final parts = _dir.split('/').where((s) => s.isNotEmpty).toList();
    final out = <String>['/'];
    var acc = '';
    for (final p in parts) {
      acc = '$acc/$p';
      out.add(acc);
    }
    return out;
  }

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    final multi = widget.mode == PickerMode.multiple;

    return Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.all(24),
      child: Container(
        width: 720,
        height: 540,
        decoration: BoxDecoration(
          color: a7.panel,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: a7.line),
          boxShadow: a7.shadow3,
        ),
        clipBehavior: Clip.antiAlias,
        child: Column(
          children: [
            _header(context),
            _pathBar(context),
            const Divider(height: 1, color: Color(0x1AFFFFFF)),
            Expanded(child: _list(context)),
            _footer(context, multi),
          ],
        ),
      ),
    );
  }

  Widget _header(BuildContext context) {
    final a7 = context.a7;
    return Container(
      height: 52,
      padding: const EdgeInsets.symmetric(horizontal: 16),
      decoration: BoxDecoration(
        color: a7.panel2,
        border: Border(bottom: BorderSide(color: a7.line)),
      ),
      child: Row(
        children: [
          A7Icon(A7Icons.folder, size: 16, color: a7.brand),
          const SizedBox(width: 9),
          Text(
            widget.title,
            style: TextStyle(
              fontSize: 13.5,
              fontWeight: FontWeight.w600,
              color: a7.t1,
              fontFamily: 'Inter',
            ),
          ),
          const Spacer(),
          A7IconButton(
            icon: A7Icons.x,
            size: 30,
            tooltip: '关闭',
            onTap: () => Navigator.pop(context, const <PickedPath>[]),
          ),
        ],
      ),
    );
  }

  /// 从「本地磁盘」入口选择挂载盘，直接进入其挂载点。
  Future<void> _showDiskPicker(BuildContext context) async {
    await showDialog<void>(
      context: context,
      builder: (_) => LocationPickerDialog(
        onOpen: (path) => _enter(path),
      ),
    );
  }

  Widget _pathBar(BuildContext context) {
    final a7 = context.a7;
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      color: a7.panel2,
      child: Column(
        children: [
          // 面包屑
          SizedBox(
            height: 26,
            child: ListView(
              scrollDirection: Axis.horizontal,
              children: [
                InkWell(
                  onTap: () => _showDiskPicker(context),
                  borderRadius: BorderRadius.circular(5),
                  child: Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.storage_outlined, size: 13, color: a7.brand),
                        const SizedBox(width: 4),
                        Text('本地磁盘',
                            style: TextStyle(
                                fontSize: 11.5, color: a7.brand)),
                      ],
                    ),
                  ),
                ),
                for (var i = 0; i < _crumbs.length; i++)
                  Row(
                    children: [
                      if (i > 0) A7Icon(A7Icons.right, size: 11, color: a7.t4),
                      InkWell(
                        onTap: () => _enter(_crumbs[i]),
                        borderRadius: BorderRadius.circular(5),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 4,
                          ),
                          child: Text(
                            i == 0 ? '根目录' : _crumbs[i].split('/').last,
                            style: TextStyle(
                              fontSize: 11.5,
                              color: i == _crumbs.length - 1 ? a7.t1 : a7.t2,
                              fontWeight: i == _crumbs.length - 1
                                  ? FontWeight.w600
                                  : FontWeight.w400,
                              fontFamily: 'Inter',
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
              ],
            ),
          ),
          const SizedBox(height: 8),
          // 手动路径输入 + 快捷操作
          Row(
            children: [
              A7IconButton(
                icon: A7Icons.left,
                size: 30,
                tooltip: '上一级',
                onTap: _up,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Container(
                  height: 32,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  decoration: BoxDecoration(
                    color: a7.bg,
                    borderRadius: BorderRadius.circular(7),
                    border: Border.all(color: a7.line),
                  ),
                  alignment: Alignment.centerLeft,
                  child: TextField(
                    controller: _manual,
                    style: TextStyle(
                      fontSize: 12,
                      color: a7.t1,
                      fontFamily: 'Inter',
                    ),
                    decoration: InputDecoration(
                      isDense: true,
                      border: InputBorder.none,
                      hintText: '输入绝对路径，例如 /home/user/Downloads',
                      hintStyle: TextStyle(
                        fontSize: 12,
                        color: a7.t4,
                        fontFamily: 'Inter',
                      ),
                    ),
                    onSubmitted: (v) => _enter(v.trim()),
                  ),
                ),
              ),
              const SizedBox(width: 6),
              A7IconButton(
                icon: A7Icons.refresh,
                size: 30,
                tooltip: '转到该路径',
                onTap: () => _enter(_manual.text.trim()),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _list(BuildContext context) {
    final a7 = context.a7;

    if (_loading) {
      return const Center(
        child: SizedBox(
          height: 22,
          width: 22,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
      );
    }

    if (_error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(28),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              A7Icon(A7Icons.alert, size: 22, color: a7.amber),
              const SizedBox(height: 10),
              Text(
                _error!,
                textAlign: TextAlign.center,
                style:
                    TextStyle(fontSize: 12, color: a7.t2, fontFamily: 'Inter'),
              ),
              const SizedBox(height: 12),
              A7ToolButton(
                label: '返回上一级',
                icon: A7Icons.left,
                onTap: _up,
              ),
            ],
          ),
        ),
      );
    }

    // 按扩展名过滤后的可见条目
    final visible = _entries.where(_visible).toList();

    if (visible.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const A7Icon(A7Icons.search, size: 22, color: A7Colors.t4),
              const SizedBox(height: 10),
              Text(
                widget.extensions.isEmpty ? '此目录为空' : '此目录没有匹配的文件',
                style:
                    TextStyle(fontSize: 12, color: a7.t4, fontFamily: 'Inter'),
              ),
            ],
          ),
        ),
      );
    }

    return ListView.builder(
      padding: const EdgeInsets.symmetric(vertical: 4),
      itemCount: visible.length,
      itemBuilder: (ctx, i) {
        final e = visible[i];
        final sel = _selected.contains(e.path);
        final selectable = _selectable(e);
        return InkWell(
          onTap: () {
            if (e.isDirectory) {
              _enter(e.path);
            } else if (selectable) {
              if (widget.mode == PickerMode.multiple) {
                setState(() {
                  if (sel) {
                    _selected.remove(e.path);
                  } else {
                    _selected.add(e.path);
                  }
                });
              } else {
                Navigator.pop(context, [
                  PickedPath(
                    path: e.path,
                    name: e.name,
                    directory: _parentOf(e.path),
                    size: e.size,
                  ),
                ]);
              }
            }
          },
          onDoubleTap: e.isDirectory ? () => _enter(e.path) : null,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            color: sel ? a7.soft : Colors.transparent,
            child: Row(
              children: [
                A7Icon(
                  e.isDirectory ? A7Icons.folder : A7Icons.file,
                  size: 14,
                  color:
                      e.isDirectory ? a7.brand : (selectable ? a7.t2 : a7.t4),
                ),
                const SizedBox(width: 9),
                Expanded(
                  child: Text(
                    e.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12.5,
                      color: selectable ? a7.t1 : a7.t3,
                      fontFamily: 'Inter',
                    ),
                  ),
                ),
                if (!e.isDirectory) ...[
                  const SizedBox(width: 8),
                  Text(
                    _fmtSize(e.size),
                    style: TextStyle(
                      fontSize: 11,
                      color: a7.t4,
                      fontFamily: 'Inter',
                    ),
                  ),
                ],
                if (widget.mode == PickerMode.multiple && selectable) ...[
                  const SizedBox(width: 8),
                  Icon(
                    sel ? Icons.check_circle : Icons.circle_outlined,
                    size: 15,
                    color: sel ? a7.brand : a7.t4,
                  ),
                ],
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _footer(BuildContext context, bool multi) {
    final a7 = context.a7;
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
      decoration: BoxDecoration(
        color: a7.panel2,
        border: Border(top: BorderSide(color: a7.line)),
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(
              multi ? '已选 ${_selected.length} 项' : '当前：$_dir',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style:
                  TextStyle(fontSize: 11.5, color: a7.t3, fontFamily: 'Inter'),
            ),
          ),
          if (multi)
            A7ToolButton(
              label: '确认选择',
              icon: A7Icons.check,
              onTap: () {
                final out = _selected
                    .map((p) => PickedPath(
                          path: p,
                          name: p.split('/').last,
                          directory: _parentOf(p),
                        ))
                    .toList();
                Navigator.pop(context, out);
              },
            ),
          if (widget.allowDirectory && widget.mode != PickerMode.directory) ...[
            const SizedBox(width: 8),
            A7ToolButton(
              label: '选当前文件夹',
              icon: A7Icons.folder,
              onTap: () => Navigator.pop(context, [
                PickedPath(
                  path: _dir,
                  name: _baseNameOf(_dir),
                  directory: _parentOf(_dir),
                ),
              ]),
            ),
          ],
          if (!multi && widget.mode == PickerMode.directory)
            A7ToolButton(
              label: '选择此目录',
              icon: A7Icons.folder,
              onTap: () => Navigator.pop(context, [
                PickedPath(
                  path: _dir,
                  name: _dir.split('/').last,
                  directory: _parentOf(_dir),
                ),
              ]),
            ),
          const SizedBox(width: 8),
          A7ToolButton(
            label: '取消',
            icon: A7Icons.x,
            onTap: () => Navigator.pop(context, const <PickedPath>[]),
          ),
        ],
      ),
    );
  }

  static String _parentOf(String p) {
    final i = p.lastIndexOf('/');
    return i <= 0 ? '/' : p.substring(0, i);
  }

  /// 取路径最后一段（根目录返回 `/`）。
  static String _baseNameOf(String p) {
    final i = p.lastIndexOf('/');
    if (i < 0) return p;
    if (i == p.length - 1) return '/';
    return p.substring(i + 1);
  }

  static String _fmtSize(int b) {
    if (b < 0) return '—';
    if (b < 1024) return '$b B';
    if (b < 1024 * 1024) return '${(b / 1024).toStringAsFixed(1)} KB';
    if (b < 1024 * 1024 * 1024) {
      return '${(b / 1024 / 1024).toStringAsFixed(1)} MB';
    }
    return '${(b / 1024 / 1024 / 1024).toStringAsFixed(2)} GB';
  }
}
