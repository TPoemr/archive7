import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../core/files/system_open_service.dart';
import '../../core/state/app_state.dart';
import '../../core/theme/theme_extension.dart';
import '../../engine/archive_engine.dart';
import '../icons/a7_icons.dart';
import 'archive_media_player.dart';

/// 归档条目预览：图片/文本直接读取，音视频先完整提取到临时文件再播放。
///
/// 支持同组条目导航（上一张/下一张 + 方向键）：调用方传入
/// [siblings] 与 [initialIndex]，对话框内部按索引切换并缓存已提取文件。
class ArchiveEntryPreviewDialog extends StatefulWidget {
  final String archivePath;
  final String entryPath;
  final String entryName;
  final String? password;

  /// 同组可预览条目（与检查器文件清单同序）；null = 单条目模式。
  final List<ArchiveEntry>? siblings;

  /// [siblings] 中本条目的下标。
  final int initialIndex;

  const ArchiveEntryPreviewDialog({
    super.key,
    required this.archivePath,
    required this.entryPath,
    required this.entryName,
    this.password,
    this.siblings,
    this.initialIndex = 0,
  });

  @override
  State<ArchiveEntryPreviewDialog> createState() =>
      _ArchiveEntryPreviewDialogState();
}

class _ArchiveEntryPreviewDialogState extends State<ArchiveEntryPreviewDialog> {
  final List<Directory> _temps = [];
  final Map<int, String> _extractCache = {};
  Future<String>? _extracted;
  Future<List<int>>? _bytes;
  String? _pw;
  late int _index;
  int get _total => widget.siblings?.length ?? 1;

  static const _images = {'png', 'jpg', 'jpeg', 'gif', 'bmp', 'webp'};
  static const _media = {
    'mp3',
    'm4a',
    'aac',
    'flac',
    'ogg',
    'opus',
    'wav',
    'wma',
    'ape',
    'mp4',
    'mkv',
    'mov',
    'avi',
    'webm',
    'm4v',
    'flv',
    'wmv',
  };
  static const _video = {
    'mp4',
    'mkv',
    'mov',
    'avi',
    'webm',
    'm4v',
    'flv',
    'wmv',
  };
  static const _external = {
    'pdf',
    'doc',
    'docx',
    'xls',
    'xlsx',
    'ppt',
    'pptx',
    'odt',
    'ods',
    'odp',
    'zip',
    '7z',
    'rar',
    'tar',
    'gz',
  };

  String get _currentName =>
      widget.siblings?[widgetSafeIndex].name ?? widget.entryName;
  String get _currentPath =>
      widget.siblings?[widgetSafeIndex].path ?? widget.entryPath;

  /// siblings 存在时使用内部索引，否则恒为 0。
  int get widgetSafeIndex =>
      widget.siblings == null ? 0 : _index.clamp(0, widget.siblings!.length - 1);

  String get _ext {
    final name = _currentName.toLowerCase();
    final dot = name.lastIndexOf('.');
    return dot >= 0 ? name.substring(dot + 1) : '';
  }

  @override
  void initState() {
    super.initState();
    _index = widget.initialIndex;
    if (widget.password != null) {
      _begin(widget.password);
    } else {
      // 密码本自动匹配：与检查器/任务预览同一口径。
      context
          .read<AppState>()
          .lookupVaultEntry(widget.archivePath)
          .then((v) {
        if (mounted) setState(() => _begin(v));
      }).catchError((Object _) {
        if (mounted) setState(() => _begin(null));
      });
    }
  }

  void _begin(String? pw) {
    _pw = pw;
    _extracted = null;
    _bytes = null;
    // 图片必须全量提取：免解压直读有 2 MB 上限，手机照片远超它，
    // 截断的 JPEG 必然解码失败。文本保留截断直读（免落盘）。
    // 媒体走 HTTP 流式播放，不再全量提取到临时文件。
    if (_media.contains(_ext)) return;
    if (_images.contains(_ext) || _external.contains(_ext)) {
      _extracted = _extract(pw);
    } else {
      _bytes = context.read<AppState>().service.readInside(
            widget.archivePath,
            _currentPath,
            maxBytes: 2 * 1024 * 1024,
            password: pw,
          );
    }
  }

  Future<String> _extract(String? pw) async {
    // 已提取的条目直接复用（导航来回切换不重复解压）。
    final cached = _extractCache[widgetSafeIndex];
    if (cached != null && File(cached).existsSync()) return cached;
    final service = context.read<AppState>().service;
    final temp = await Directory.systemTemp.createTemp('a7_entry_preview_');
    _temps.add(temp);
    final safeName =
        _currentName.replaceAll(RegExp(r'[/\\]'), '_').trim();
    final output = '${temp.path}/${safeName.isEmpty ? 'entry' : safeName}';
    final ok = await service.extractEntryToFile(
      widget.archivePath,
      _currentPath,
      output,
      password: pw,
    );
    if (!ok) throw const FileSystemException('无法从归档提取该条目');
    _extractCache[widgetSafeIndex] = output;
    return output;
  }

  /// 同组导航：dir = -1 上一张 / +1 下一张；越界忽略。
  void _goto(int dir) {
    if (widget.siblings == null || widget.siblings!.length < 2) return;
    final next = _index + dir;
    if (next < 0 || next >= widget.siblings!.length) return;
    setState(() {
      _index = next;
      _begin(_pw);
    });
  }

  @override
  void dispose() {
    for (final temp in _temps) {
      unawaited(temp.delete(recursive: true).catchError((_) => temp));
    }
    super.dispose();
  }

