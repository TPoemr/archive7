import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';

import '../../core/integrity/integrity_service.dart' show IntegrityState;
import '../../core/files/directory_metrics_service.dart';
import '../../core/files/directory_hash_service.dart';
import '../../core/files/file_conflict_service.dart';
import '../../core/files/file_timeline_service.dart';
import '../../core/files/system_open_service.dart';
import '../../core/picker/image_size_entry.dart';
import '../../core/state/app_state.dart';
import '../../core/router.dart';
import '../../core/sync/sync_center_state.dart';
import '../../engine/archive_engine.dart';
import '../../engine/archive_service.dart';
import '../../core/state/models.dart';
import '../../core/theme/theme_extension.dart';
import '../icons/a7_icons.dart';
import 'archive_entry_preview_dialog.dart';
import 'controls.dart';
import 'file_table.dart';
import 'media_player_view.dart';
import 'pdf_quick_view.dart';
import '../../core/theme/tokens.dart';
import '../views/file_compare_dialog.dart';
import './treemap.dart';

class A7Inspector extends StatefulWidget {
  final ArchiveFile? file;

  const A7Inspector({super.key, this.file});

  @override
  State<A7Inspector> createState() => _A7InspectorState();
}

class _A7InspectorState extends State<A7Inspector> {
  int _tab = 0;

  /// 文件名编码解释方式（0=UTF-8 / 1=GBK / 2=Big5）。
  ///
  /// 归档条目名在扫描阶段已由后端按 UTF-8 解码为 Dart 字符串，
  /// 此处切换的是"以何种编码重新解释显示"，用于乱码修复预览。
  int _encoding = 0;
  static const _encodings = ['UTF-8', 'GBK', 'Big5'];

  /// 立即校验中。
  bool _checking = false;

  /// 立即校验结果消息。
  String? _checkMessage;

  /// 哈希计算结果（key = 算法名）。
  Map<String, String>? _hashes;

  /// 哈希计算中。
  bool _hashing = false;

  /// 哈希计算错误信息。
  String? _hashError;

  /// 归档内部条目（预览页签用，免解压）。
  List<ArchiveEntry>? _inside;

  /// 读取归档内部条目的失败原因（null 表示读取成功）。
  String? _insideError;

  /// 正在读取归档内部。
  bool _loadingInside = false;

  /// 当前已加载哈希的文件路径（避免重复计算）。
  String? _hashedPath;

  Future<FolderPreviewMetrics?>? _folderPreviewFuture;
  String? _folderPreviewPath;
  DirectoryHashResult? _folderHashResult;
  bool _folderHashPermissions = false;
  bool _folderHashModified = false;

  Future<List<FileTimelineEntry>>? _timelineFuture;
  String? _timelinePath;
  Future<List<FileConflictCopy>>? _conflictFuture;
  String? _conflictPath;

  static const _tabs = [
    ['preview', 'eye', '预览'],
    ['detail', 'file', '详情'],
    ['hash', 'hash', '哈希'],
    ['map', 'treemap', '图谱'],
    ['timeline', 'clock', '时间线'],
  ];

  bool _isCurrentPath(String path) => mounted && widget.file?.fullPath == path;

  @override
  void didUpdateWidget(covariant A7Inspector old) {
    super.didUpdateWidget(old);
    // 切换文件时清空所有按文件缓存，避免显示上一个归档的条目/哈希
    if (old.file?.fullPath != widget.file?.fullPath) {
      _inside = null;
      _insideError = null;
      _hashes = null;
      _hashError = null;
      _hashedPath = null;
      _hashing = false;
      _loadingInside = false;
      _checkMessage = null;
      _checking = false;
      _tab = 0;
      _folderPreviewFuture = null;
      _folderPreviewPath = null;
      _folderHashResult = null;
      _folderHashPermissions = false;
      _folderHashModified = false;
      _timelineFuture = null;
      _timelinePath = null;
      _conflictFuture = null;
      _conflictPath = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    final st = context.watch<AppState>();
    final f = widget.file ?? (st.files.isNotEmpty ? st.files.first : null);

    if (f == null) {
      return Container(
        decoration: BoxDecoration(
          color: a7.panel,
          border: Border(left: BorderSide(color: a7.line)),
        ),
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(18),
            child: Text(
              '未选择文件\n在左侧列表中选择一个条目查看详情',
              textAlign: TextAlign.center,
              style: TextStyle(
                  fontSize: 11.5,
                  height: 1.6,
                  color: a7.t3,
                  fontFamily: 'Inter'),
            ),
          ),
        ),
      );
    }

