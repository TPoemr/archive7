import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';

import '../../core/files/system_open_service.dart';
import '../../core/state/app_state.dart';
import '../../core/theme/theme_extension.dart';
import '../icons/a7_icons.dart';
import 'archive_content_view.dart';
import 'controls.dart';
import 'lightbox.dart';
import 'media_player_view.dart';
import 'pdf_quick_view.dart';

/// 任务中心就地预览：文件信息 + 文件内容，不再只是跳转浏览页。
///
/// 归档委托 [ArchiveContentView]（与 lightbox 双击同一口径）；
/// 普通文件按类型内嵌渲染（图片/文本/PDF/音视频），其余诚实降级。
class TaskFilePreviewDialog extends StatefulWidget {
  const TaskFilePreviewDialog({
    super.key,
    required this.path,
    this.label = '文件预览',
    this.password,
  });

  final String path;
  final String label;

  /// 显式密码；为 null 时由内容视图自动尝试密码本匹配。
  final String? password;

  @override
  State<TaskFilePreviewDialog> createState() => _TaskFilePreviewDialogState();
}

class _TaskFilePreviewDialogState extends State<TaskFilePreviewDialog> {
  Future<String>? _text;

  String get _ext => widget.path.split('.').last.toLowerCase().trim();

  bool get _isArchive => ArchiveContentView.archiveExts.contains(_ext);

  @override
  void initState() {
    super.initState();
    if (!_isArchive && A7Lightbox.textExts.contains(_ext)) {
      _text = _readText();
    }
  }

  Future<String> _readText() async {
    final f = File(widget.path);
    final bytes = await f
        .openRead(0, 256 * 1024)
        .fold<List<int>>([], (acc, chunk) => acc..addAll(chunk));
    final text = utf8.decode(bytes, allowMalformed: true);
    return bytes.length >= 256 * 1024 ? '$text\n…（仅显示前 256 KB）' : text;
  }

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    final f = File(widget.path);
    final exists = f.existsSync();
    final stat = exists ? f.statSync() : null;
    final name = widget.path.split('/').last;
    return Dialog(
      backgroundColor: a7.panel,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 680, maxHeight: 620),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(18, 16, 18, 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  A7Icon(
                    _isArchive ? A7Icons.archive : A7Icons.file,
                    size: 16,
                    color: a7.brand,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w700,
                        color: a7.t1,
                        fontFamily: 'Inter',
                      ),
                    ),
                  ),
                  A7IconButton(
                    icon: A7Icons.x,
                    size: 24,
                    tooltip: '关闭',
                    onTap: () => Navigator.pop(context),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                widget.label,
                style: TextStyle(fontSize: 11, color: a7.t3),
              ),
              const SizedBox(height: 12),
              if (!exists)
                const A7Note(text: '文件不存在或已被移动，无法预览。')
              else ...[
                _infoGrid(context, stat!),
                const SizedBox(height: 12),
                Expanded(child: _content(context)),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _infoGrid(BuildContext context, FileStat stat) {
    final a7 = context.a7;
    final rows = <(String, String)>[
      ('大小', AppState.fmtBytes(stat.size)),
      ('修改时间', stat.modified.toLocal().toString().substring(0, 19)),
      ('类型', _isArchive ? '归档（$_ext）' : _ext.toUpperCase()),
      ('路径', widget.path),
    ];
    return Container(
      padding: const EdgeInsets.all(11),
      decoration: BoxDecoration(
        color: a7.panel2,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: a7.line),
      ),
      child: Column(
        children: [
          for (final r in rows)
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SizedBox(
                    width: 64,
                    child: Text(
                      r.$1,
                      style: TextStyle(fontSize: 11, color: a7.t3),
                    ),
                  ),
                  Expanded(
                    child: Text(
                      r.$2,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11,
                        color: a7.t2,
                        fontFamily: 'Inter',
                      ),
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _content(BuildContext context) {
    final a7 = context.a7;
    if (_isArchive) {
      return ArchiveContentView(
        path: widget.path,
        password: widget.password,
      );
    }
    if (_ext == 'pdf') {
      return PdfQuickView(path: widget.path, height: 380);
    }
    if (A7Lightbox.imageExts.contains(_ext)) {
      return Center(
        child: Image.file(
          File(widget.path),
          fit: BoxFit.contain,
          errorBuilder: (_, __, ___) =>
              const A7Note(text: '图片解码失败，文件可能损坏。'),
        ),
      );
    }
    if (A7Lightbox.textExts.contains(_ext)) {
      return FutureBuilder<String>(
        future: _text,
        builder: (context, snap) {
          if (!snap.hasData) {
            return const Center(
              child: SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            );
          }
          return SingleChildScrollView(
            child: SelectableText(
              snap.data!,
              style: TextStyle(
                fontSize: 11.5,
                height: 1.5,
                color: a7.t2,
                fontFamily: 'JetBrains Mono',
                fontFamilyFallback: const ['Menlo', 'Consolas', 'monospace'],
              ),
            ),
          );
        },
      );
    }
    if (A7Lightbox.videoExts.contains(_ext) ||
        A7Lightbox.audioExts.contains(_ext)) {
      return A7MediaPlayer(
        path: widget.path,
        title: widget.path.split('/').last,
        audioOnly: A7Lightbox.audioExts.contains(_ext),
      );
    }
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const A7Note(text: '该类型暂无内嵌渲染，可用系统默认程序打开。'),
          const SizedBox(height: 10),
          FilledButton.icon(
            onPressed: () => SystemOpenService.open(widget.path),
            icon: const Icon(Icons.open_in_new, size: 16),
            label: const Text('用系统默认程序打开'),
          ),
        ],
      ),
    );
  }
}