  Future<void> _systemOpen(String path) async {
    try {
      await SystemOpenService.open(path);
    } catch (e) {
      if (mounted) {
        context.read<AppState>().showToast('系统打开失败：$e');
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    final navigable = (widget.siblings?.length ?? 0) > 1;
    return Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.all(24),
      child: Focus(
        autofocus: true,
        onKeyEvent: (node, event) {
          if (event is KeyDownEvent) {
            if (event.logicalKey == LogicalKeyboardKey.arrowLeft) {
              _goto(-1);
              return KeyEventResult.handled;
            }
            if (event.logicalKey == LogicalKeyboardKey.arrowRight) {
              _goto(1);
              return KeyEventResult.handled;
            }
          }
          return KeyEventResult.ignored;
        },
        child: Container(
          width: _media.contains(_ext) ? 920 : 780,
          height: _media.contains(_ext) ? 650 : null,
          constraints: const BoxConstraints(maxHeight: 720),
          decoration: BoxDecoration(
            color: a7.panel,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: a7.line),
          ),
          clipBehavior: Clip.antiAlias,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 10, 8, 10),
                child: Row(
                  children: [
                    A7Icon(A7Icons.eye, size: 15, color: a7.brand),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            _currentName,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w700,
                              color: a7.t1,
                              fontFamily: 'Inter',
                            ),
                          ),
                          Text(
                            _currentPath,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 9.5,
                              color: a7.t4,
                              fontFamily: 'JetBrains Mono',
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (navigable) ...[
                      IconButton(
                        tooltip: '上一个（←）',
                        onPressed:
                            _index > 0 ? () => _goto(-1) : null,
                        icon: const Icon(Icons.chevron_left, size: 20),
                      ),
                      Text('${_index + 1} / $_total',
                          style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w700,
                              color: a7.t2)),
                      IconButton(
                        tooltip: '下一个（→）',
                        onPressed: _index < _total - 1
                            ? () => _goto(1)
                            : null,
                        icon:
                            const Icon(Icons.chevron_right, size: 20),
                      ),
                    ],
                    IconButton(
                      tooltip: '关闭',
                      onPressed: () => Navigator.pop(context),
                      icon: const Icon(Icons.close, size: 18),
                    ),
                  ],
                ),
              ),
              Divider(height: 1, color: a7.line),
              Flexible(child: _body(a7)),
            ],
          ),
        ),
      ),
    );
  }

  Widget _body(dynamic a7) {
    if (_media.contains(_ext)) {
      return ArchiveEntryMediaPlayer(
        archivePath: widget.archivePath,
        entryPath: _currentPath,
        title: _currentName,
        password: widget.password,
        audioOnly: !_video.contains(_ext),
        onClose: () => Navigator.pop(context),
      );
    }
    if (_external.contains(_ext)) {
      return _extractedPanel((path) => _externalPanel(a7, path));
    }
    if (_images.contains(_ext)) {
      return _extractedPanel(
        (path) => Padding(
          padding: const EdgeInsets.all(14),
          child: Image.file(
            File(path),
            fit: BoxFit.contain,
            errorBuilder: (_, __, ___) => Center(
              child: Text(
                '图片解码失败（文件可能损坏）',
                style: TextStyle(color: a7.t3),
              ),
            ),
          ),
        ),
      );
    }
    return FutureBuilder<List<int>>(
      future: _bytes,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          return const Center(
            child: CircularProgressIndicator(strokeWidth: 2),
          );
        }
        if (snapshot.hasError) {
          return Center(
            child: Text(
              '读取失败：${snapshot.error}',
              style: TextStyle(color: a7.t3),
            ),
          );
        }
        final bytes = snapshot.data ?? const <int>[];
        if (bytes.isEmpty) {
          return Center(
            child: Text('条目为空或后端没有返回数据。', style: TextStyle(color: a7.t3)),
          );
        }
        return SingleChildScrollView(
          padding: const EdgeInsets.all(14),
          child: SelectableText(
            utf8.decode(bytes, allowMalformed: true),
            style: TextStyle(
              fontSize: 11.5,
              height: 1.55,
              color: a7.t2,
              fontFamily: 'JetBrains Mono',
              fontFamilyFallback: const ['Menlo', 'Consolas', 'monospace'],
            ),
          ),
        );
      },
    );
  }

  Widget _extractedPanel(Widget Function(String path) builder) {
    return FutureBuilder<String>(
      future: _extracted,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          return const Center(
            child: CircularProgressIndicator(strokeWidth: 2),
          );
        }
        final path = snapshot.data;
        if (path == null) {
          return Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Text(
                '提取失败：${snapshot.error ?? '未知错误'}',
                style: TextStyle(color: context.a7.t3),
              ),
            ),
          );
        }
        return builder(path);
      },
    );
  }

  Widget _externalPanel(dynamic a7, String path) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.description_outlined, size: 52, color: a7.t3),
            const SizedBox(height: 12),
            Text(
              '已从归档真实提取到临时文件。',
              style: TextStyle(color: a7.t2, fontSize: 12),
            ),
            const SizedBox(height: 5),
            Text(
              path,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: a7.t4, fontSize: 9.5),
            ),
            const SizedBox(height: 16),
            FilledButton.icon(
              onPressed: () => _systemOpen(path),
              icon: const Icon(Icons.open_in_new, size: 16),
              label: const Text('用系统默认程序打开'),
            ),
          ],
        ),
      ),
    );
  }
}
