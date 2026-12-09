import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/state/app_state.dart';
import '../../core/theme/theme_extension.dart';
import '../../engine/archive_engine.dart';
import '../../engine/archive_service.dart';
import '../icons/a7_icons.dart';
import 'archive_entry_preview_dialog.dart';
import 'controls.dart';

/// 归档内容视图：密码来源 + 压缩统计 + 条目清单（逐条免解压预览）。
///
/// 任务预览对话框与 lightbox 共用，保证"双击压缩包"和"任务产物预览"
/// 看到同一份内容与同一套密码本匹配口径。
class ArchiveContentView extends StatefulWidget {
  const ArchiveContentView({
    super.key,
    required this.path,
    this.password,
  });

  final String path;

  /// 显式密码；为 null 时自动尝试密码本匹配。
  final String? password;

  /// 可视为归档容器的扩展名（单一口径）。
  static const Set<String> archiveExts = {
    '7z',
    'zip',
    'tar',
    'gz',
    'bz2',
    'xz',
    'zst',
    'rar',
    'wim',
    'cab',
    'iso',
    'cpio',
    'arj',
    'deb',
    'lzh',
    'rpm',
    'tgz',
    'tbz2',
    'txz',
  };

  @override
  State<ArchiveContentView> createState() => _ArchiveContentViewState();
}

class _ArchiveContentViewState extends State<ArchiveContentView> {
  Future<ArchiveQuery<List<ArchiveEntry>>>? _entries;
  String? _pw;
  bool _pwFromVault = false;

  @override
  void initState() {
    super.initState();
    if (widget.password != null) {
      _begin(widget.password);
    } else {
      unawaited(_lookupPasswordAndBegin());
    }
  }

  Future<void> _lookupPasswordAndBegin() async {
    final path = widget.path;
    String? password;
    try {
      // A missing or blocked desktop credential provider must not prevent
      // unencrypted archives from being previewed.
      password = await context
          .read<AppState>()
          .lookupVaultEntry(path)
          .timeout(const Duration(seconds: 2));
    } catch (_) {
      password = null;
    }
    if (!mounted || path != widget.path) return;
    setState(() {
      _pwFromVault = password != null;
      _begin(password);
    });
  }

  void _begin(String? pw) {
    _pw = pw;
    _entries = context
        .read<AppState>()
        .service
        .listInsideChecked(widget.path, password: pw);
  }

  @override
  void didUpdateWidget(covariant ArchiveContentView oldWidget) {
    super.didUpdateWidget(oldWidget);
    // lightbox 在多个归档间导航时只换 path 不重建 State：
    // 不重读的话，上一个归档的条目清单会残留到下一个归档上。
    if (oldWidget.path == widget.path) return;
    if (widget.password != null) {
      setState(() {
        _pwFromVault = false;
        _begin(widget.password);
      });
    } else {
      unawaited(_lookupPasswordAndBegin());
    }
  }

  /// 7z -slt 首块是归档容器自身，不属于内容条目。
  List<ArchiveEntry> _contentEntries(ArchiveQuery<List<ArchiveEntry>>? q) {
    final archivePath = widget.path.replaceAll('\\', '/');
    return (q?.data ?? const <ArchiveEntry>[]).where((e) {
      // 过滤容器自身块与空路径条目（空路径会让预览提取必然失败）。
      final entryPath = e.path.replaceAll('\\', '/');
      return entryPath != archivePath && entryPath.trim().isNotEmpty;
    }).toList();
  }

  Future<void> _openEntry(ArchiveEntry e) async {
    // 收集同组可预览文件（保持清单顺序），供预览内上一张/下一张导航。
    final q = await _entries;
    final files = _contentEntries(q).where((x) => !x.isDirectory).toList();
    final idx = files.indexWhere((x) => x.path == e.path);
    if (!mounted) return;
    unawaited(
      showDialog<void>(
        context: context,
        builder: (_) => ArchiveEntryPreviewDialog(
          archivePath: widget.path,
          entryPath: e.path,
          entryName: e.name.isEmpty ? e.path : e.name,
          password: _pw,
          siblings: files,
          initialIndex: idx < 0 ? 0 : idx,
        ),
      ),
    );
  }