    return Container(
      decoration: BoxDecoration(
        color: a7.panel,
        border: Border(left: BorderSide(color: a7.line)),
      ),
      child: Column(
        children: [
          // 头部
          Container(
            height: 42,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            decoration: BoxDecoration(
              border: Border(bottom: BorderSide(color: a7.line)),
            ),
            child: Row(
              children: [
                A7Icon(A7Icons.eye, size: 14, color: a7.t3),
                const SizedBox(width: 7),
                Text(
                  '文件护照',
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: a7.t1,
                    fontFamily: 'Inter',
                  ),
                ),
                const Spacer(),
                A7IconButton(
                  icon: A7Icons.x,
                  size: 24,
                  tooltip: '关闭预览',
                  onTap: st.closeInspector,
                ),
              ],
            ),
          ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(13, 13, 13, 16),
              children: [
                _hero(context, f),
                const SizedBox(height: 10),
                _passportStrip(context, f),
                _conflictBanner(context, f),
                const SizedBox(height: 14),
                _tabBar(context, f),
                const SizedBox(height: 13),
                _body(context, f),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Future<FolderPreviewMetrics?> _folderFuture(
    AppState st,
    ArchiveFile f, {
    bool force = false,
  }) {
    if (force || _folderPreviewPath != f.fullPath) {
      final path = f.fullPath;
      _folderPreviewPath = path;
      _folderPreviewFuture = _loadFolder(st, path, force: force);
    }
    return _folderPreviewFuture!;
  }

  Future<FolderPreviewMetrics?> _loadFolder(
    AppState st,
    String path, {
    bool force = false,
  }) async {
    final metrics = await st.inspectFolder(path, force: force);
    if (!_isCurrentPath(path)) return null;
    return metrics;
  }

  Widget _folderHero(BuildContext context, ArchiveFile f) {
    final a7 = context.a7;
    final st = context.watch<AppState>();
    final future = _folderFuture(st, f);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        GestureDetector(
          onTap: f.fullPath.isEmpty
              ? null
              : () => st.scanRealDirectory(f.fullPath),
          child: Container(
            height: 142,
            width: double.infinity,
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              borderRadius: A7Radius.mB,
              gradient: const LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [Color(0xFF173155), Color(0xFF101827)],
              ),
              border: Border.all(color: a7.line),
            ),
            child: FutureBuilder<FolderPreviewMetrics?>(
              future: future,
              builder: (context, snap) {
                final data = snap.data;
                return Stack(
                  children: [
                    Positioned(
                      right: -8,
                      top: -12,
                      child: Icon(
                        Icons.folder_rounded,
                        size: 112,
                        color: Colors.white.withValues(alpha: 0.055),
                      ),
                    ),
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Container(
                              width: 32,
                              height: 32,
                              alignment: Alignment.center,
                              decoration: BoxDecoration(
                                color: const Color(0xFF60A5FA)
                                    .withValues(alpha: 0.18),
                                borderRadius: BorderRadius.circular(8),
                              ),
                              child: const Icon(
                                Icons.folder_rounded,
                                size: 19,
                                color: Color(0xFF60A5FA),
                              ),
                            ),
                            const SizedBox(width: 9),
                            Expanded(
                              child: Text(
                                data == null ? '正在读取文件夹…' : data.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 13,
                                  fontWeight: FontWeight.w700,
                                  fontFamily: 'Inter',
                                ),
                              ),
                            ),
                            const Icon(Icons.chevron_right_rounded,
                                size: 20, color: Colors.white54),
                          ],
                        ),
                        const Spacer(),
                        if (snap.connectionState == ConnectionState.waiting &&
                            data == null)
                          const Row(
                            children: [
                              SizedBox(
                                width: 14,
                                height: 14,
                                child: CircularProgressIndicator(
                                  strokeWidth: 1.6,
                                  color: Colors.white70,
                                ),
                              ),
                              SizedBox(width: 8),
                              Text(
                                '递归统计大小与内容…',
                                style: TextStyle(
                                  color: Colors.white60,
                                  fontSize: 10.5,
                                ),
                              ),
                            ],
                          )
                        else if (snap.hasError)
                          const Text(
                            '无法读取文件夹内容',
                            style: TextStyle(
                                color: Color(0xFFFCA5A5), fontSize: 11),
                          )
                        else ...[
                          Text(
                            AppState.fmtBytes(data!.bytes),
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 24,
                              fontWeight: FontWeight.w800,
                              letterSpacing: -0.5,
                              fontFamily: 'JetBrains Mono',
                              fontFamilyFallback: [
                                'Menlo',
                                'Consolas',
                                'monospace',
                              ],
                            ),
                          ),
                          const SizedBox(height: 3),
                          Text(
                            '${data.fileCount} 个文件 · ${data.folderCount} 个文件夹'
                            '${data.inaccessibleCount > 0 ? ' · ${data.inaccessibleCount} 项不可读' : ''}',
                            style: const TextStyle(
                              color: Colors.white60,
                              fontSize: 10.5,
                              fontFamily: 'Inter',
                            ),
                          ),
                        ],
                      ],
                    ),
                  ],
                );
              },
            ),
          ),
        ),
        const SizedBox(height: 11),
        Text(
          f.name,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w600,
            color: a7.t1,
            fontFamily: 'Inter',
          ),
        ),
        const SizedBox(height: 7),
        Row(
          children: [
            const A7Tag(text: '文件夹', color: Color(0xFF60A5FA)),
            const SizedBox(width: 7),
            FutureBuilder<FolderPreviewMetrics?>(
              future: future,
              builder: (context, snap) => A7Tag(
                text: snap.hasData ? '已统计' : '统计中',
                color: snap.hasData ? a7.green : a7.amber,
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),
        Wrap(
          spacing: 7,
          runSpacing: 7,
          children: [
            A7ToolButton(
              label: '打开文件夹',
              icon: A7Icons.folder,
              onTap: f.fullPath.isEmpty
                  ? null
                  : () => st.scanRealDirectory(f.fullPath),
            ),
            A7ToolButton(
              label: '压缩此文件夹',
              icon: A7Icons.archive,
              onTap: f.fullPath.isEmpty
                  ? null
                  : () => st.openWizard(
                        '新建压缩包',
                        initialPaths: [f.fullPath],
                      ),
            ),
            A7ToolButton(
              label: '系统打开',
              icon: A7Icons.folderopen,
              onTap: f.fullPath.isEmpty
                  ? null
                  : () async {
                      try {
                        await SystemOpenService.open(f.fullPath);
                      } catch (e) {
                        if (_isCurrentPath(f.fullPath)) {
                          st.showToast('系统打开失败：$e');
                        }
                      }
                    },
            ),
          ],
        ),
      ],
    );
  }

  Widget _folderBody(BuildContext context, ArchiveFile f) {
    final a7 = context.a7;
    final st = context.watch<AppState>();
    if (f.fullPath.isEmpty) {
      return const A7Note(text: '该文件夹没有可访问的磁盘路径。');
    }
    final future = _folderFuture(st, f);
    return FutureBuilder<FolderPreviewMetrics?>(
      future: future,
      builder: (context, snap) {
        if (snap.hasError) {
          return A7Note(
            text: '文件夹统计失败：${snap.error}',
            tone: a7.amber,
            icon: A7Icons.alert,
          );
        }
        final data = snap.data;
        if (data == null) {
          return const Padding(
            padding: EdgeInsets.symmetric(vertical: 24),
            child: Center(
              child: SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            ),
          );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                A7Icon(A7Icons.chart, size: 13, color: a7.brand),
                const SizedBox(width: 7),
                Expanded(
                  child: Text(
                    '最大的子项',
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w700,
                      color: a7.t2,
                      fontFamily: 'Inter',
                    ),
                  ),
                ),
                GestureDetector(
                  onTap: () {
                    setState(() {
                      _folderPreviewFuture = null;
                      _folderPreviewPath = null;
                    });
                  },
                  child: Text(
                    '刷新',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: a7.brand,
                      fontFamily: 'Inter',
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            if (data.children.isEmpty)
              const A7Note(text: '文件夹为空。', icon: A7Icons.folder)
            else
              for (final child in data.children)
                _folderChildRow(context, st, data, child),
            if (data.inaccessibleCount > 0) ...[
              const SizedBox(height: 8),
              A7Note(
                text: '有 ${data.inaccessibleCount} 项因权限或文件系统错误未能统计。',
                tone: a7.amber,
                icon: A7Icons.alert,
              ),
            ],
          ],
        );
      },
    );
  }

  Widget _folderChildRow(
    BuildContext context,
    AppState st,
    FolderPreviewMetrics folder,
    FolderChildMetric child,
  ) {
    final a7 = context.a7;
    final ratio = folder.bytes <= 0 ? 0.0 : child.bytes / folder.bytes;
    return InkWell(
      borderRadius: BorderRadius.circular(5),
      onTap: () {
        if (child.isDirectory) {
          st.scanRealDirectory(child.path);
        } else {
          st.openLightbox(child.name, path: child.path);
        }
      },
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Column(
          children: [
            Row(
              children: [
                Icon(
                  child.isDirectory
                      ? Icons.folder_rounded
                      : Icons.insert_drive_file_outlined,
                  size: 13,
                  color: child.isDirectory ? const Color(0xFF60A5FA) : a7.t3,
                ),
                const SizedBox(width: 7),
                Expanded(
                  child: Text(
                    child.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11,
                      color: a7.t2,
                      fontFamily: 'Inter',
                    ),
                  ),
                ),
                Text(
                  AppState.fmtBytes(child.bytes),
                  style: TextStyle(
                    fontSize: 10.5,
                    color: a7.t3,
                    fontFamily: 'Inter',
                  ),
                ),
                const SizedBox(width: 5),
                Text(
                  '${(ratio * 100).clamp(0, 100).toStringAsFixed(0)}%',
                  style: TextStyle(
                    fontSize: 9.5,
                    color: a7.t4,
                    fontFamily: 'JetBrains Mono',
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            ClipRRect(
              borderRadius: BorderRadius.circular(2),
              child: LinearProgressIndicator(
                value: ratio.clamp(0.0, 1.0),
                minHeight: 2,
                backgroundColor: a7.line2,
                valueColor: AlwaysStoppedAnimation(
                  child.isDirectory ? const Color(0xFF60A5FA) : a7.brand,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _passportStrip(BuildContext context, ArchiveFile f) {
    final a7 = context.a7;
    final source = switch (f.sourceKind) {
      FileSourceKind.local => '本地磁盘',
      FileSourceKind.mount => '挂载设备',
      FileSourceKind.sync => f.sourceLabel.isEmpty ? '远程同步' : f.sourceLabel,
    };
    final sourceColor = switch (f.sourceKind) {
      FileSourceKind.local => a7.green,
      FileSourceKind.mount => a7.brand,
      FileSourceKind.sync => a7.brand2,
    };
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: a7.panel2,
        borderRadius: A7Radius.sB,
        border: Border.all(color: a7.line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              A7Tag(text: source, color: sourceColor),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  f.availability.isEmpty ? '可用' : f.availability,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                      fontSize: 10.5, color: a7.t3, fontFamily: 'Inter'),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            f.fullPath.isEmpty ? f.path : f.fullPath,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 10.5,
              color: a7.t4,
              fontFamily: 'JetBrains Mono',
              fontFamilyFallback: const ['Menlo', 'Consolas', 'monospace'],
            ),
          ),
        ],
      ),
    );
  }

  Widget _passportActions(BuildContext context, ArchiveFile f) {
    final st = context.watch<AppState>();
    return Wrap(
      spacing: 7,
      runSpacing: 7,
      children: [
        OutlinedButton.icon(
          onPressed: f.kind == 'directory'
              ? () => st.scanRealDirectory(f.fullPath)
              : () => st.openLightbox(f.fullName,
                  path: f.fullPath.isEmpty ? null : f.fullPath,
                  candidates: st.files),
          icon: const Icon(Icons.open_in_new, size: 14),
          label: const Text('打开'),
        ),
        OutlinedButton.icon(
          onPressed: f.fullPath.isEmpty
              ? null
              : () => st.revealFileInBrowser(f.fullPath),
          icon: const Icon(Icons.folder_open_outlined, size: 14),
          label: const Text('定位'),
        ),
        OutlinedButton.icon(
          onPressed:
              f.fullPath.isEmpty ? null : () => st.toggleFavorite(f.fullPath),
          icon: Icon(
              st.isFavorite(f.fullPath) ? Icons.star : Icons.star_outline,
              size: 14),
          label: Text(st.isFavorite(f.fullPath) ? '取消收藏' : '收藏'),
        ),
        OutlinedButton.icon(
          onPressed: f.fullPath.isEmpty
              ? null
              : () async {
                  await Clipboard.setData(ClipboardData(text: f.fullPath));
                  if (_isCurrentPath(f.fullPath)) st.showToast('已复制文件路径');
                },
          icon: const Icon(Icons.copy_outlined, size: 14),
          label: const Text('复制路径'),
        ),
        if (f.sourceKind == FileSourceKind.sync)
          OutlinedButton.icon(
            onPressed: st.refreshSync,
            icon: const Icon(Icons.cloud_sync_outlined, size: 14),
            label: const Text('刷新同步'),
          ),
      ],
    );
  }

  Future<List<FileConflictCopy>> _conflictsFor(ArchiveFile f) {
    if (_conflictPath != f.fullPath || _conflictFuture == null) {
      _conflictPath = f.fullPath;
      _conflictFuture = Future.value(FileConflictService.copiesFor(f.fullPath));
    }
    return _conflictFuture!;
  }

  Widget _conflictBanner(BuildContext context, ArchiveFile f) {
    final a7 = context.a7;
    final st = context.watch<AppState>();
    final normalizedPath = p.normalize(f.fullPath);
    SyncConflict? syncConflict;
    for (final conflict in st.syncCenter.conflicts) {
      for (final folder in st.syncCenter.folders) {
        if (folder.id != conflict.folderId ||
            !p.isWithin(folder.localPath, normalizedPath)) {
          continue;
        }
        if (p.normalize(p.join(folder.localPath, conflict.path)) ==
            normalizedPath) {
          syncConflict = conflict;
          break;
        }
      }
      if (syncConflict != null) break;
    }
    return FutureBuilder<List<FileConflictCopy>>(
      future: _conflictsFor(f),
      builder: (context, snap) {
        final copies = snap.data ?? const <FileConflictCopy>[];
        if (copies.isEmpty && syncConflict == null) {
          return const SizedBox.shrink();
        }
        final copy = copies.firstOrNull;
        Future<void> applyPolicy(ConflictResolutionPolicy policy) async {
          final conflict = syncConflict;
          if (conflict == null) return;
          try {
            await st.resolveSyncConflict(conflict, policy);
            if (!_isCurrentPath(f.fullPath)) return;
            setState(() {
              _conflictFuture = null;
              _conflictPath = null;
              _timelineFuture = null;
              _timelinePath = null;
            });
            await st.refreshCurrentBrowse();
            if (!_isCurrentPath(f.fullPath)) return;
            st.showToast('已应用冲突策略：${conflictResolutionPolicyLabel(policy)}');
          } catch (error) {
            if (_isCurrentPath(f.fullPath)) st.showToast('冲突裁决失败：$error');
          }
        }

        return Container(
          width: double.infinity,
          margin: const EdgeInsets.only(top: 10),
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: a7.amberSoft,
            borderRadius: A7Radius.sB,
            border: Border.all(color: a7.amber.withValues(alpha: 0.35)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  A7Icon(A7Icons.alert, size: 14, color: a7.amber),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      copies.isEmpty
                          ? '同步服务报告了冲突'
                          : '发现 ${copies.length} 个冲突副本',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: a7.amber,
                        fontFamily: 'Inter',
                      ),
                    ),
                  ),
                ],
              ),
              if (copy != null) ...[
                const SizedBox(height: 5),
                Text(
                  '${p.basename(copy.path)} · ${copy.modified.toString().substring(0, 16)}',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 10.5, color: a7.t3),
                ),
                const SizedBox(height: 7),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    TextButton(
                      onPressed: () => showDialog<void>(
                        context: context,
                        builder: (_) => FileCompareDialog(
                          left: f.fullPath,
                          right: copy.path,
                        ),
                      ),
                      child: const Text('比较'),
                    ),
                    TextButton(
                      onPressed: () => SystemOpenService.open(copy.path),
                      child: const Text('打开副本'),
                    ),
                    TextButton(
                      onPressed: () async {
                        final archived =
                            await FileConflictService.archiveCopy(copy.path);
                        if (!_isCurrentPath(f.fullPath)) return;
                        st.showToast(archived ? '冲突副本已归档，可随时找回' : '归档失败');
                        setState(() {
                          _conflictFuture = null;
                          _conflictPath = null;
                          _timelineFuture = null;
                          _timelinePath = null;
                        });
                        await st.refreshCurrentBrowse();
                      },
                      child: const Text('归档副本'),
                    ),
                  ],
                ),
                if (syncConflict != null &&
                    st.syncCenter.capabilities.conflictResolution) ...[
                  const SizedBox(height: 7),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (final policy in const [
                        ConflictResolutionPolicy.keepLocal,
                        ConflictResolutionPolicy.keepRemote,
                        ConflictResolutionPolicy.newest,
                        ConflictResolutionPolicy.keepBoth,
                      ])
                        TextButton(
                          onPressed: () => applyPolicy(policy),
                          child: Text(conflictResolutionPolicyLabel(policy)),
                        ),
                    ],
                  ),
                ],
              ] else
                TextButton(
                  onPressed: () => st.navigate(ViewKey.sync),
                  child: const Text('打开同步中心'),
                ),
            ],
          ),
        );
      },
    );
  }

  Future<List<FileTimelineEntry>> _timelineFor(ArchiveFile f) {
    final st = context.read<AppState>();
    if (_timelinePath != f.fullPath || _timelineFuture == null) {
      _timelinePath = f.fullPath;
      _timelineFuture = FileTimelineService.build(
        f.fullPath,
        syncFolders: st.syncCenter.folders,
        undoHistory: st.undoHistory,
      );
    }
    return _timelineFuture!;
  }

  Widget _timelineBody(BuildContext context, ArchiveFile f) {
    final a7 = context.a7;
    final st = context.watch<AppState>();
    return FutureBuilder<List<FileTimelineEntry>>(
      future: _timelineFor(f),
      builder: (context, snap) {
        if (snap.connectionState == ConnectionState.waiting) {
          return const Padding(
            padding: EdgeInsets.symmetric(vertical: 24),
            child: Center(
              child: SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            ),
          );
        }
        final entries = snap.data ?? const <FileTimelineEntry>[];
        if (entries.isEmpty) {
          return const A7Note(text: '暂无版本、同步副本或撤销快照。');
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (final entry in entries)
              Container(
                width: double.infinity,
                margin: const EdgeInsets.only(bottom: 8),
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: a7.panel2,
                  borderRadius: A7Radius.sB,
                  border: Border.all(color: a7.line),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(
                          switch (entry.kind) {
                            FileTimelineKind.current =>
                              Icons.check_circle_outline,
                            FileTimelineKind.archiveVersion => Icons.history,
                            FileTimelineKind.syncVersion =>
                              Icons.cloud_sync_outlined,
                            FileTimelineKind.conflict => Icons.warning_amber,
                            FileTimelineKind.undo => Icons.undo,
                          },
                          size: 15,
                          color: entry.kind == FileTimelineKind.conflict
                              ? a7.amber
                              : a7.brand,
                        ),
                        const SizedBox(width: 7),
                        Expanded(
                          child: Text(
                            entry.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                              color: a7.t2,
                              fontFamily: 'Inter',
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 5),
                    Text(
                      entry.modified.toString().substring(0, 19),
                      style: TextStyle(fontSize: 10.5, color: a7.t3),
                    ),
                    if (entry.detail.isNotEmpty) ...[
                      const SizedBox(height: 3),
                      Text(
                        entry.detail,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 10.5, color: a7.t4),
                      ),
                    ],
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        TextButton(
                          onPressed: () => SystemOpenService.open(entry.path),
                          child: const Text('打开'),
                        ),
                        if (entry.kind != FileTimelineKind.current)
                          TextButton(
                            onPressed: () => showDialog<void>(
                              context: context,
                              builder: (_) => FileCompareDialog(
                                left: f.fullPath,
                                right: entry.path,
                              ),
                            ),
                            child: const Text('比较'),
                          ),
                        if (entry.canRestore)
                          TextButton(
                            onPressed: () async {
                              final confirmed = await showDialog<bool>(
                                context: context,
                                builder: (ctx) => AlertDialog(
                                  title: const Text('恢复这个版本？'),
                                  content: const Text('当前文件会先自动备份，再恢复所选版本。'),
                                  actions: [
                                    TextButton(
                                      onPressed: () =>
                                          Navigator.pop(ctx, false),
                                      child: const Text('取消'),
                                    ),
                                    FilledButton(
                                      onPressed: () => Navigator.pop(ctx, true),
                                      child: const Text('恢复'),
                                    ),
                                  ],
                                ),
                              );
                              if (confirmed != true ||
                                  !_isCurrentPath(f.fullPath)) {
                                return;
                              }
                              try {
                                await FileTimelineService.restore(
                                    f.fullPath, entry.path);
                                if (!_isCurrentPath(f.fullPath)) return;
                                setState(() {
                                  _timelineFuture = null;
                                  _timelinePath = null;
                                });
                                await st.refreshCurrentBrowse();
                                if (!_isCurrentPath(f.fullPath)) return;
                                st.showToast('已恢复版本，原文件已自动备份');
                              } catch (error) {
                                if (_isCurrentPath(f.fullPath)) {
                                  st.showToast('恢复失败：$error');
                                }
                              }
                            },
                            child: const Text('恢复'),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
          ],
        );
      },
    );
  }

  Widget _hero(BuildContext context, ArchiveFile f) {
    if (f.kind == 'directory') return _folderHero(context, f);
    final a7 = context.a7;
    final st = context.read<AppState>();
    final showLines =
        ['image', 'video', 'sheet', 'code', 'pdf'].contains(f.kind);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        GestureDetector(
          onTap: () => st.openLightbox(f.fullName,
              path: f.fullPath.isEmpty ? null : f.fullPath,
              candidates: st.files),
          child: Container(
            height: 138,
            width: double.infinity,
            decoration: BoxDecoration(
              borderRadius: A7Radius.mB,
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [
                  Color.alphaBlend(
                      Colors.black.withValues(alpha: 0.1), f.color),
                  Color.alphaBlend(
                      Colors.black.withValues(alpha: 0.45), f.color),
                ],
              ),
            ),
            child: Stack(
              children: [
                if (showLines)
                  Positioned(
                    left: 14,
                    right: 14,
                    top: 22,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        for (final wgt in [0.7, 0.9, 0.5])
                          Container(
                            width: double.infinity,
                            height: 6,
                            margin: const EdgeInsets.only(bottom: 7),
                            child: FractionallySizedBox(
                              alignment: Alignment.centerLeft,
                              widthFactor: wgt,
                              child: Container(
                                decoration: BoxDecoration(
                                  color: Colors.white.withValues(alpha: 0.22),
                                  borderRadius: BorderRadius.circular(3),
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                Center(
                  child: Text(
                    f.ext.toUpperCase(),
                    style: const TextStyle(
                      fontSize: 26,
                      fontWeight: FontWeight.w800,
                      color: Colors.white,
                      letterSpacing: 1,
                      fontFamily: 'Inter',
                      shadows: [
                        Shadow(color: Color(0x66000000), blurRadius: 8),
                      ],
                    ),
                  ),
                ),
                const Positioned(
                  right: 9,
                  bottom: 8,
                  child: Row(
                    children: [
                      A7Icon(A7Icons.maximize, size: 12, color: Colors.white70),
                      SizedBox(width: 4),
                      Text(
                        '放大',
                        style: TextStyle(
                          fontSize: 10,
                          color: Colors.white70,
                          fontFamily: 'Inter',
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 11),
        Text(
          '${f.name}.${f.ext}',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w600,
            color: a7.t1,
            fontFamily: 'Inter',
          ),
        ),
        const SizedBox(height: 7),
        Row(
          children: [
            A7Tag(text: f.type),
            const SizedBox(width: 7),
            ..._integrityTag(context, f),
          ],
        ),
      ],
    );
  }

  Widget _tabBar(BuildContext context, ArchiveFile f) {
    final a7 = context.a7;
    return Container(
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: a7.panel2,
        borderRadius: A7Radius.sB,
        border: Border.all(color: a7.line),
      ),
      child: Row(
        children: [
          for (var i = 0; i < _tabs.length; i++)
            Expanded(
              child: GestureDetector(
                onTap: () {
                  setState(() => _tab = i);
                  // 按需触发真实后端调用
                  if (i == 2) _ensureHash(f);
                  if ((i == 0 || i == 3) && f.kind == 'archive') {
                    _ensureInside(f);
                  }
                },
                child: Container(
                  height: 26,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: _tab == i ? a7.brand : Colors.transparent,
                    borderRadius: A7Radius.xsB,
                  ),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      A7Icon(
                        _tabs[i][1],
                        size: 12,
                        color: _tab == i ? Colors.white : a7.t3,
                      ),
                      const SizedBox(width: 4),
                      Flexible(
                        child: Text(
                          _tabs[i][2],
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 10.5,
                            fontWeight: FontWeight.w600,
                            fontFamily: 'Inter',
                            color: _tab == i ? Colors.white : a7.t3,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  /// 按需计算文件哈希（调用真实后端）。
  Future<void> _ensureHash(ArchiveFile f) async {
    final path = f.fullPath;
    // 无真实路径（种子数据）时不计算，由 _hashBody 显示明确提示
    if (path.isEmpty) return;
    if (_hashing || _hashedPath == path) return;

    setState(() {
      _hashing = true;
      _hashError = null;
    });

    final st = context.read<AppState>();
    if (f.kind == 'directory') {
      try {
        final result = await DirectoryHashService.hashDirectory(
          path,
          options: DirectoryHashOptions(
            includePermissions: _folderHashPermissions,
            includeModified: _folderHashModified,
          ),
        );
        if (!_isCurrentPath(path)) return;
        setState(() {
          _folderHashResult = result;
          _hashes = result.hashes;
          _hashing = false;
          _hashedPath = path;
        });
      } catch (e) {
        if (!_isCurrentPath(path)) return;
        setState(() {
          _hashing = false;
          _hashedPath = path;
          _hashError = '目录树哈希失败：$e';
        });
      }
      return;
    }
    final r = await st.service.hashChecked(
      path,
      const ['CRC32', 'MD5', 'SHA-1', 'SHA-256'],
    );
    if (!_isCurrentPath(path)) return;
    setState(() {
      _hashes = r.data;
      _hashing = false;
      _hashedPath = path;
      _hashError = r.error;
    });
  }

  /// 按需读取归档内部条目（免解压，调用真实后端）。
  ///
  /// 用 `listInsideChecked` 区分「归档为空」与「读取失败」，
  /// 失败时把原因展示出来，而不是显示成空树。
  Future<void> _ensureInside(ArchiveFile f) async {
    final path = f.fullPath;
    if (path.isEmpty) return;
    if (_loadingInside || _inside != null) return;

    setState(() => _loadingInside = true);
    final st = context.read<AppState>();
    final r = await st.service.listInsideChecked(path);
    if (!_isCurrentPath(path)) return;
    setState(() {
      _inside = r.data;
      _insideError = r.error;
      _loadingInside = false;
    });
  }

  /// 归档条目预览：优先密码本自动匹配密码，免解压读取内容。
  Future<void> _previewEntry(
    BuildContext context,
    ArchiveFile f,
    ArchiveEntry e,
  ) async {
    final path = f.fullPath;
    final st = context.read<AppState>();
    String? pw;
    try {
      pw = await st.lookupVaultEntry(path);
    } catch (_) {}
    if (!_isCurrentPath(path) || !context.mounted) return;
    await showDialog<void>(
      context: context,
      builder: (_) => ArchiveEntryPreviewDialog(
        archivePath: path,
        entryPath: e.path,
        entryName: e.name.isEmpty ? e.path : e.name,
        password: pw,
      ),
    );
  }

  /// 真实归档内部条目列表（来自 `listInside()`，免解压）。
  Widget _realTree(
      BuildContext context, ArchiveFile f, List<ArchiveEntry> entries) {
    final a7 = context.a7;
    if (entries.isEmpty) {
      // 区分「读取失败」与「归档确实为空」
      final err = _insideError;
      return Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          A7Icon(err == null ? A7Icons.info : A7Icons.alert,
              size: 13, color: err == null ? a7.t3 : a7.amber),
          const SizedBox(width: 7),
          Expanded(
            child: Text(
              err ?? '归档内没有条目',
              style: TextStyle(
                  fontSize: 11.5,
                  height: 1.5,
                  color: err == null ? a7.t3 : a7.amber,
                  fontFamily: 'Inter'),
            ),
          ),
        ],
      );
    }
    final total = entries.fold<int>(0, (s, e) => s + e.size);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            A7Icon(A7Icons.archive, size: 12, color: a7.t3),
            const SizedBox(width: 6),
            Text(
              '${entries.length} 个条目 · ${AppStateBytes.format(total)}',
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w600,
                color: a7.t2,
                fontFamily: 'Inter',
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        ...entries.take(40).map((e) {
          final name = e.name.isEmpty ? e.path : e.name;
          return Padding(
            padding: const EdgeInsets.only(bottom: 5),
            child: Row(
              children: [
                // 双击区只包名称/大小/ CRC：眼睛按钮放在双击 recognizer
                // 子树外，否则单击会被手势竞技场吞掉。
                Expanded(
                  child: InkWell(
                    onDoubleTap: e.isDirectory
                        ? null
                        : () => _previewEntry(context, f, e),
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
                            name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                                fontSize: 11,
                                color: a7.t2,
                                fontFamily: 'Inter'),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Text(
                          AppStateBytes.format(e.size),
                          style: TextStyle(
                              fontSize: 10.5,
                              color: a7.t3,
                              fontFamily: 'Inter'),
                        ),
                        if (e.crc != null && e.crc!.isNotEmpty) ...[
                          const SizedBox(width: 6),
                          Text(
                            e.crc!.length > 8 ? e.crc!.substring(0, 8) : e.crc!,
                            style: TextStyle(
                                fontSize: 10,
                                color: a7.t3,
                                fontFamily: 'Inter'),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
                if (!e.isDirectory) ...[
                  const SizedBox(width: 4),
                  A7IconButton(
                    icon: A7Icons.eye,
                    size: 18,
                    tooltip: '预览该条目（免解压读取）',
                    onTap: () => _previewEntry(context, f, e),
                  ),
                ],
              ],
            ),
          );
        }),
        if (entries.length > 40)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(
              '… 其余 ${entries.length - 40} 项未显示',
              style:
                  TextStyle(fontSize: 10.5, color: a7.t3, fontFamily: 'Inter'),
            ),
          ),
      ],
    );
  }

  /// 图谱页签：用真实归档条目生成 treemap（免解压）。
  Widget _treemapBody(BuildContext context, ArchiveFile f) {
    final a7 = context.a7;

    if (f.kind == 'directory') {
      return _folderTreemap(context, f);
    }

    // 非归档或无真实路径 → 提示
    if (f.kind != 'archive' || f.fullPath.isEmpty) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          A7Note(
            text: '空间图谱仅适用于归档文件，请先打开一个归档。',
            tone: a7.amber,
            icon: A7Icons.info,
          ),
        ],
      );
    }

    // 触发加载
    if (_loadingInside) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 26),
        child: Center(
          child: SizedBox(
            height: 20,
            width: 20,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
        ),
      );
    }

    final entries = _inside;
    if (entries == null || entries.isEmpty) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const A7Note(text: '暂无归档内容可分析。'),
          const SizedBox(height: 10),
          A7ToolButton(
            label: '重新读取',
            icon: A7Icons.refresh,
            onTap: () {
              setState(() => _inside = null);
              _ensureInside(f);
            },
          ),
        ],
      );
    }

    // 生成 treemap 条目（按大小降序）
    final cells = entries.where((e) => !e.isDirectory).toList()
      ..sort((a, b) => b.size.compareTo(a.size));

    if (cells.isEmpty) {
      return const A7Note(text: '该归档内没有可分析的文件条目。');
    }

    final top = cells.take(12).toList();
    final totalSize = top.fold<int>(0, (s, e) => s + e.size);
    final others = cells.length - top.length;
    final othersSize = cells.length > top.length
        ? cells.skip(top.length).fold<int>(0, (s, e) => s + e.size)
        : 0;

    final items = <TreemapEntry>[
      for (final e in top)
        TreemapEntry(
          name: e.name.isEmpty ? e.path : e.name,
          size: e.size,
          sizeLabel: AppStateBytes.format(e.size),
          color: _treemapColor(e.name),
        ),
      if (others > 0)
        TreemapEntry(
          name: '其他 ($others 项)',
          size: othersSize,
          sizeLabel: AppStateBytes.format(othersSize),
          color: const Color(0xFF64748b),
        ),
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            A7Icon(A7Icons.treemap, size: 13, color: a7.brand),
            const SizedBox(width: 7),
            Expanded(
              child: Text(
                '${cells.length} 个文件 · 合计 ${AppStateBytes.format(totalSize)}',
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                  color: a7.t2,
                  fontFamily: 'Inter',
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),
        A7Treemap(entries: items, height: 190),
      ],
    );
  }

  Widget _folderTreemap(BuildContext context, ArchiveFile f) {
    final a7 = context.a7;
    final st = context.watch<AppState>();
    if (f.fullPath.isEmpty) {
      return const A7Note(text: '该文件夹没有可访问的磁盘路径。');
    }
    return FutureBuilder<FolderPreviewMetrics?>(
      future: _folderFuture(st, f),
      builder: (context, snap) {
        final data = snap.data;
        if (data == null) {
          return const Padding(
            padding: EdgeInsets.symmetric(vertical: 26),
            child: Center(
              child: SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            ),
          );
        }
        final cells = data.children.where((child) => child.bytes > 0).toList();
        if (cells.isEmpty) {
          return const A7Note(text: '文件夹为空，暂无可分析的空间构成。');
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '${data.fileCount} 个文件 · ${AppState.fmtBytes(data.bytes)}',
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
                color: a7.t2,
                fontFamily: 'Inter',
              ),
            ),
            const SizedBox(height: 10),
            A7Treemap(
              height: 190,
              entries: [
                for (var i = 0; i < cells.length; i++)
                  TreemapEntry(
                    name: cells[i].name,
                    size: cells[i].bytes,
                    sizeLabel: AppState.fmtBytes(cells[i].bytes),
                    color: _treemapColor(cells[i].name),
                  ),
              ],
            ),
          ],
        );
      },
    );
  }

  /// 按扩展名分配 treemap 颜色。
  Color _treemapColor(String name) {
    final lower = name.toLowerCase();
    const palette = [
      Color(0xFF6366f1),
      Color(0xFFa855f7),
      Color(0xFF0ea5e9),
      Color(0xFFec4899),
      Color(0xFFf59e0b),
      Color(0xFF059669),
      Color(0xFFef4444),
      Color(0xFF14b8a6),
    ];
    final dot = lower.lastIndexOf('.');
    if (dot < 0) return palette[lower.hashCode % palette.length];
    final ext = lower.substring(dot + 1);
    var h = 0;
    for (final c in ext.codeUnits) {
      h = (h * 31 + c) & 0x7FFFFFFF;
    }
    return palette[h % palette.length];
  }

  Widget _body(BuildContext context, ArchiveFile f) {
    switch (_tab) {
      case 1:
        return _detailBody(context, f);
      case 2:
        return _hashBody(context, f);
      case 3:
        return _treemapBody(context, f);
      case 4:
        return _timelineBody(context, f);
      default:
        return _previewBody(context, f);
    }
  }

  // ── 预览页签 ───────────────────────────────────────────────
  Widget _previewBody(BuildContext context, ArchiveFile f) {
    final st = context.watch<AppState>();
    switch (f.kind) {
      case 'directory':
        return _folderBody(context, f);
      case 'archive':
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _integrityCheck(context, f),
            const SizedBox(height: 12),
            _audit(context),
            const SizedBox(height: 12),
            // 真实归档内容（免解压读取）
            if (_loadingInside)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 18),
                child: Center(
                  child: SizedBox(
                    height: 20,
                    width: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                ),
              )
            else if (_inside != null)
              _realTree(context, f, _inside!)
            else
              _tree(context, f),
          ],
        );
      case 'code':
        return _codePreview(context, f);
      case 'pdf':
        return _pdfPages(context, f);
      case 'image':
        return _imageInfo(context, f);
      case 'video':
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (f.fullPath.isNotEmpty && !st.lightboxOpen)
              SizedBox(
                height: 260,
                child: A7MediaPlayer(
                  key: ValueKey(f.fullPath),
                  path: f.fullPath,
                  title: f.fullName,
                  audioOnly: false,
                ),
              )
            else if (f.fullPath.isEmpty)
              const A7Note(text: '该条目无对应磁盘文件，无法内嵌播放。')
            else
              const A7Note(text: '灯箱预览已打开，检查器视频已停止。'),
            const SizedBox(height: 10),
            _kvList(context, [
              ['video', '文件大小', f.size],
              ['file', '类型', f.type],
              ['folder', '路径', f.path],
            ]),
          ],
        );
      default:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _kvList(context, [
              ['file', '文件大小', f.size],
              ['archive', '类型', f.type],
              ['folder', '路径', f.path],
            ]),
            const SizedBox(height: 10),
            A7ToolButton(
              label: '打开内嵌预览（图片/文本/音视频/PDF）',
              icon: A7Icons.eye,
              onTap: () => context.read<AppState>().openLightbox(
                    f.fullName,
                    path: f.fullPath.isEmpty ? null : f.fullPath,
                    candidates: context.read<AppState>().files,
                  ),
            ),
            const SizedBox(height: 6),
            const A7Note(
              text: '双击文件列表同样打开内嵌预览；其余类型由系统默认程序打开。',
            ),
          ],
        );
    }
  }

  /// 真实完整性校验入口：调用 IntegrityService.checkNow()。
  Widget _integrityCheck(BuildContext context, ArchiveFile f) {
    final a7 = context.a7;
    final hasRealPath = f.fullPath.isNotEmpty;
    final st = context.watch<AppState>();
    final cached = hasRealPath ? st.integrityOf(f.fullPath) : null;

    return Container(
      padding: const EdgeInsets.all(11),
      decoration: BoxDecoration(
        borderRadius: A7Radius.mB,
        border: Border.all(color: a7.line),
        color: a7.panel2,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              A7Icon(A7Icons.check, size: 13, color: a7.brand),
              const SizedBox(width: 6),
              Text('归档完整性',
                  style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w700,
                      color: a7.t1,
                      fontFamily: 'Inter')),
              const Spacer(),
              if (hasRealPath)
                GestureDetector(
                  onTap: _checking ? null : () => _runIntegrityCheck(st, f),
                  child: Text(
                    _checking ? '校验中…' : (cached == null ? '立即校验' : '重新校验'),
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                      color: _checking ? a7.t4 : a7.brand,
                      fontFamily: 'Inter',
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 7),
          Text(
            hasRealPath ? _checkText(cached, a7) : '该条目无对应磁盘文件（种子数据），无法校验',
            style: TextStyle(
              fontSize: 10.5,
              color: _checkColor(cached, a7),
              fontFamily: 'Inter',
            ),
          ),
        ],
      ),
    );
  }

  String _checkText(cached, A7Theme a7) {
    switch (cached?.state) {
      case IntegrityState.valid:
        return '校验通过 · 归档结构完整';
      case IntegrityState.invalid:
        return '校验失败：${cached?.message ?? "归档损坏"}';
      case IntegrityState.error:
        return '校验异常：${cached?.message ?? ""}';
      case IntegrityState.checking:
        return '正在校验…';
      default:
        return _checkMessage ?? '点击「立即校验」检查归档是否完整';
    }
  }

  Color _checkColor(cached, A7Theme a7) {
    switch (cached?.state) {
      case IntegrityState.valid:
        return a7.green;
      case IntegrityState.invalid:
      case IntegrityState.error:
        return a7.amber;
      default:
        return a7.t3;
    }
  }

  Future<void> _runIntegrityCheck(AppState st, ArchiveFile f) async {
    setState(() {
      _checking = true;
      _checkMessage = null;
    });
    final path = f.fullPath;
    final result = await st.checkIntegrityNow(path);
    if (!_isCurrentPath(path)) return;
    setState(() {
      _checking = false;
      if (result == null) _checkMessage = '未能完成校验';
    });
  }

  /// 真实完整性徽标：读 cached 结果，未校验时不显示绿色「已校验」。
  List<Widget> _integrityTag(BuildContext context, ArchiveFile f) {
    final a7 = context.a7;
    if (f.fullPath.isEmpty) {
      return [A7Tag(text: '未校验', color: a7.t3)];
    }
    final st = context.watch<AppState>();
    final r = st.integrityOf(f.fullPath);
    if (r == null) return [A7Tag(text: '未校验', color: a7.t3)];
    if (r.isValid) return [A7Tag(text: '已校验', color: a7.green)];
    return [A7Tag(text: '校验失败', color: a7.amber)];
  }

  /// 图片信息：真实解码像素尺寸，不编造色彩模式 / DPI / 图层数。
  Widget _imageInfo(BuildContext context, ArchiveFile f) {
    return FutureBuilder<(int, int)?>(
      future: readImageSize(f.fullPath),
      builder: (ctx, snap) {
        final dim = snap.data;
        final loading = snap.connectionState == ConnectionState.waiting;
        final sizeText = dim != null
            ? '${dim.$1} × ${dim.$2} px'
            : (loading
                ? '读取中…'
                : (f.fullPath.isEmpty ? '无磁盘文件，无法读取' : '无法解码（非图片或已损坏）'));
        return _kvList(context, [
          ['image', '像素尺寸', sizeText],
          ['file', '文件大小', f.size],
          ['type', '类型', f.type],
          ['folder', '路径', f.path],
        ]);
      },
    );
  }

  Widget _audit(BuildContext context) {
    final a7 = context.a7;
    return Container(
      padding: const EdgeInsets.all(11),
      decoration: BoxDecoration(
        borderRadius: A7Radius.mB,
        border: Border.all(color: a7.line),
        color: a7.panel2,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              A7Icon(A7Icons.shield, size: 13, color: a7.brand),
              const SizedBox(width: 6),
              Text(
                '解压前结构体检',
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w700,
                  color: a7.t1,
                  fontFamily: 'Inter',
                ),
              ),
              const Spacer(),
              Text(
                _auditHeader(),
                style: TextStyle(
                    fontSize: 10, color: a7.amber, fontFamily: 'Inter'),
              ),
            ],
          ),
          const SizedBox(height: 9),
          for (final r in _auditFindings())
            _auditRow(context, r.$1, r.$2, r.$3),
        ],
      ),
    );
  }

  /// 基于真实归档条目生成体检结论。
  ///
  /// 未加载条目时给出一条中性提示，绝不伪造结论。
  List<(String icon, String text, bool warn)> _auditFindings() {
    final entries = _inside;
    if (entries == null) {
      return const [('clock', '正在等待归档内容加载，加载后自动体检', false)];
    }
    final files = entries.where((e) => !e.isDirectory).toList();
    if (files.isEmpty) {
      return const [('folder', '归档为空或不含文件条目', false)];
    }
    final out = <(String, String, bool)>[];

    // 1) 路径逃逸（.. / 绝对路径）
    final escaping = files
        .where((e) =>
            e.path.startsWith('/') ||
            e.path.startsWith('\\') ||
            e.path.contains('../') ||
            e.path.contains('..\\'))
        .toList();
    if (escaping.isNotEmpty) {
      out.add((
        'alert',
        '发现 ${escaping.length} 个条目含路径逃逸（../ 或绝对路径），解压可能覆盖归档外文件',
        true,
      ));
    }

    // 2) 套娃目录：所有文件共享同一个顶层目录
    final tops = files
        .map((e) => e.path.split(RegExp(r'[/\\]')).first)
        .where((s) => s.isNotEmpty)
        .toSet();
    if (tops.length == 1 && files.length > 1) {
      out.add((
        'layers',
        '所有文件位于同一顶层目录「${tops.first}」，解压后会多出一层文件夹',
        true,
      ));
    }

    // 3) 重复文件名
    final seen = <String, int>{};
    for (final e in files) {
      seen[e.name] = (seen[e.name] ?? 0) + 1;
    }
    final dups = seen.entries.where((e) => e.value > 1).toList();
    if (dups.isNotEmpty) {
      final sample = dups.take(2).map((e) => '${e.key}×${e.value}').join('、');
      out.add((
        'copyall',
        '发现 ${dups.length} 组同名文件（$sample），解压时可能互相覆盖',
        true,
      ));
    }

    // 4) 异常压缩比（潜在压缩炸弹：>10MB 且压缩率 > 95%）
    final bombs =
        files.where((e) => e.size > 10 * 1024 * 1024 && e.ratio > 95).toList();
    if (bombs.isNotEmpty) {
      out.add((
        'alert',
        '${bombs.length} 个条目压缩率异常高（如 ${bombs.first.name}），请警惕压缩炸弹',
        true,
      ));
    }

    if (out.isEmpty) {
      out.add(('check', '结构体检通过：未发现路径逃逸、套娃目录、同名冲突或异常压缩比', false));
    }
    return out;
  }

  String _auditHeader() {
    final entries = _inside;
    if (entries == null) return '加载中';
    final warnCount = _auditFindings().where((r) => r.$3).length;
    return warnCount == 0 ? '未发现问题' : '$warnCount 项需注意';
  }

  Widget _auditRow(BuildContext context, String icon, String text, bool warn) {
    final a7 = context.a7;
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          A7Icon(icon, size: 13, color: warn ? a7.amber : a7.green),
          const SizedBox(width: 7),
          Expanded(
            child: Text(
              text,
              style: TextStyle(
                fontSize: 10.5,
                height: 1.5,
                color: warn ? a7.t2 : a7.green,
                fontFamily: 'Inter',
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 归档内容尚未加载时的占位：如实说明，不虚构文件树。
  Widget _tree(BuildContext context, ArchiveFile f) {
    final a7 = context.a7;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 16),
      decoration: BoxDecoration(
        borderRadius: A7Radius.mB,
        border: Border.all(color: a7.line2),
        color: a7.panel2,
      ),
      child: Row(
        children: [
          A7Icon(f.fullPath.isEmpty ? A7Icons.info : A7Icons.clock,
              size: 14, color: a7.t3),
          const SizedBox(width: 9),
          Expanded(
            child: Text(
              f.fullPath.isEmpty
                  ? '该条目无对应磁盘文件，无法读取归档内容。'
                  : '尚未读取归档内容，切换到此页签后会自动加载。',
              style: TextStyle(
                  fontSize: 11, height: 1.5, color: a7.t3, fontFamily: 'Inter'),
            ),
          ),
        ],
      ),
    );
  }

  /// 代码文件：不内嵌伪造内容，提示用灯箱查看真实文本。
  Widget _codePreview(BuildContext context, ArchiveFile f) {
    return _notPreviewable(context, f, '代码 / 文本');
  }

  /// PDF：不内嵌伪造页缩略图，提示用外部程序打开。

  /// 无内嵌预览能力时的诚实占位。
  Widget _notPreviewable(
      BuildContext context, ArchiveFile? f, String kindLabel) {
    final a7 = context.a7;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 16),
      decoration: BoxDecoration(
        borderRadius: A7Radius.mB,
        border: Border.all(color: a7.line2),
        color: a7.panel2,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          A7Icon(A7Icons.info, size: 14, color: a7.t3),
          const SizedBox(width: 9),
          Expanded(
            child: Text(
              f == null || f.fullPath.isEmpty
                  ? '$kindLabel 内嵌预览不可用：该条目无对应磁盘文件。'
                  : '$kindLabel 暂不支持内嵌预览，可双击文件用系统默认程序打开。',
              style: TextStyle(
                  fontSize: 11, height: 1.5, color: a7.t3, fontFamily: 'Inter'),
            ),
          ),
        ],
      ),
    );
  }

  /// PDF：不内嵌伪造页缩略图，提示用外部程序打开。
  Widget _pdfPages(BuildContext context, ArchiveFile f) {
    if (f.fullPath.isEmpty) {
      return _notPreviewable(context, f, 'PDF');
    }
    return PdfQuickView(
      key: ValueKey(f.fullPath),
      path: f.fullPath,
      height: 420,
    );
  }

  Widget _kvList(BuildContext context, List<List<String>> rows) {
    final a7 = context.a7;
    return Column(
      children: [
        for (final r in rows)
          Container(
            padding: const EdgeInsets.symmetric(vertical: 8),
            decoration: BoxDecoration(
              border: Border(bottom: BorderSide(color: a7.line2)),
            ),
            child: Row(
              children: [
                if (r.length == 3) ...[
                  A7Icon(r[0], size: 12, color: a7.t3),
                  const SizedBox(width: 6),
                ],
                Expanded(
                  child: Text(
                    r[1],
                    style: TextStyle(
                        fontSize: 11, color: a7.t3, fontFamily: 'Inter'),
                  ),
                ),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    r.last,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.right,
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: a7.t2,
                      fontFamily: 'Inter',
                    ),
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }

  // ── 详情页签 ───────────────────────────────────────────────
  Widget _detailBody(BuildContext context, ArchiveFile f) {
    final a7 = context.a7;
    if (f.kind == 'directory') {
      if (f.fullPath.isEmpty) {
        return const A7Note(text: '该文件夹没有可访问的磁盘路径。');
      }
      final st = context.watch<AppState>();
      return FutureBuilder<FolderPreviewMetrics?>(
        future: _folderFuture(st, f),
        builder: (context, snap) {
          final data = snap.data;
          if (data == null) {
            return const Padding(
              padding: EdgeInsets.symmetric(vertical: 24),
              child: Center(
                child: SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              ),
            );
          }
          return _kvList(context, [
            ['folder', '完整名称', data.name],
            ['database', '递归大小', AppState.fmtBytes(data.bytes)],
            ['file', '文件数量', '${data.fileCount}'],
            ['folder', '文件夹数量', '${data.folderCount}'],
            [
              'clock',
              '修改日期',
              data.modified == null
                  ? '—'
                  : data.modified!.toLocal().toString().substring(0, 19),
            ],
            ['folder', '路径', f.fullPath],
            [
              'alert',
              '统计异常',
              data.inaccessibleCount == 0 ? '无' : '${data.inaccessibleCount} 项',
            ],
          ]);
        },
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _passportActions(context, f),
        const SizedBox(height: 16),
        _kvList(context, [
          ['archive', '完整名称', '${f.name}.${f.ext}'],
          ['database', '原始大小', f.size],
          ['package', '压缩后', f.packed],
          ['trend', '体积变化', formatVolumeChange(f.ratio)],
          ['file', '类型', f.type],
          ['clock', '修改日期', f.date],
          ['folder', '来源', f.sourceLabel.isEmpty ? '本地磁盘' : f.sourceLabel],
          ['alert', '状态', f.availability.isEmpty ? '可用' : f.availability],
          ['folder', '路径', f.fullPath.isEmpty ? f.path : f.fullPath],
          ['lock', '磁盘文件', f.fullPath.isEmpty ? '无（非磁盘条目）' : '存在'],
        ]),
        const SizedBox(height: 16),
        Text(
          '文件名编码（乱码修复）',
          style: TextStyle(
            fontSize: 11.5,
            fontWeight: FontWeight.w600,
            color: a7.t2,
            fontFamily: 'Inter',
          ),
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            Text('编码',
                style:
                    TextStyle(fontSize: 11, color: a7.t3, fontFamily: 'Inter')),
            const SizedBox(width: 9),
            A7Segmented(
              options: _encodings,
              selected: _encoding,
              onChanged: (i) {
                setState(() => _encoding = i);
                context.read<AppState>().showToast(
                      '文件名按 ${_encodings[i]} 重新解释显示',
                    );
              },
            ),
          ],
        ),
        const SizedBox(height: 8),
        Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          decoration: BoxDecoration(
            borderRadius: A7Radius.sB,
            border: Border.all(color: a7.line),
            color: a7.panel2,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '${f.name}.${f.ext}',
                style: TextStyle(
                  fontSize: 11,
                  color: a7.t2,
                  fontFamily: 'Inter',
                ),
              ),
              const SizedBox(height: 4),
              Text(
                _encoding == 0
                    ? '当前按 UTF-8 解释（默认）'
                    : '按 ${_encodings[_encoding]} 解释 · 用于校正非 UTF-8 归档的乱码显示',
                style: TextStyle(
                  fontSize: 10,
                  color: a7.t4,
                  fontFamily: 'Inter',
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  // ── 哈希页签 ───────────────────────────────────────────────
  Widget _hashBody(BuildContext context, ArchiveFile f) {
    if (f.kind == 'directory') {
      return _folderHashBody(context, f);
    }
    final a7 = context.a7;

    // 计算中
    if (_hashing) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SizedBox(
            height: 22,
            width: 22,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
          const SizedBox(height: 12),
          Text(
            '正在计算哈希…',
            style: TextStyle(fontSize: 11.5, color: a7.t3, fontFamily: 'Inter'),
          ),
        ],
      );
    }

    // 出错
    if (_hashError != null) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              A7Icon(A7Icons.alert, size: 13, color: a7.amber),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  _hashError!,
                  style: TextStyle(
                      fontSize: 11.5, color: a7.amber, fontFamily: 'Inter'),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          A7ToolButton(
            label: '重试',
            icon: A7Icons.refresh,
            onTap: () {
              _hashedPath = null;
              _ensureHash(f);
            },
          ),
        ],
      );
    }

    // 未计算：不再用拼接出来的伪哈希冒充结果
    final h = _hashes;
    if (h == null) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            f.fullPath.isEmpty
                ? '该条目无对应磁盘文件，无法计算哈希'
                : '尚未计算哈希。点击下方按钮读取真实文件并计算。',
            style: TextStyle(fontSize: 11.5, color: a7.t3, fontFamily: 'Inter'),
          ),
          const SizedBox(height: 12),
          if (f.fullPath.isNotEmpty)
            A7ToolButton(
              label: '计算真实哈希',
              icon: A7Icons.hash,
              onTap: () => _ensureHash(f),
            ),
        ],
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _hashRow(context, 'CRC32', h['CRC32'] ?? '—'),
        _hashRow(context, 'MD5', h['MD5'] ?? '—'),
        _hashRow(context, 'SHA-1', h['SHA-1'] ?? '—'),
        _hashRow(context, 'SHA-256', h['SHA-256'] ?? '—'),
        const SizedBox(height: 14),
        const A7Note(
          text: '哈希值用于验证文件完整性，可比对不同来源的文件是否一致。',
        ),
      ],
    );
  }

  Widget _folderHashBody(BuildContext context, ArchiveFile f) {
    final a7 = context.a7;
    final hash = _folderHashResult;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '目录树哈希按相对路径递归排序，记录类型、路径、链接目标和文件内容；'
          '默认忽略权限与修改时间。',
          style: TextStyle(
            fontSize: 11,
            height: 1.55,
            color: a7.t3,
            fontFamily: 'Inter',
          ),
        ),
        const SizedBox(height: 10),
        Wrap(
          spacing: 7,
          runSpacing: 7,
          children: [
            A7ToolButton(
              label: '包含权限',
              icon: A7Icons.lock,
              active: _folderHashPermissions,
              onTap: () {
                setState(() {
                  _folderHashPermissions = !_folderHashPermissions;
                  _folderHashResult = null;
                  _hashes = null;
                  _hashedPath = null;
                });
              },
            ),
            A7ToolButton(
              label: '包含修改时间',
              icon: A7Icons.clock,
              active: _folderHashModified,
              onTap: () {
                setState(() {
                  _folderHashModified = !_folderHashModified;
                  _folderHashResult = null;
                  _hashes = null;
                  _hashedPath = null;
                });
              },
            ),
            A7ToolButton(
              label: hash == null ? '计算目录树哈希' : '重新计算',
              icon: A7Icons.hash,
              onTap: _hashing || f.fullPath.isEmpty
                  ? null
                  : () {
                      setState(() {
                        _folderHashResult = null;
                        _hashes = null;
                        _hashedPath = null;
                      });
                      _ensureHash(f);
                    },
            ),
          ],
        ),
        if (_hashing) ...[
          const SizedBox(height: 14),
          const LinearProgressIndicator(minHeight: 2),
          const SizedBox(height: 8),
          Text(
            '正在读取并哈希完整目录内容…',
            style: TextStyle(fontSize: 10.5, color: a7.t3),
          ),
        ],
        if (_hashError != null) ...[
          const SizedBox(height: 12),
          A7Note(
            text: _hashError!,
            tone: a7.amber,
            icon: A7Icons.alert,
          ),
        ],
        if (hash != null) ...[
          const SizedBox(height: 12),
          _hashRow(context, 'CRC32', hash.hashes['CRC32'] ?? '—'),
          _hashRow(context, 'MD5', hash.hashes['MD5'] ?? '—'),
          _hashRow(context, 'SHA-1', hash.hashes['SHA-1'] ?? '—'),
          _hashRow(context, 'SHA-256', hash.hashes['SHA-256'] ?? '—'),
          const SizedBox(height: 8),
          Text(
            '${hash.files} 个文件 · ${hash.folders} 个文件夹 · '
            '${hash.symlinks} 个符号链接 · ${AppState.fmtBytes(hash.bytes)}',
            style: TextStyle(
              fontSize: 10.5,
              color: a7.t3,
              fontFamily: 'Inter',
            ),
          ),
        ],
      ],
    );
  }

  Widget _hashRow(BuildContext context, String label, String value) {
    final a7 = context.a7;
    return Padding(
      padding: const EdgeInsets.only(bottom: 9),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              A7Icon(A7Icons.hash, size: 12, color: a7.t3),
              const SizedBox(width: 6),
              Text(
                label,
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: a7.t3,
                  fontFamily: 'Inter',
                ),
              ),
            ],
          ),
          const SizedBox(height: 5),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 7),
            decoration: BoxDecoration(
              borderRadius: A7Radius.sB,
              border: Border.all(color: a7.line2),
              color: a7.panel2,
            ),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    value,
                    style: TextStyle(
                      fontSize: 10,
                      color: a7.t2,
                      fontFamily: 'JetBrains Mono',
                      fontFamilyFallback: const [
                        'Menlo',
                        'Consolas',
                        'monospace'
                      ],
                    ),
                  ),
                ),
                GestureDetector(
                  onTap: value == '—'
                      ? null
                      : () async {
                          await Clipboard.setData(ClipboardData(text: value));
                          if (context.mounted) {
                            context.read<AppState>().showToast('$label 已复制');
                          }
                        },
                  child: A7Icon(A7Icons.copy, size: 13, color: a7.t3),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