  /// 条目清单（供正常与部分可读两种状态复用）。
  Widget _entryList(dynamic a7, List<ArchiveEntry> entries) {
    return ListView(
      children: [
        for (final e in entries.take(80))
          Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: Row(
              children: [
                // 双击区只包名称/大小：眼睛按钮若放在双击
                // recognizer 子树里，单击会被手势竞技场吞掉。
                Expanded(
                  child: InkWell(
                    onDoubleTap: e.isDirectory ? null : () => _openEntry(e),
                    borderRadius: BorderRadius.circular(4),
                    child: Row(
                      children: [
                        A7Icon(
                          e.isDirectory ? A7Icons.folder : A7Icons.file,
                          size: 11,
                          color: a7.t3,
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            e.path,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 11, color: a7.t2),
                          ),
                        ),
                        Text(
                          AppState.fmtBytes(e.size),
                          style: TextStyle(fontSize: 10.5, color: a7.t3),
                        ),
                      ],
                    ),
                  ),
                ),
                if (!e.isDirectory) ...[
                  const SizedBox(width: 4),
                  A7IconButton(
                    icon: A7Icons.eye,
                    size: 18,
                    tooltip: '预览该条目',
                    onTap: () => _openEntry(e),
                  ),
                ],
              ],
            ),
          ),
        if (entries.length > 80)
          Text(
            '… 其余 ${entries.length - 80} 项未显示',
            style: TextStyle(fontSize: 10.5, color: a7.t4),
          ),
      ],
    );
  }

  /// 部分可读警告横幅（amber 软底）。
  Widget _partialBanner(dynamic a7, String error, int count) {
    return Container(
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.all(9),
      decoration: BoxDecoration(
        color: a7.amberSoft,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: a7.amber.withValues(alpha: 0.45)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.warning_amber_rounded, size: 14, color: a7.amber),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '清单不完整：归档可能已损坏或在传输中截断，'
                  '仅显示可读出的 $count 项。',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: a7.t2,
                  ),
                ),
                const SizedBox(height: 3),
                Text(
                  error,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 9.5,
                    color: a7.t3,
                    fontFamily: 'JetBrains Mono',
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          _pw != null
              ? (_pwFromVault ? '密码：密码本自动匹配' : '密码：已提供')
              : '密码：未提供（若归档已加密，内容预览与解压将失败；'
                  '未加密归档不受影响）',
          style: TextStyle(fontSize: 11, color: a7.t3),
        ),
        const SizedBox(height: 6),
        FutureBuilder<ArchiveQuery<List<ArchiveEntry>>>(
          future: _entries,
          builder: (context, snap) {
            if (!snap.hasData) {
              return Text(
                '正在读取归档条目…',
                style: TextStyle(fontSize: 11, color: a7.t3),
              );
            }
            final entries = _contentEntries(snap.data);
            final files = entries.where((e) => !e.isDirectory).toList();
            final total = files.fold<int>(0, (s, e) => s + e.size);
            final packed = File(widget.path).lengthSync();
            final ratio = total > 0 ? ((1 - packed / total) * 100).round() : 0;
            return Text(
              '条目 ${files.length} · 解压后 ${AppState.fmtBytes(total)} · '
              '压缩率 $ratio%',
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w600,
                color: a7.brand,
              ),
            );
          },
        ),
        const SizedBox(height: 8),
        Expanded(
          child: FutureBuilder<ArchiveQuery<List<ArchiveEntry>>>(
            future: _entries,
            builder: (context, snap) {
              if (snap.connectionState != ConnectionState.done) {
                return const Center(
                  child: SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                );
              }
              final q = snap.data;
              final entries = _contentEntries(q);
              if (entries.isEmpty) {
                return A7Note(
                  text: q?.error != null ? '读取归档失败：${q!.error}' : '归档为空。',
                );
              }
              return Column(
                children: [
                  // 部分可读（截断/损坏）：黄条警告 + 可读出的条目。
                  if (q?.error != null)
                    _partialBanner(a7, q!.error!, entries.length),
                  Expanded(child: _entryList(a7, entries)),
                ],
              );
            },
          ),
        ),
      ],
    );
  }
}
