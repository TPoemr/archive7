import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import '../../engine/platform_env_entry.dart';
import 'package:provider/provider.dart';

import '../../core/router.dart';
import '../../core/state/app_state.dart';
import '../../core/files/file_operations.dart';
import '../../core/files/file_thumbnail_service.dart';
import '../../core/files/file_undo_history.dart';
import '../../core/files/transfer_queue.dart';
import '../../core/files/smart_collection_service.dart';
import '../../core/picker/file_picker.dart';
import '../../core/state/file_view_model.dart';
import '../../core/state/models.dart';
import '../../core/sync/sync_center_state.dart';
import '../../engine/archive_service.dart';
import '../../core/theme/theme_extension.dart';
import '../icons/a7_icons.dart';
import '../widgets/controls.dart';
import '../widgets/drop_zone.dart';
import '../widgets/file_picker_dialog.dart';
import '../widgets/file_table.dart';
import '../widgets/file_thumbnail.dart';
import '../widgets/trash_dialog.dart';
import 'archive_editor_dialog.dart';
import 'batch_rename_dialog.dart';
import 'file_compare_dialog.dart';
import 'file_permissions_dialog.dart';
import 'volume_manager_dialog.dart';
import 'archive_mounts_dialog.dart';

class A7BrowseView extends StatefulWidget {
  const A7BrowseView({super.key, this.thumbnailService});

  final FileThumbnailService? thumbnailService;

  @override
  State<A7BrowseView> createState() => _A7BrowseViewState();
}

class _A7BrowseViewState extends State<A7BrowseView> {
  final TextEditingController _search = TextEditingController();
  String _query = '';
  String? _currentPath;
  final FileUndoHistory _undo = FileUndoHistory();
  bool _undoRegistered = false;
  List<String> _clipboard = const [];
  bool _clipboardCut = false;
  bool _favoritesOnly = false;
  bool _userDirsExpanded = false;
  bool _spatialMode = false;
  bool _dualPane = false;
  double _dualRatio = 0.5;
  bool _secondaryActive = false;
  final TextEditingController _secondarySearch = TextEditingController();
  String _secondaryQuery = '';
  late final TransferQueue _transferQueue;
  FileSmartFilter _smartFilter = FileSmartFilter.all;
  final Map<FileSmartFilter, Set<String>> _smartMatches = {};
  bool _smartScanning = false;
  int _smartGeneration = 0;
  String? _smartScanKey;

  /// 当前排序方式（null 为后端原始顺序）。
  String? _sortBy;

  @override
  void initState() {
    super.initState();
    _search.addListener(_onSearchChanged);
    _secondarySearch.addListener(_onSecondarySearchChanged);
    _transferQueue = TransferQueue(
      undo: _undo,
      onChanged: _refreshAfterTransfer,
    );
    _undo.addListener(_refreshUndo);
    unawaited(_undo.loadPersistent());
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(_scanRealDirectory());
      unawaited(context.read<AppState>().refreshMountLocations());
    });
  }

  void _onSecondarySearchChanged() {
    setState(
        () => _secondaryQuery = _secondarySearch.text.trim().toLowerCase());
  }

  void _onSearchChanged() {
    final raw = _search.text.trim();
    if (raw != _query) _clearSelectionForFilter();
    if (raw.startsWith('>')) {
      final command = raw.substring(1).trim();
      if (command == '收藏') {
        _clearSelectionForFilter();
        setState(() => _favoritesOnly = true);
        _search.clear();
        return;
      }
      final filter = switch (command) {
        '大文件' => FileSmartFilter.large,
        '同步目录' => FileSmartFilter.syncFolders,
        '归档文件' => FileSmartFilter.archives,
        '最近修改' => FileSmartFilter.recent,
        '重复候选' => FileSmartFilter.duplicates,
        '冲突文件' => FileSmartFilter.conflicts,
        '全部' => FileSmartFilter.all,
        _ => null,
      };
      if (filter != null) {
        setState(() => _smartFilter = filter);
        _search.clear();
        return;
      }
    }
    setState(() => _query = raw);
  }

  void _setSmartFilter(FileSmartFilter filter) {
    if (_smartFilter != filter) _clearSelectionForFilter();
    setState(() => _smartFilter = filter);
    unawaited(_runSmartScan(filter));
  }

  void _clearSelectionForFilter() {
    final st = context.read<AppState>();
    if (st.selectedPaths.isNotEmpty) st.clearSelect();
  }

  Future<void> _runSmartScan(FileSmartFilter filter) async {
    if (!filter.needsScan) {
      if (mounted) setState(() => _smartScanning = false);
      return;
    }
    final st = context.read<AppState>();
    final key = st.files.map((file) => file.fullPath).join('\u0000');
    if (_smartScanKey == key && _smartMatches.containsKey(filter)) return;
    final generation = ++_smartGeneration;
    if (mounted) {
      setState(() {
        _smartScanning = true;
        _smartMatches[filter] = const {};
      });
    }
    final matches = await SmartCollectionService.scan(
      st.files,
      filter,
      syncFolders: st.syncCenter.folders,
      syncConflicts: st.syncCenter.conflicts,
    );
    if (!mounted || generation != _smartGeneration) return;
    setState(() {
      _smartMatches[filter] = matches;
      _smartScanKey = key;
      _smartScanning = false;
    });
  }

  void _refreshUndo() {
    if (mounted) setState(() {});
  }

  /// 桌面端：扫描真实目录。
  ///
  /// 统一走 [AppState.scanRealDirectory]，它会把失败原因写进 `scanError`；
  /// 之前这里自己调 service 并且只在「结果非空」时替换列表，
  /// 空目录与读取失败都无法暴露。
  Future<void> _scanRealDirectory() async {
    if (!platformHasFileSystem) return;
    final st = context.read<AppState>();
    await st.refreshCurrentBrowse();
    if (mounted) await _runSmartScan(_smartFilter);
  }

  @override
  void dispose() {
    _smartGeneration++;
    _search.dispose();
    _secondarySearch.dispose();
    _transferQueue.dispose();
    _undo.removeListener(_refreshUndo);
    _undo.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    if (!_undoRegistered) {
      _undoRegistered = true;
      context.read<AppState>().registerUndoHistory(_undo);
    }
    _undo.maxEntries = context.read<AppState>().undoMaxEntries;
    final st = context.watch<AppState>();
    final files = st.files.where((f) {
      if (_smartFilter.needsScan) {
        final matches = _smartMatches[_smartFilter];
        if (matches == null || !matches.contains(p.normalize(f.fullPath))) {
          return false;
        }
      } else if (!matchesFileSmartFilter(
          f, _smartFilter, st.syncCenter.folders)) {
        return false;
      }
      if (_favoritesOnly && !st.isFavorite(f.fullPath)) return false;
      if (_query.isEmpty) return true;
      final q = _query.toLowerCase();
      return f.name.toLowerCase().contains(q) ||
          f.ext.toLowerCase().contains(q) ||
          st.tagsFor(f.fullPath).any((tag) => tag.toLowerCase().contains(q));
    }).toList();
    final localToGlobal = globalFileIndexes(st.files, files);
    int globalIndex(int local) =>
        local >= 0 && local < localToGlobal.length ? localToGlobal[local] : -1;
    final focusedPath = st.focusedArchiveFile?.fullPath;
    final currentPath = focusedPath ??
        (_currentPath != null &&
                files.any((file) => file.fullPath == _currentPath)
            ? _currentPath
            : null);
    int? localCurrent;
    if (currentPath != null) {
      for (var i = 0; i < files.length; i++) {
        if (files[i].fullPath == currentPath) {
          localCurrent = i;
          break;
        }
      }
    }
    final selectedPaths = st.selectedPaths;
    final localSelection = <int>{
      for (var i = 0; i < files.length; i++)
        if (files[i].fullPath.isNotEmpty &&
            selectedPaths.contains(files[i].fullPath))
          i,
    };
    final narrow = MediaQuery.of(context).size.width < 900;

    void selectFile(int i) {
      final gi = globalIndex(i);
      if (gi < 0) return;
      setState(() => _currentPath = st.files[gi].fullPath);
      st.focusFile(gi);
      st.toggleSelect(gi);
    }

    void selectSpatialFile(int i) {
      final gi = globalIndex(i);
      if (gi < 0) return;
      setState(() => _currentPath = st.files[gi].fullPath);
      st.focusFile(gi, revealInspector: false);
      final additive = HardwareKeyboard.instance.isControlPressed ||
          HardwareKeyboard.instance.isMetaPressed ||
          HardwareKeyboard.instance.isShiftPressed;
      if (additive) {
        st.toggleSelect(gi);
      } else {
        st.selectFileAt(gi);
      }
    }

    void stepSpatialFile(int delta) {
      if (files.isEmpty) return;
      final int next;
      if (delta == -files.length) {
        next = 0;
      } else if (delta == files.length) {
        next = files.length - 1;
      } else {
        next = localCurrent == null
            ? (delta > 0 ? 0 : files.length - 1)
            : (localCurrent + delta).clamp(0, files.length - 1);
      }
      selectSpatialFile(next);
    }

    void openFile(int i, {bool focusInspector = true}) {
      final gi = globalIndex(i);
      if (gi < 0) return;
      final f = st.files[gi];
      if (f.kind == 'directory') {
        _search.clear();
        st.scanRealDirectory(f.fullPath);
        return;
      }
      if (focusInspector) st.focusFile(gi);
      st.openLightbox(
        f.fullName,
        path: f.fullPath.isEmpty ? null : f.fullPath,
        candidates: files,
      );
    }

    void contextMenu(int i, Offset position) {
      _secondaryActive = false;
      final gi = globalIndex(i);
      if (gi < 0) return;
      st.focusFile(gi);
      if (!st.selectedPaths.contains(st.files[gi].fullPath)) {
        st.selectFileAt(gi);
      }
      _showContextMenu(context, position, gi);
    }

    return Column(
      children: [
        _toolbar(context),
        if (st.syncBrowseLoading)
          Container(
            margin: const EdgeInsets.fromLTRB(12, 0, 12, 8),
            padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 5),
            decoration: BoxDecoration(
              color: a7.soft,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: a7.line),
            ),
            child: Row(
              children: [
                Icon(Icons.sync, size: 14, color: a7.brand),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '正在扫描 · 已显示 ${st.files.length} 项',
                    style: TextStyle(fontSize: 11, color: a7.t2),
                  ),
                ),
                TextButton(
                  onPressed: st.cancelBrowseScan,
                  child: const Text('取消'),
                ),
              ],
            ),
          ),
        if (_activeSelectionCount(st) > 1)
          A7BatchBar(
            count: _activeSelectionCount(st),
            onCompress: () => st.openWizard('新建压缩包'),
            onBatchRename: () => _batchRename(context),
            onCompare: _activeSelectionCount(st) == 2
                ? () => _compareSelection(context)
                : null,
            onClear: _secondaryActive
                ? st.secondaryBrowse.clearSelection
                : st.clearSelect,
          ),
        // 扫描失败与「目录为空」是两件事，必须显式提示
        if (st.scanError != null)
          Container(
            margin: const EdgeInsets.fromLTRB(12, 0, 12, 8),
            padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
            decoration: BoxDecoration(
              color: a7.amberSoft,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: a7.amber.withValues(alpha: 0.35)),
            ),
            child: Row(
              children: [
                A7Icon(A7Icons.alert, size: 13, color: a7.amber),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    st.scanError!,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                        fontSize: 11, color: a7.amber, fontFamily: 'Inter'),
                  ),
                ),
                GestureDetector(
                  onTap: st.refreshCurrentBrowse,
                  child: Text(
                    '重试',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: a7.amber,
                      fontFamily: 'Inter',
                    ),
                  ),
                ),
              ],
            ),
          ),
        Expanded(
          child: _dualPane && !narrow
              ? _dualWorkspace(
                  context,
                  files,
                  localSelection,
                  localCurrent,
                  selectFile,
                  openFile,
                  contextMenu,
                )
              : Stack(
                  children: [
                    Positioned.fill(
                      left: narrow ? 0 : 196,
                      top: narrow ? 52 : 0,
                      child: Container(
                        margin: EdgeInsets.fromLTRB(
                            narrow ? 12 : 0, narrow ? 8 : 12, 12, 0),
                        decoration: BoxDecoration(
                          color: a7.panel,
                          borderRadius: BorderRadius.circular(11),
                          border: Border.all(color: a7.line),
                        ),
                        clipBehavior: Clip.antiAlias,
                        child: CallbackShortcuts(
                          bindings: {
                            const SingleActivator(LogicalKeyboardKey.keyX,
                                control: true): _cutSelection,
                            const SingleActivator(LogicalKeyboardKey.keyC,
                                control: true): _copySelection,
                            const SingleActivator(LogicalKeyboardKey.keyV,
                                control: true): _paste,
                            const SingleActivator(LogicalKeyboardKey.keyZ,
                                control: true): _undoLast,
                            const SingleActivator(LogicalKeyboardKey.keyY,
                                control: true): _redoLast,
                            const SingleActivator(
                              LogicalKeyboardKey.keyZ,
                              control: true,
                              shift: true,
                            ): _redoLast,
                            const SingleActivator(LogicalKeyboardKey.f2): () =>
                                _rename(context),
                            const SingleActivator(LogicalKeyboardKey.delete):
                                () => _delete(context),
                          },
                          child: Focus(
                            autofocus: true,
                            child: A7DropZone(
                              onDrop: _handleDrop,
                              child: _spatialMode
                                  ? _spatialView(
                                      context,
                                      files,
                                      localSelection,
                                      localCurrent,
                                      selectSpatialFile,
                                      (i) => openFile(i, focusInspector: false),
                                      stepSpatialFile,
                                      contextMenu,
                                    )
                                  : A7FileTable(
                                      files: files,
                                      selected: localSelection,
                                      gridMode: st.gridMode,
                                      unified: true,
                                      currentFile: localCurrent,
                                      onSelect: selectFile,
                                      onOpen: openFile,
                                      onContextMenu: contextMenu,
                                      onMoveToDirectory:
                                          (sources, destination) {
                                        unawaited(
                                          _transferPaths(
                                            context,
                                            sources,
                                            destination,
                                            move: true,
                                          ),
                                        );
                                      },
                                    ),
                            ),
                          ),
                        ),
                      ),
                    ),
                    Positioned(
                      left: 12,
                      right: narrow ? 12 : null,
                      top: 0,
                      width: narrow ? null : 188,
                      height: narrow ? 44 : null,
                      child: _locationSidebar(context, horizontal: narrow),
                    ),
                  ],
                ),
        ),
        _transferDock(context),
        _statusBar(context),
      ],
    );
  }

  int _activeSelectionCount(AppState st) => _secondaryActive
      ? st.secondaryBrowse.selectedPaths.length
      : st.selectedCount;

  Widget _dualWorkspace(
    BuildContext context,
    List<ArchiveFile> primaryFiles,
    Set<int> primarySelection,
    int? primaryCurrent,
    ValueChanged<int> onPrimarySelect,
    ValueChanged<int> onPrimaryOpen,
    void Function(int, Offset) onPrimaryContextMenu,
  ) {
    final st = context.watch<AppState>();
    return LayoutBuilder(
      builder: (context, constraints) {
        final paneWidth = constraints.maxWidth - 201;
        final minimumPane = paneWidth < 440 ? paneWidth / 2 : 220.0;
        final primaryWidth = (paneWidth * _dualRatio)
            .clamp(minimumPane, paneWidth - minimumPane);
        return Row(
          children: [
            SizedBox(
              width: 196,
              child: _locationSidebar(context, horizontal: false),
            ),
            SizedBox(
              width: primaryWidth.toDouble(),
              child: Container(
                margin: const EdgeInsets.fromLTRB(0, 12, 0, 0),
                decoration: BoxDecoration(
                  color: context.a7.panel,
                  borderRadius: BorderRadius.circular(11),
                  border: Border.all(
                    color:
                        _secondaryActive ? context.a7.line : context.a7.brand,
                  ),
                ),
                clipBehavior: Clip.antiAlias,
                child: Column(
                  children: [
                    _paneHeader(
                      context,
                      title: '主栏',
                      path: st.fileSpaceScope == FileSpaceScope.local
                          ? st.currentDir
                          : st.fileSpaceScopeLabel,
                      actions: [
                        IconButton(
                          tooltip: '复制到副栏',
                          onPressed: st.isAggregateView
                              ? null
                              : () => _sendPaneToOther(
                                  sourceSecondary: false, move: false),
                          icon: const Icon(Icons.copy_all_outlined, size: 16),
                        ),
                        IconButton(
                          tooltip: '移动到副栏',
                          onPressed: st.isAggregateView
                              ? null
                              : () => _sendPaneToOther(
                                  sourceSecondary: false, move: true),
                          icon: const Icon(Icons.drive_file_move_outline,
                              size: 16),
                        ),
                      ],
                    ),
                    Expanded(
                      child: A7FileTable(
                        files: primaryFiles,
                        selected: primarySelection,
                        gridMode: st.gridMode,
                        unified: true,
                        currentFile: primaryCurrent,
                        onSelect: (index) {
                          _secondaryActive = false;
                          onPrimarySelect(index);
                        },
                        onOpen: (index) {
                          _secondaryActive = false;
                          onPrimaryOpen(index);
                        },
                        onContextMenu: onPrimaryContextMenu,
                        onMoveToDirectory: (sources, destination) => unawaited(
                          _transferPaths(context, sources, destination,
                              move: true),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onHorizontalDragUpdate: (details) {
                setState(() {
                  _dualRatio = (_dualRatio + details.delta.dx / paneWidth)
                      .clamp(0.25, 0.75);
                });
              },
              child: MouseRegion(
                cursor: SystemMouseCursors.resizeLeftRight,
                child: Container(
                  width: 5,
                  color: context.a7.line2,
                  child: Center(
                    child: Container(
                      width: 2,
                      height: 42,
                      decoration: BoxDecoration(
                        color: context.a7.t4,
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                  ),
                ),
              ),
            ),
            Expanded(
              child: Container(
                margin: const EdgeInsets.fromLTRB(0, 12, 12, 0),
                decoration: BoxDecoration(
                  color: context.a7.panel,
                  borderRadius: BorderRadius.circular(11),
                  border: Border.all(
                    color:
                        _secondaryActive ? context.a7.brand : context.a7.line,
                  ),
                ),
                clipBehavior: Clip.antiAlias,
                child: ListenableBuilder(
                  listenable: st.secondaryBrowse,
                  builder: (context, _) => _secondaryPane(context),
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _paneHeader(
    BuildContext context, {
    required String title,
    required String path,
    List<Widget> actions = const [],
    Widget? leading,
  }) {
    final a7 = context.a7;
    return Container(
      height: 44,
      padding: const EdgeInsets.symmetric(horizontal: 9),
      decoration: BoxDecoration(
        color: a7.panel2,
        border: Border(bottom: BorderSide(color: a7.line)),
      ),
      child: Row(
        children: [
          if (leading != null) ...[leading, const SizedBox(width: 7)],
          Text(title,
              style: TextStyle(
                  fontSize: 11, fontWeight: FontWeight.w700, color: a7.t2)),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              path,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 10.5, color: a7.t3),
            ),
          ),
          ...actions,
        ],
      ),
    );
  }

  Widget _secondaryPane(BuildContext context) {
    final a7 = context.a7;
    final st = context.read<AppState>();
    final secondary = st.secondaryBrowse;
    final files = secondary.files.where((file) {
      if (_secondaryQuery.isEmpty) return true;
      return file.fullName.toLowerCase().contains(_secondaryQuery) ||
          st
              .tagsFor(file.fullPath)
              .any((tag) => tag.toLowerCase().contains(_secondaryQuery));
    }).toList();
    final selection = <int>{
      for (var i = 0; i < files.length; i++)
        if (secondary.selectedPaths.contains(files[i].fullPath)) i,
    };
    int? current;
    for (var i = 0; i < files.length; i++) {
      if (files[i].fullPath == secondary.focusedPath) {
        current = i;
        break;
      }
    }
    return Column(
      children: [
        _paneHeader(
          context,
          title: '副栏',
          path: secondary.currentDir,
          leading: IconButton(
            tooltip: '选择目录',
            onPressed: _chooseSecondaryDirectory,
            icon: const Icon(Icons.folder_open_outlined, size: 16),
          ),
          actions: [
            IconButton(
              tooltip: '上一级',
              onPressed: p.dirname(secondary.currentDir) == secondary.currentDir
                  ? null
                  : () => secondary.scan(p.dirname(secondary.currentDir)),
              icon: const Icon(Icons.arrow_upward, size: 16),
            ),
            IconButton(
              tooltip: '刷新',
              onPressed: () => secondary.scan(secondary.currentDir),
              icon: const Icon(Icons.refresh, size: 16),
            ),
            IconButton(
              tooltip: '复制到主栏',
              onPressed: st.isAggregateView
                  ? null
                  : () => _sendPaneToOther(sourceSecondary: true, move: false),
              icon: const Icon(Icons.copy_all_outlined, size: 16),
            ),
            IconButton(
              tooltip: '移动到主栏',
              onPressed: st.isAggregateView
                  ? null
                  : () => _sendPaneToOther(sourceSecondary: true, move: true),
              icon: const Icon(Icons.drive_file_move_outline, size: 16),
            ),
          ],
        ),
        Padding(
          padding: const EdgeInsets.all(7),
          child: TextField(
            controller: _secondarySearch,
            style: TextStyle(fontSize: 11, color: a7.t2),
            decoration: InputDecoration(
              isDense: true,
              hintText: '筛选副栏文件',
              prefixIcon: const Icon(Icons.search, size: 15),
              border:
                  OutlineInputBorder(borderRadius: BorderRadius.circular(7)),
            ),
          ),
        ),
        if (secondary.loading) const LinearProgressIndicator(minHeight: 2),
        if (secondary.error != null)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            child: Text(secondary.error!,
                style: TextStyle(fontSize: 10, color: a7.amber)),
          ),
        Expanded(
          child: A7DropZone(
            onDrop: (paths) => unawaited(
              _transferPaths(context, paths, secondary.currentDir, move: false),
            ),
            child: A7FileTable(
              files: files,
              selected: selection,
              gridMode: st.gridMode,
              unified: true,
              currentFile: current,
              onSelect: (index) {
                _secondaryActive = true;
                final file = files[index];
                final additive = HardwareKeyboard.instance.isControlPressed ||
                    HardwareKeyboard.instance.isMetaPressed ||
                    HardwareKeyboard.instance.isShiftPressed;
                if (additive) {
                  secondary.toggleSelect(file.fullPath);
                } else {
                  secondary.select(file.fullPath);
                }
                st.focusArchiveFile(file, revealInspector: false);
              },
              onOpen: (index) {
                _secondaryActive = true;
                final file = files[index];
                if (file.kind == 'directory') {
                  secondary.scan(file.fullPath);
                  return;
                }
                st.focusArchiveFile(file, revealInspector: false);
                st.openLightbox(file.fullName,
                    path: file.fullPath, candidates: files);
              },
              onContextMenu: (index, position) {
                _secondaryActive = true;
                final file = files[index];
                if (!secondary.selectedPaths.contains(file.fullPath)) {
                  secondary.select(file.fullPath);
                }
                st.focusArchiveFile(file, revealInspector: false);
                _showSecondaryContextMenu(context, position);
              },
              onMoveToDirectory: (sources, destination) => unawaited(
                _transferPaths(context, sources, destination, move: true),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Future<void> _chooseSecondaryDirectory() async {
    final st = context.read<AppState>();
    final picked = await A7FilePickerDialog.show(
      context,
      title: '选择副栏目录',
      mode: PickerMode.directory,
      initialDirectory: st.secondaryBrowse.currentDir,
    );
    if (picked.isEmpty || picked.first.path.isEmpty || !mounted) return;
    _secondaryActive = true;
    await st.secondaryBrowse.scan(picked.first.path);
  }

  Future<void> _sendPaneToOther({
    required bool sourceSecondary,
    required bool move,
  }) async {
    final st = context.read<AppState>();
    _secondaryActive = sourceSecondary;
    final destination =
        _secondaryActive ? st.currentDir : st.secondaryBrowse.currentDir;
    if (_secondaryActive && st.isAggregateView) {
      st.showToast('请先把主栏切换到具体目录');
      return;
    }
    await _transferPaths(context, _selectedPaths(st), destination, move: move);
  }

  Future<void> _showSecondaryContextMenu(
      BuildContext context, Offset position) async {
    final action = await showMenu<String>(
      context: context,
      position: RelativeRect.fromLTRB(
          position.dx, position.dy, position.dx, position.dy),
      items: const [
        PopupMenuItem(value: 'copy', child: Text('复制到主栏')),
        PopupMenuItem(value: 'move', child: Text('移动到主栏')),
        PopupMenuItem(value: 'preview', child: Text('在检查器中预览')),
      ],
    );
    if (!context.mounted || action == null) return;
    if (action == 'preview') {
      context.read<AppState>().openInspector();
      return;
    }
    await _sendPaneToOther(sourceSecondary: true, move: action == 'move');
  }

  Future<void> _refreshAfterTransfer() async {
    if (!mounted) return;
    final st = context.read<AppState>();
    await st.refreshCurrentBrowse();
    if (mounted) await st.secondaryBrowse.scan(st.secondaryBrowse.currentDir);
  }

  Widget _spatialView(
    BuildContext context,
    List<ArchiveFile> files,
    Set<int> selected,
    int? current,
    ValueChanged<int> onSelect,
    ValueChanged<int> onOpen,
    ValueChanged<int> onStep,
    void Function(int, Offset) onContextMenu,
  ) {
    final a7 = context.a7;
    final st = context.watch<AppState>();
    final compact = st.compactDensity;
    final service = widget.thumbnailService ?? FileThumbnailService.instance;
    if (files.isEmpty) {
      return Center(
        child: Text('当前范围没有项目', style: TextStyle(color: a7.t3)),
      );
    }
    final groups = <String, List<int>>{};
    for (var i = 0; i < files.length; i++) {
      final file = files[i];
      final lane = switch (file.kind) {
        'directory' => '文件夹',
        'archive' => '归档',
        'image' || 'video' => '媒体',
        'sheet' || 'code' || 'pdf' => '文档',
        _ => '其他',
      };
      groups.putIfAbsent(lane, () => []).add(i);
    }
    const order = ['文件夹', '媒体', '文档', '归档', '其他'];
    return CallbackShortcuts(
      bindings: st.keyboardNav
          ? {
              const SingleActivator(LogicalKeyboardKey.arrowRight): () =>
                  onStep(1),
              const SingleActivator(LogicalKeyboardKey.arrowLeft): () =>
                  onStep(-1),
              const SingleActivator(LogicalKeyboardKey.arrowDown): () =>
                  onStep(1),
              const SingleActivator(LogicalKeyboardKey.arrowUp): () =>
                  onStep(-1),
              const SingleActivator(LogicalKeyboardKey.home): () =>
                  onStep(-files.length),
              const SingleActivator(LogicalKeyboardKey.end): () =>
                  onStep(files.length),
              if (current != null)
                const SingleActivator(LogicalKeyboardKey.enter): () =>
                    onOpen(current),
            }
          : const {},
      child: CustomScrollView(
        cacheExtent: 120,
        slivers: [
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(14, 14, 14, 0),
            sliver: SliverToBoxAdapter(
              child: Column(
                children: [
                  Row(
                    children: [
                      Icon(Icons.hub_outlined, size: 15, color: a7.brand),
                      const SizedBox(width: 7),
                      Text(
                        '空间',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          color: a7.t1,
                          fontFamily: 'Inter',
                        ),
                      ),
                      const SizedBox(width: 7),
                      Text(
                        '${files.length} 项',
                        style: TextStyle(fontSize: 11, color: a7.t3),
                      ),
                      const Spacer(),
                      ToggleButtons(
                        isSelected: [compact, !compact],
                        onPressed: (index) => st.setDensity(index == 0),
                        borderRadius: BorderRadius.circular(7),
                        constraints: const BoxConstraints(minHeight: 28),
                        children: const [
                          Padding(
                            padding: EdgeInsets.symmetric(horizontal: 9),
                            child: Text('紧凑', style: TextStyle(fontSize: 11)),
                          ),
                          Padding(
                            padding: EdgeInsets.symmetric(horizontal: 9),
                            child: Text('舒展', style: TextStyle(fontSize: 11)),
                          ),
                        ],
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  if (current != null &&
                      current >= 0 &&
                      current < files.length) ...[
                    _spatialHero(
                      context,
                      files[current],
                      current,
                      compact,
                      service,
                      onOpen,
                      onStep,
                      onContextMenu,
                    ),
                    const SizedBox(height: 12),
                  ],
                ],
              ),
            ),
          ),
          for (final lane in order)
            if (groups[lane] != null)
              SliverPadding(
                padding: const EdgeInsets.only(bottom: 12),
                sliver: _spatialGroup(
                  context,
                  lane,
                  groups[lane]!,
                  files,
                  selected,
                  current,
                  compact,
                  service,
                  onSelect,
                  onOpen,
                  onContextMenu,
                ),
              ),
        ],
      ),
    );
  }

  Widget _spatialGroup(
    BuildContext context,
    String lane,
    List<int> indexes,
    List<ArchiveFile> files,
    Set<int> selected,
    int? current,
    bool compact,
    FileThumbnailService service,
    ValueChanged<int> onSelect,
    ValueChanged<int> onOpen,
    void Function(int, Offset) onContextMenu,
  ) {
    final a7 = context.a7;
    return DecoratedSliver(
      decoration: BoxDecoration(
        color: a7.panel2,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: a7.line2),
      ),
      sliver: SliverMainAxisGroup(
        slivers: [
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(11, 11, 11, 0),
              child: Row(
                children: [
                  Icon(_spatialLaneIcon(lane), size: 14, color: a7.brand),
                  const SizedBox(width: 6),
                  Text(
                    '$lane · ${indexes.length}',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: a7.t2,
                      fontFamily: 'Inter',
                    ),
                  ),
                ],
              ),
            ),
          ),
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(11, 9, 11, 11),
            sliver: SliverLayoutBuilder(
              builder: (context, constraints) {
                final spacing = compact ? 8.0 : 10.0;
                final preferredWidth = compact ? 158.0 : 196.0;
                final columns = (constraints.crossAxisExtent / preferredWidth)
                    .floor()
                    .clamp(1, 12);
                return SliverGrid.builder(
                  itemCount: indexes.length,
                  gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: columns,
                    crossAxisSpacing: spacing,
                    mainAxisSpacing: spacing,
                    mainAxisExtent: compact ? 154 : 190,
                  ),
                  itemBuilder: (context, position) {
                    final index = indexes[position];
                    return _spatialCard(
                      context,
                      files[index],
                      index,
                      selected.contains(index),
                      current == index,
                      compact,
                      service,
                      onSelect,
                      onOpen,
                      onContextMenu,
                    );
                  },
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _spatialCard(
    BuildContext context,
    ArchiveFile file,
    int index,
    bool selected,
    bool current,
    bool compact,
    FileThumbnailService service,
    ValueChanged<int> onSelect,
    ValueChanged<int> onOpen,
    void Function(int, Offset) onContextMenu,
  ) {
    final a7 = context.a7;
    final sourceColor = switch (file.sourceKind) {
      FileSourceKind.local => a7.green,
      FileSourceKind.mount => a7.brand,
      FileSourceKind.sync => a7.brand2,
    };
    final sourceIcon = switch (file.sourceKind) {
      FileSourceKind.local => Icons.computer_outlined,
      FileSourceKind.mount => Icons.usb_outlined,
      FileSourceKind.sync => Icons.cloud_outlined,
    };
    return SizedBox(
      width: compact ? 158 : 196,
      child: Semantics(
        label: file.fullName,
        selected: selected,
        child: Tooltip(
          message: file.fullName,
          child: GestureDetector(
            onSecondaryTapDown: (details) =>
                onContextMenu(index, details.globalPosition),
            child: Material(
              color: selected || current ? a7.soft : a7.panel,
              borderRadius: BorderRadius.circular(9),
              child: InkWell(
                borderRadius: BorderRadius.circular(9),
                onTap: () => onSelect(index),
                onDoubleTap: () => onOpen(index),
                child: Container(
                  padding: EdgeInsets.all(compact ? 7 : 9),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(9),
                    border: Border.all(
                      color: current
                          ? a7.brand
                          : selected
                              ? a7.brand
                              : a7.line,
                      width: current ? 1.4 : 1,
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      ClipRRect(
                        borderRadius: BorderRadius.circular(6),
                        child: SizedBox(
                          height: compact ? 70 : 96,
                          width: double.infinity,
                          child: A7FileThumbnail(
                            file: file,
                            service: service,
                            cacheExtent: compact ? 320 : 480,
                            fallbackSize: compact ? 28 : 36,
                          ),
                        ),
                      ),
                      SizedBox(height: compact ? 6 : 8),
                      Text(
                        file.ext.isEmpty ? file.name : file.fullName,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: compact ? 11 : 11.5,
                          fontWeight: FontWeight.w600,
                          color: a7.t1,
                          fontFamily: 'Inter',
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        [
                          if (file.size.isNotEmpty) file.size,
                          if (file.date.isNotEmpty) file.date,
                        ].join(' · '),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: compact ? 9.5 : 10,
                          color: a7.t3,
                          fontFamily: 'Inter',
                        ),
                      ),
                      const SizedBox(height: 3),
                      Row(
                        children: [
                          Icon(sourceIcon, size: 11, color: sourceColor),
                          const SizedBox(width: 4),
                          Expanded(
                            child: Text(
                              file.sourceLabel.isEmpty
                                  ? '本地磁盘'
                                  : file.sourceLabel,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: compact ? 9.5 : 10,
                                color: sourceColor,
                                fontFamily: 'Inter',
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _spatialHero(
    BuildContext context,
    ArchiveFile file,
    int index,
    bool compact,
    FileThumbnailService service,
    ValueChanged<int> onOpen,
    ValueChanged<int> onStep,
    void Function(int, Offset) onContextMenu,
  ) {
    final a7 = context.a7;
    final st = context.watch<AppState>();
    final favorite = st.isFavorite(file.fullPath);
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: a7.panel,
        borderRadius: BorderRadius.circular(11),
        border: Border.all(color: a7.line2),
        boxShadow: a7.shadow1,
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final wide = constraints.maxWidth >= 620;
          final preview = ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: SizedBox(
              width: wide ? (compact ? 190 : 250) : double.infinity,
              height: compact ? 138 : 176,
              child: A7FileThumbnail(
                file: file,
                service: service,
                cacheExtent: 960,
                fallbackSize: 46,
                fit: BoxFit.contain,
              ),
            ),
          );
          final details = Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      file.ext.isEmpty ? file.name : file.fullName,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: compact ? 15 : 17,
                        fontWeight: FontWeight.w700,
                        color: a7.t1,
                        fontFamily: 'Inter',
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: '上一个',
                    visualDensity: VisualDensity.compact,
                    onPressed: () => onStep(-1),
                    icon: const Icon(Icons.chevron_left, size: 18),
                  ),
                  IconButton(
                    tooltip: '下一个',
                    visualDensity: VisualDensity.compact,
                    onPressed: () => onStep(1),
                    icon: const Icon(Icons.chevron_right, size: 18),
                  ),
                ],
              ),
              const SizedBox(height: 3),
              Text(
                '${file.type} · ${file.size}'
                '${file.date.isEmpty ? '' : ' · ${file.date}'}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11, color: a7.t3),
              ),
              const SizedBox(height: 4),
              Text(
                file.sourceLabel.isEmpty ? '本地磁盘' : file.sourceLabel,
                style: TextStyle(fontSize: 11, color: a7.brand2),
              ),
              if (file.fullPath.isNotEmpty) ...[
                const SizedBox(height: 3),
                Text(
                  file.fullPath,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 10, color: a7.t4),
                ),
              ],
              const SizedBox(height: 9),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  FilledButton.tonalIcon(
                    onPressed: () => onOpen(index),
                    icon: const Icon(Icons.open_in_new, size: 15),
                    label: Text(file.kind == 'directory' ? '打开文件夹' : '打开预览'),
                  ),
                  OutlinedButton.icon(
                    onPressed: file.fullPath.isEmpty
                        ? null
                        : () => st.revealFileInBrowser(file.fullPath),
                    icon: const Icon(Icons.folder_open_outlined, size: 15),
                    label: const Text('在文件夹中显示'),
                  ),
                  IconButton.filledTonal(
                    tooltip: favorite ? '取消收藏' : '收藏',
                    onPressed: file.fullPath.isEmpty
                        ? null
                        : () => st.toggleFavorite(file.fullPath),
                    icon: Icon(favorite ? Icons.star : Icons.star_outline,
                        size: 17),
                  ),
                  Builder(
                    builder: (buttonContext) => IconButton(
                      tooltip: '更多操作',
                      onPressed: () {
                        final box =
                            buttonContext.findRenderObject() as RenderBox;
                        onContextMenu(
                          index,
                          box.localToGlobal(Offset.zero),
                        );
                      },
                      icon: const Icon(Icons.more_horiz, size: 18),
                    ),
                  ),
                ],
              ),
            ],
          );
          if (!wide) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                preview,
                const SizedBox(height: 10),
                details,
              ],
            );
          }
          return Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              preview,
              const SizedBox(width: 14),
              Expanded(child: details),
            ],
          );
        },
      ),
    );
  }

  IconData _spatialLaneIcon(String lane) => switch (lane) {
        '文件夹' => Icons.folder_outlined,
        '媒体' => Icons.perm_media_outlined,
        '文档' => Icons.description_outlined,
        '归档' => Icons.inventory_2_outlined,
        _ => Icons.category_outlined,
      };

  /// 处理拖入的文件：打开「新建压缩包」向导并预填路径。
  void _handleDrop(List<String> paths) {
    if (paths.isEmpty) return;
    final st = context.read<AppState>();

    // 单个归档 → 直接打开；否则 → 打包
    if (paths.length == 1) {
      final p = paths.first;
      if (RegExp(r'\.(7z|zip|rar|tar|gz|bz2|xz|zst|iso|cab)$',
              caseSensitive: false)
          .hasMatch(p)) {
        st.openArchiveAt(p);
        return;
      }
    }

    // 记入最近文件并打开向导
    for (final p in paths) {
      st.pushRecentFile(p);
    }
    st.openWizard('新建压缩包', initialPaths: paths);
    st.showToast('已加入打包队列：${paths.length} 个文件');
  }

  /// 打开一个归档文件：选中后跳到检查器的预览页签（免解压查看内部内容）。
  Future<void> _openArchive(BuildContext context) async {
    // 统一使用应用内选择器，避免弹出独立顶层窗口
    final picked = await A7FilePickerDialog.show(
      context,
      title: '打开归档',
      extensions: const [
        'zip',
        '7z',
        'rar',
        'tar',
        'gz',
        'bz2',
        'xz',
        'zst',
        'iso',
        'cab',
        'lzh',
        'arj',
        'cpio',
        'rpm',
        'deb',
        'wim',
        'z',
        'lzma',
      ],
    );

    if (picked.isEmpty) return;
    final p = picked.first;
    if (p.path.isEmpty) return;
    // await 之后可能已切页；检查传入的 context 是否仍挂载。
    if (!context.mounted) return;

    // 把选中的归档加入文件列表并选中
    final st2 = context.read<AppState>();
    final idx = st2.indexOfPath(p.path);
    if (idx >= 0) {
      st2.selectFileAt(idx);
    } else {
      final dot = p.name.lastIndexOf('.');
      final ext = dot > 0 ? p.name.substring(dot + 1) : '';
      final base = dot > 0 ? p.name.substring(0, dot) : p.name;
      st2.addFile(ArchiveFile(
        name: base,
        ext: ext,
        size: p.size > 0 ? AppStateBytes.format(p.size) : '—',
        packed: '—',
        ratio: 0,
        type: ext.toUpperCase(),
        date: '',
        crc: '—',
        kind: 'archive',
        path: p.directory,
        color: const Color(0xFF5B6CFF),
        sizeBytes: p.size > 0 ? p.size : 0,
        fullPath: p.path,
      ));
      st2.selectFileAt(st2.files.length - 1);
    }
    st2.showToast('已打开 ${p.name}');
  }

  Widget _toolbar(BuildContext context) {
    final a7 = context.a7;
    final st = context.watch<AppState>();

    Widget divider() => Container(
          width: 1,
          height: 18,
          margin: const EdgeInsets.symmetric(horizontal: 5),
          color: a7.line2,
        );

    final controls = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        _toolGroup(context, '文件操作', [
          if (!st.isAggregateView || _secondaryActive) ...[
            A7ToolButton(
              label: '解压缩',
              icon: A7Icons.upload,
              onTap: () => st.openWizard('解压缩包'),
            ),
            const SizedBox(width: 4),
          ],
          A7ToolButton(
            label: '打开',
            icon: A7Icons.folderopen,
            onTap: () => _openArchive(context),
          ),
          if (!st.isAggregateView || _secondaryActive) ...[
            const SizedBox(width: 4),
            A7ToolButton(
              label: '上一级',
              icon: A7Icons.up,
              enabled: _secondaryActive
                  ? p.dirname(st.secondaryBrowse.currentDir) !=
                      st.secondaryBrowse.currentDir
                  : st.canNavigateUp,
              onTap: () => _goUp(context),
            ),
            const SizedBox(width: 4),
            A7IconButton(
              icon: A7Icons.plus,
              size: 28,
              tooltip: '新建文件夹',
              onTap: () => _createFolder(context),
            ),
          ],
          A7IconButton(
            icon: A7Icons.more,
            size: 28,
            tooltip: '文件操作',
            onTap: () => _showFileActions(context),
          ),
        ]),
        divider(),
        A7IconButton(
          icon: A7Icons.left,
          size: 28,
          color: _undo.canUndo ? a7.t2 : a7.t4,
          tooltip: '撤销',
          onTap: _undo.canUndo ? _undoLast : null,
        ),
        A7IconButton(
          icon: A7Icons.right,
          size: 28,
          color: _undo.canRedo ? a7.t2 : a7.t4,
          tooltip: '重做',
          onTap: _undo.canRedo ? _redoLast : null,
        ),
        A7IconButton(
          icon: A7Icons.star,
          size: 28,
          color: _favoritesOnly ? a7.brand : a7.t2,
          tooltip: _favoritesOnly ? '取消收藏筛选' : '只看收藏',
          onTap: () {
            _clearSelectionForFilter();
            setState(() => _favoritesOnly = !_favoritesOnly);
          },
        ),
        divider(),
        A7IconButton(
          icon: A7Icons.refresh,
          size: 28,
          tooltip: '刷新',
          onTap: () {
            if (_secondaryActive) {
              st.secondaryBrowse.scan(st.secondaryBrowse.currentDir);
            } else if (st.isAggregateView) {
              st.refreshCurrentBrowse();
            } else {
              _scanRealDirectory();
            }
            st.refreshMountLocations();
            setState(() {});
          },
        ),
        A7IconButton(
          icon: A7Icons.sort,
          size: 28,
          tooltip: '排序',
          onTap: () => _showSortSheet(context),
        ),
        A7IconButton(
          icon: _dualPane ? A7Icons.gridv : A7Icons.list,
          size: 28,
          color: _dualPane ? a7.brand : a7.t2,
          tooltip: _dualPane ? '关闭双栏' : '开启双栏',
          onTap: () {
            if (!_dualPane && MediaQuery.of(context).size.width < 1000) {
              st.showToast('双栏浏览需要至少 1000px 宽度');
              return;
            }
            setState(() => _dualPane = !_dualPane);
            if (_dualPane && st.secondaryBrowse.files.isEmpty) {
              st.secondaryBrowse.scan(st.secondaryBrowse.currentDir);
            }
          },
        ),
        PopupMenuButton<String>(
          tooltip: '切换文件视图',
          color: a7.panel,
          onSelected: (value) {
            setState(() => _spatialMode = value == 'space');
            if (value != 'space' && (value == 'grid') != st.gridMode) {
              st.toggleGridMode();
            }
          },
          itemBuilder: (ctx) => [
            const PopupMenuItem(
              value: 'list',
              child: Row(children: [
                Icon(Icons.view_list_outlined, size: 15),
                SizedBox(width: 8),
                Text('列表（默认）'),
              ]),
            ),
            const PopupMenuItem(
              value: 'grid',
              child: Row(children: [
                Icon(Icons.grid_view_outlined, size: 15),
                SizedBox(width: 8),
                Text('网格'),
              ]),
            ),
            const PopupMenuItem(
              value: 'space',
              child: Row(children: [
                Icon(Icons.hub_outlined, size: 15),
                SizedBox(width: 8),
                Text('空间视图（实验）'),
              ]),
            ),
          ],
          child: A7ToolButton(
            label: '视图',
            icon: _spatialMode ? A7Icons.gridv : A7Icons.list,
            active: _spatialMode,
          ),
        ),
        PopupMenuButton<int>(
          tooltip: '显示/隐藏列',
          color: a7.panel,
          onSelected: (value) {
            if (value == 1) st.setShowCrcColumn(!st.showCrcColumn);
            if (value == 2) st.setShowRatioColumn(!st.showRatioColumn);
          },
          itemBuilder: (ctx) => [
            PopupMenuItem<int>(
              value: 1,
              child: Row(
                children: [
                  Icon(
                    st.showCrcColumn
                        ? Icons.check_box
                        : Icons.check_box_outline_blank,
                    size: 15,
                    color: a7.brand,
                  ),
                  const SizedBox(width: 8),
                  const Text('CRC32 列'),
                ],
              ),
            ),
            PopupMenuItem<int>(
              value: 2,
              child: Row(
                children: [
                  Icon(
                    st.showRatioColumn
                        ? Icons.check_box
                        : Icons.check_box_outline_blank,
                    size: 15,
                    color: a7.brand,
                  ),
                  const SizedBox(width: 8),
                  const Text('体积变化列'),
                ],
              ),
            ),
          ],
          child: const Padding(
            padding: EdgeInsets.symmetric(horizontal: 2),
            child: A7IconButton(
              icon: A7Icons.list,
              size: 28,
              tooltip: '显示/隐藏列',
            ),
          ),
        ),
      ],
    );

    final searchField = Container(
      height: 30,
      padding: const EdgeInsets.only(left: 9, right: 4),
      decoration: BoxDecoration(
        color: a7.panel,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: a7.line),
      ),
      child: Row(
        children: [
          A7Icon(A7Icons.search, size: 12, color: a7.t4),
          const SizedBox(width: 7),
          Expanded(
            child: TextField(
              controller: _search,
              style:
                  TextStyle(fontSize: 11.5, color: a7.t1, fontFamily: 'Inter'),
              cursorColor: a7.brand,
              decoration: InputDecoration(
                isDense: true,
                border: InputBorder.none,
                contentPadding: EdgeInsets.zero,
                hintText: '搜索文件，或输入 > 命令',
                hintStyle: TextStyle(
                    fontSize: 11.5, color: a7.t4, fontFamily: 'Inter'),
              ),
            ),
          ),
          if (_smartScanning)
            const Padding(
              padding: EdgeInsets.all(6),
              child: SizedBox(
                width: 12,
                height: 12,
                child: CircularProgressIndicator(strokeWidth: 1.5),
              ),
            )
          else if (_smartFilter != FileSmartFilter.all)
            Padding(
              padding: const EdgeInsets.only(right: 4),
              child: Text(
                fileSmartFilterLabel(_smartFilter),
                style: TextStyle(
                    fontSize: 10, color: a7.brand, fontFamily: 'Inter'),
              ),
            ),
          PopupMenuButton<FileSmartFilter>(
            tooltip: '智能筛选命令',
            color: a7.panel,
            onSelected: _setSmartFilter,
            itemBuilder: (ctx) => [
              for (final filter in FileSmartFilter.values)
                PopupMenuItem(
                  value: filter,
                  child: Text(fileSmartFilterLabel(filter)),
                ),
            ],
            child: Padding(
              padding: const EdgeInsets.all(6),
              child: A7Icon(A7Icons.command, size: 13, color: a7.t3),
            ),
          ),
          if (_query.isNotEmpty || _smartFilter != FileSmartFilter.all)
            InkWell(
              borderRadius: BorderRadius.circular(5),
              onTap: () {
                _search.clear();
                setState(() {
                  _smartGeneration++;
                  _smartScanning = false;
                  _smartFilter = FileSmartFilter.all;
                });
              },
              child: const Padding(
                padding: EdgeInsets.all(5),
                child: Icon(Icons.close, size: 12),
              ),
            ),
        ],
      ),
    );

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
      child: LayoutBuilder(
        builder: (context, constraints) {
          if (constraints.maxWidth < 820) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: controls,
                ),
                const SizedBox(height: 6),
                searchField,
              ],
            );
          }
          return Row(
            children: [
              Expanded(
                  child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal, child: controls)),
              const SizedBox(width: 12),
              SizedBox(width: 260, child: searchField),
            ],
          );
        },
      ),
    );
  }

  /// 工具栏分组容器：用轻边框把相关动作收拢，降低按钮墙感。
  Widget _toolGroup(
      BuildContext context, String tooltip, List<Widget> children) {
    final a7 = context.a7;
    return Tooltip(
      message: tooltip,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(9),
          border: Border.all(color: a7.line2),
          color: a7.panel2,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: children,
        ),
      ),
    );
  }

  String _activeDirectory(AppState st) =>
      _secondaryActive ? st.secondaryBrowse.currentDir : st.currentDir;

  bool get _activeIsAggregate => !_secondaryActive;

  Future<void> _goUp(BuildContext context) async {
    final st = context.read<AppState>();
    if (_secondaryActive) {
      final current = st.secondaryBrowse.currentDir;
      final parent = p.dirname(current);
      if (parent == current) {
        st.showToast('已经到达根目录');
        return;
      }
      await st.secondaryBrowse.scan(parent);
      return;
    }
    final moved = await st.navigateToParentDirectory();
    if (!moved) {
      st.showToast('已经到达根目录');
    }
  }

  Widget _locationSidebar(BuildContext context, {required bool horizontal}) {
    final a7 = context.a7;
    final st = context.watch<AppState>();
    final current = st.currentDir.replaceAll('\\', '/');

    bool isActive(String path) {
      final normalized = path.replaceAll('\\', '/');
      if (normalized == '/') return current == '/';
      return current == normalized || current.startsWith('$normalized/');
    }

    Widget item(
      String name,
      IconData icon, {
      String? path,
      VoidCallback? onTap,
      bool? selected,
      Widget? trailing,
    }) {
      final active = selected ?? (path != null && isActive(path));
      final target = path;
      final handle = onTap ??
          (target == null
              ? null
              : () {
                  _search.clear();
                  st.scanRealDirectory(target);
                });
      return Material(
        color: active ? a7.soft : Colors.transparent,
        borderRadius: BorderRadius.circular(7),
        child: InkWell(
          borderRadius: BorderRadius.circular(7),
          onTap: handle == null
              ? null
              : () {
                  _secondaryActive = false;
                  handle();
                },
          child: Container(
            constraints: const BoxConstraints(minHeight: 36),
            padding: EdgeInsets.symmetric(
                horizontal: horizontal ? 10 : 9, vertical: 8),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(icon, size: 15, color: active ? a7.brand : a7.t3),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                      color: active ? a7.t1 : a7.t2,
                      fontFamily: 'Inter',
                    ),
                  ),
                ),
                if (trailing != null) ...[
                  const SizedBox(width: 6),
                  trailing,
                ],
              ],
            ),
          ),
        ),
      );
    }

    Widget section(String label) => Padding(
          padding: EdgeInsets.fromLTRB(
              horizontal ? 4 : 9, horizontal ? 0 : 14, 8, 5),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 10.5,
              fontWeight: FontWeight.w600,
              color: a7.t4,
              fontFamily: 'Inter',
            ),
          ),
        );

    final home = item('主文件夹', Icons.home_outlined,
        path: AppState.defaultBrowseDirectory);
    final recent = item('最近', Icons.history_outlined,
        selected: st.fileSpaceScope == FileSpaceScope.recent,
        onTap: () => st.scanFileSpace(FileSpaceScope.recent));
    final favorites = item('收藏', Icons.star_outline,
        selected: st.fileSpaceScope == FileSpaceScope.favorites,
        onTap: () => st.scanFileSpace(FileSpaceScope.favorites));
    final local = item('本地磁盘', Icons.storage_outlined, path: st.localRoot);
    final mounts = [
      for (final mount in st.mountLocations)
        item(mount.name, Icons.drive_folder_upload_outlined,
            path: mount.fullPath),
    ];
    final sync = [
      for (final folder in st.syncCenter.folders)
        item(folder.name, Icons.cloud_outlined, path: folder.localPath),
    ];
    final manageSync = item('管理同步', Icons.settings_outlined,
        onTap: () => st.navigate(ViewKey.sync));
    final userDirsToggle = item(
      '用户目录',
      Icons.folder_special_outlined,
      selected: _userDirsExpanded,
      onTap: () => setState(() => _userDirsExpanded = !_userDirsExpanded),
      trailing: Icon(
        _userDirsExpanded ? Icons.expand_less : Icons.expand_more,
        size: 14,
        color: a7.t3,
      ),
    );
    final userDirs = [
      if (_userDirsExpanded)
        for (final entry in st.userDirectories.entries)
          item(entry.key, Icons.folder_outlined, path: entry.value, onTap: () {
            if (Directory(entry.value).existsSync()) {
              _search.clear();
              st.scanRealDirectory(entry.value);
            } else {
              st.showToast('目录不存在：${entry.value}');
            }
          }),
    ];
    final trash = item('回收站', Icons.delete_outline, onTap: () {
      showDialog<void>(
        context: context,
        builder: (_) => const A7TrashDialog(),
      );
    });

    return Container(
      padding: const EdgeInsets.all(6),
      decoration: BoxDecoration(
        color: a7.panel2,
        borderRadius: BorderRadius.circular(9),
        border: Border.all(color: a7.line2),
      ),
      child: SingleChildScrollView(
        scrollDirection: horizontal ? Axis.horizontal : Axis.vertical,
        child: horizontal
            ? Row(
                children: [
                  home,
                  const SizedBox(width: 4),
                  recent,
                  const SizedBox(width: 4),
                  favorites,
                  const SizedBox(width: 4),
                  manageSync,
                  for (final folder in sync) ...[
                    const SizedBox(width: 4),
                    folder
                  ],
                  const SizedBox(width: 4),
                  local,
                  for (final mount in mounts) ...[
                    const SizedBox(width: 4),
                    mount
                  ],
                  const SizedBox(width: 4),
                  userDirsToggle,
                  for (final dir in userDirs) ...[
                    const SizedBox(width: 4),
                    dir
                  ],
                  const SizedBox(width: 4),
                  trash,
                ],
              )
            : Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  section('常用位置'),
                  home,
                  recent,
                  favorites,
                  section('远程同步'),
                  manageSync,
                  ...sync,
                  section('设备'),
                  local,
                  ...mounts,
                  userDirsToggle,
                  ...userDirs,
                  section('回收站'),
                  trash,
                ],
              ),
      ),
    );
  }

  List<ArchiveFile> _targets(AppState st) {
    if (_secondaryActive) {
      final paths = st.secondaryBrowse.selectedPaths;
      final selected = [
        for (final file in st.secondaryBrowse.files)
          if (paths.contains(file.fullPath)) file,
      ];
      if (selected.isNotEmpty) return selected;
      final focused = st.secondaryBrowse.focusedFile;
      return focused == null ? const [] : [focused];
    }
    if (st.selectedCount > 0) {
      return [
        for (final i in st.selected)
          if (i >= 0 && i < st.files.length) st.files[i],
      ];
    }
    final focusedIndex = st.focusedFile;
    if (focusedIndex == null ||
        focusedIndex < 0 ||
        focusedIndex >= st.files.length) {
      return const [];
    }
    return [st.files[focusedIndex]];
  }

  List<String> _selectedPaths(AppState st) => _targets(st)
      .map((item) => item.fullPath)
      .where((path) => path.isNotEmpty)
      .toList();

  void _cutSelection() {
    final st = context.read<AppState>();
    final paths = _selectedPaths(st);
    if (paths.isEmpty) return;
    setState(() {
      _clipboard = paths;
      _clipboardCut = true;
    });
    st.showToast('已剪切 ${paths.length} 项');
  }

  void _copySelection() {
    final st = context.read<AppState>();
    final paths = _selectedPaths(st);
    if (paths.isEmpty) return;
    setState(() {
      _clipboard = paths;
      _clipboardCut = false;
    });
    st.showToast('已复制 ${paths.length} 项');
  }

  Future<void> _paste() async {
    if (_clipboard.isEmpty) return;
    final st = context.read<AppState>();
    if (_activeIsAggregate && st.isAggregateView) {
      st.showToast('请先打开一个具体目录，再粘贴文件');
      return;
    }
    final destination = _activeDirectory(st);
    final ok = await _transferPaths(
      context,
      _clipboard,
      destination,
      move: _clipboardCut,
    );
    if (ok && _clipboardCut && mounted) {
      setState(() {
        _clipboard = const [];
        _clipboardCut = false;
      });
    }
  }

  Future<void> _undoLast() async {
    final st = context.read<AppState>();
    final label = _undo.undoLabel;
    if (label == null) return;
    try {
      await _undo.undo();
      await _refreshAfterTransfer();
      st.showToast('已撤销：$label');
    } catch (e) {
      st.showToast('撤销失败：$e');
    }
  }

  Future<void> _redoLast() async {
    final st = context.read<AppState>();
    final label = _undo.redoLabel;
    if (label == null) return;
    try {
      await _undo.redo();
      await _refreshAfterTransfer();
      st.showToast('已重做：$label');
    } catch (e) {
      st.showToast('重做失败：$e');
    }
  }

  Future<void> _batchRename(BuildContext context) async {
    final st = context.read<AppState>();
    final paths = _selectedPaths(st);
    if (paths.length < 2) {
      st.showToast('批量重命名至少需要选择两项');
      return;
    }
    final config = await showDialog<BatchRenameConfig>(
      context: context,
      builder: (_) => BatchRenameDialog(paths: paths),
    );
    if (config == null) return;
    final targets = [
      for (var i = 0; i < paths.length; i++)
        '${File(paths[i]).parent.path}/${config.targetFor(paths[i], i)}',
    ];
    final snapshot = await FileSnapshotSet.capture(paths);
    try {
      await FileOperations.batchRenameWithConfig(paths, config);
      await st.refreshCurrentBrowse();
      await _undo.recordSnapshots(
        label: '批量重命名 ${paths.length} 项',
        before: snapshot,
        affectedPaths: [...paths, ...targets],
      );
      st.showToast('批量重命名完成');
    } catch (e) {
      await snapshot.dispose();
      st.showToast('批量重命名失败：$e');
    }
  }

  Future<void> _compareSelection(BuildContext context) async {
    final st = context.read<AppState>();
    final paths = _selectedPaths(st);
    if (paths.length != 2) {
      st.showToast('请选择两个文件或两个目录进行比较');
      return;
    }
    await showDialog<void>(
      context: context,
      builder: (_) => FileCompareDialog(left: paths[0], right: paths[1]),
    );
  }

  void _toggleFavorites() {
    final st = context.read<AppState>();
    final paths = _selectedPaths(st);
    if (paths.isEmpty) return;
    for (final path in paths) {
      st.toggleFavorite(path);
    }
    st.showToast('已更新 ${paths.length} 项收藏');
  }

  Future<void> _editTags(BuildContext context) async {
    final st = context.read<AppState>();
    final paths = _selectedPaths(st);
    if (paths.isEmpty) return;
    final controller = TextEditingController(
      text: st.tagsFor(paths.first).join(', '),
    );
    final value = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(paths.length == 1 ? '编辑标签' : '批量设置标签'),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(
            labelText: '标签，用逗号分隔',
            hintText: '重要, 项目A, 待备份',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, controller.text),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (value == null) return;
    final tags = value.split(RegExp(r'[,，]'));
    for (final path in paths) {
      st.setTags(path, tags);
    }
    st.showToast('标签已保存');
  }

  Future<void> _editPermissions(BuildContext context) async {
    final st = context.read<AppState>();
    final paths = _selectedPaths(st);
    if (paths.isEmpty) return;
    final saved = await showDialog<bool>(
      context: context,
      builder: (_) => FilePermissionsDialog(paths: paths),
    );
    if (saved == true) {
      st.showToast('权限与元数据已更新');
      await st.refreshCurrentBrowse();
    }
  }

  Future<void> _showFavoritesManager(BuildContext context) async {
    final st = context.read<AppState>();
    final favorites = st.favoritePaths.toList()..sort();
    final remove = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('收藏夹 · ${favorites.length} 项'),
        content: SizedBox(
          width: 680,
          height: 420,
          child: favorites.isEmpty
              ? const Center(child: Text('暂无收藏文件'))
              : ListView.builder(
                  itemCount: favorites.length,
                  itemBuilder: (_, index) {
                    final path = favorites[index];
                    return ListTile(
                      leading: const Icon(Icons.star, color: Colors.amber),
                      title: Text(path.split('/').last),
                      subtitle: Text(path),
                      trailing: IconButton(
                        tooltip: '取消收藏',
                        onPressed: () => Navigator.pop(ctx, path),
                        icon: const Icon(Icons.star_outline),
                      ),
                    );
                  },
                ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
    if (remove != null) {
      if (!context.mounted) return;
      st.toggleFavorite(remove);
      await _showFavoritesManager(context);
    }
  }

  Future<void> _showTagManager(BuildContext context) async {
    final st = context.read<AppState>();
    final tags = st.allTags.toList()..sort();
    const colors = [
      0xFF7C83FD,
      0xFF22D3EE,
      0xFF34D399,
      0xFFFBBF24,
      0xFFFB7185,
      0xFFA78BFA,
    ];
    final selected = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('全局标签'),
        content: SizedBox(
          width: 600,
          height: 420,
          child: tags.isEmpty
              ? const Center(child: Text('暂无标签'))
              : ListView.builder(
                  itemCount: tags.length,
                  itemBuilder: (_, index) {
                    final tag = tags[index];
                    return ListTile(
                      title: Text(tag),
                      trailing: Wrap(
                        children: [
                          for (final color in colors)
                            IconButton(
                              tooltip: '设置颜色',
                              onPressed: () {
                                st.setTagColor(tag, color);
                                Navigator.pop(ctx, tag);
                              },
                              icon: Icon(
                                Icons.circle,
                                size: 15,
                                color: Color(color),
                              ),
                            ),
                        ],
                      ),
                    );
                  },
                ),
        ),
        actions: [
          TextButton(
            onPressed: () async {
              final controller = TextEditingController();
              final tag = await showDialog<String>(
                context: ctx,
                builder: (dialogCtx) => AlertDialog(
                  title: const Text('新建标签'),
                  content: TextField(
                    controller: controller,
                    autofocus: true,
                    decoration: const InputDecoration(labelText: '标签名称'),
                  ),
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.pop(dialogCtx),
                      child: const Text('取消'),
                    ),
                    FilledButton(
                      onPressed: () =>
                          Navigator.pop(dialogCtx, controller.text.trim()),
                      child: const Text('创建'),
                    ),
                  ],
                ),
              );
              controller.dispose();
              if (tag != null && tag.isNotEmpty) {
                st.createTag(tag, colors.first);
                if (ctx.mounted) Navigator.pop(ctx);
              }
            },
            child: const Text('新建标签'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
    if (selected != null) {
      if (!context.mounted) return;
      await _showTagManager(context);
    }
  }

  Future<void> _showSavedSearches(BuildContext context) async {
    final st = context.read<AppState>();
    final selected = await showDialog<SavedFileSearch>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('保存的文件搜索'),
        content: SizedBox(
          width: 620,
          height: 420,
          child: st.savedFileSearches.isEmpty
              ? const Center(child: Text('暂无保存搜索'))
              : ListView.builder(
                  itemCount: st.savedFileSearches.length,
                  itemBuilder: (_, index) {
                    final search = st.savedFileSearches[index];
                    return ListTile(
                      leading: const Icon(Icons.search),
                      title: Text(search.name),
                      subtitle: Text(
                        '${search.query}${search.favoritesOnly ? ' · 仅收藏' : ''}',
                      ),
                      trailing: IconButton(
                        tooltip: '删除',
                        onPressed: () {
                          st.removeFileSearch(search.name);
                          Navigator.pop(ctx);
                        },
                        icon: const Icon(Icons.delete_outline),
                      ),
                      onTap: () => Navigator.pop(ctx, search),
                    );
                  },
                ),
        ),
        actions: [
          TextButton(
            onPressed: () async {
              final controller = TextEditingController(
                text: _query.isEmpty
                    ? '搜索 ${DateTime.now().month}/${DateTime.now().day}'
                    : _query,
              );
              final name = await showDialog<String>(
                context: ctx,
                builder: (dialogCtx) => AlertDialog(
                  title: const Text('保存当前搜索'),
                  content: TextField(
                    controller: controller,
                    autofocus: true,
                    decoration: const InputDecoration(labelText: '名称'),
                  ),
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.pop(dialogCtx),
                      child: const Text('取消'),
                    ),
                    FilledButton(
                      onPressed: () =>
                          Navigator.pop(dialogCtx, controller.text.trim()),
                      child: const Text('保存'),
                    ),
                  ],
                ),
              );
              controller.dispose();
              if (name != null && name.isNotEmpty && ctx.mounted) {
                st.saveFileSearch(SavedFileSearch(
                  name: name,
                  query: _query,
                  favoritesOnly: _favoritesOnly,
                ));
                Navigator.pop(ctx);
              }
            },
            child: const Text('保存当前搜索'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
    if (selected != null) {
      _clearSelectionForFilter();
      _search.text = selected.query;
      setState(() => _favoritesOnly = selected.favoritesOnly);
    }
  }

  Future<void> _createFolder(BuildContext context) async {
    final st = context.read<AppState>();
    if (_activeIsAggregate && st.isAggregateView) {
      st.showToast('请先打开一个具体目录，再新建文件夹');
      return;
    }
    final name = await _promptText(
      context,
      title: '新建文件夹',
      label: '文件夹名称',
    );
    if (name == null || name.isEmpty) return;
    final directory = _activeDirectory(st);
    final target = '${directory.replaceFirst(RegExp(r'/+$'), '')}/$name';
    final snapshot = await FileSnapshotSet.capture([target]);
    try {
      await FileOperations.createDirectory(directory, name);
      await _refreshAfterTransfer();
      await _undo.recordSnapshots(
        label: '新建文件夹 $name',
        before: snapshot,
        affectedPaths: [target],
      );
    } catch (e) {
      await snapshot.dispose();
      st.showToast('新建文件夹失败：$e');
    }
  }

  Future<void> _rename(BuildContext context) async {
    final st = context.read<AppState>();
    final targets = _targets(st);
    if (targets.length != 1) {
      st.showToast('重命名需要选择一个项目');
      return;
    }
    final source = targets.single;
    final originalName = File(source.fullPath).uri.pathSegments.last;
    final name = await _promptText(
      context,
      title: '重命名',
      label: '新名称',
      initial: originalName,
    );
    if (name == null || name.isEmpty || name == originalName) return;
    final targetPath = '${File(source.fullPath).parent.path}/${name.trim()}';
    final snapshot = await FileSnapshotSet.capture([
      source.fullPath,
      targetPath,
    ]);
    try {
      await FileOperations.rename(source.fullPath, name);
      await st.refreshCurrentBrowse();
      await _undo.recordSnapshots(
        label: '重命名 ${source.fullName}',
        before: snapshot,
        affectedPaths: [source.fullPath, targetPath],
      );
    } catch (e) {
      await snapshot.dispose();
      st.showToast('重命名失败：$e');
    }
  }

  Future<void> _copyOrMove(
    BuildContext context, {
    required bool move,
  }) async {
    final st = context.read<AppState>();
    final targets = _targets(st);
    if (targets.isEmpty) return;
    final picked = await A7FilePickerDialog.show(
      context,
      title: move ? '移动到目录' : '复制到目录',
      mode: PickerMode.directory,
      initialDirectory: _activeDirectory(st),
    );
    if (picked.isEmpty || picked.first.path.isEmpty) return;
    if (!context.mounted) return;
    final destination = picked.first.path;
    await _transferPaths(
      context,
      targets.map((e) => e.fullPath).where((e) => e.isNotEmpty).toList(),
      destination,
      move: move,
    );
  }

  Future<bool> _transferPaths(
    BuildContext context,
    List<String> sources,
    String destination, {
    required bool move,
  }) async {
    final st = context.read<AppState>();
    if (sources.isEmpty) return false;
    final conflicts = await FileOperations.conflicts(sources, destination);
    var policy = FileConflictPolicy.fail;
    if (conflicts.isNotEmpty) {
      if (!context.mounted) return false;
      final action = await showDialog<String>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text('${conflicts.length} 个同名项目'),
          content: Text(
            '目标目录已有：${conflicts.take(6).join('、')}'
            '${conflicts.length > 6 ? '…' : ''}\n\n请选择处理方式。',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(ctx, 'skip'),
              child: const Text('跳过'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(ctx, 'keepBoth'),
              child: const Text('保留两者'),
            ),
            if (sources.any((source) {
              final sourceType =
                  FileSystemEntity.typeSync(source, followLinks: false);
              final target = FileOperations.destinationFor(source, destination);
              return sourceType == FileSystemEntityType.directory &&
                  FileSystemEntity.typeSync(target, followLinks: false) ==
                      FileSystemEntityType.directory;
            }))
              TextButton(
                onPressed: () => Navigator.pop(ctx, 'merge'),
                child: const Text('合并目录'),
              ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, 'overwrite'),
              child: const Text('覆盖'),
            ),
          ],
        ),
      );
      if (action == null) return false;
      policy = switch (action) {
        'skip' => FileConflictPolicy.skip,
        'keepBoth' => FileConflictPolicy.keepBoth,
        'merge' => FileConflictPolicy.merge,
        _ => FileConflictPolicy.overwrite,
      };
    }
    await _transferQueue.enqueue(
      sources,
      destination,
      move: move,
      conflictPolicy: policy,
    );
    if (mounted) {
      st.showToast('${move ? '移动' : '复制'}队列已处理 ${sources.length} 项');
    }
    return true;
  }

  Future<void> _delete(BuildContext context) async {
    final st = context.read<AppState>();
    final targets = _targets(st);
    if (targets.isEmpty) return;
    final action = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('删除 ${targets.length} 个项目'),
        content: const Text('建议先移到回收站。永久删除不能从回收站恢复，'
            '但可在持久撤销历史中恢复。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, 'permanent'),
            child: const Text('永久删除'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, 'trash'),
            child: const Text('移到回收站'),
          ),
        ],
      ),
    );
    if (action == null) return;
    try {
      if (action == 'permanent') {
        final snapshot = await FileSnapshotSet.capture(
          targets.map((item) => item.fullPath).toList(),
        );
        for (final item in targets) {
          await FileOperations.deletePermanently(item.fullPath);
        }
        await st.refreshCurrentBrowse();
        await _undo.recordSnapshots(
          label: '永久删除 ${targets.length} 项',
          before: snapshot,
          affectedPaths: targets.map((e) => e.fullPath).toList(),
        );
        st.showToast('已永久删除，可在持久撤销历史中恢复');
        return;
      }
      final beforeTrash = await FileSnapshotSet.capture(
        targets.map((item) => item.fullPath).toList(),
      );
      final trashed = <({String original, String trash})>[];
      for (final item in targets) {
        if (action == 'trash') {
          final trashPath = await FileOperations.moveToTrash(item.fullPath);
          if (trashPath != null) {
            trashed.add((original: item.fullPath, trash: trashPath));
          }
        } else {
          await FileOperations.deletePermanently(item.fullPath);
        }
      }
      await st.refreshCurrentBrowse();
      if (trashed.isNotEmpty) {
        await _undo.recordSnapshots(
          label: '移到回收站 ${trashed.length} 项',
          before: beforeTrash,
          affectedPaths: [
            ...targets.map((e) => e.fullPath),
            ...trashed.map((e) => e.trash),
          ],
        );
      } else {
        await beforeTrash.dispose();
      }
      st.showToast(action == 'trash' ? '已移到回收站' : '已永久删除');
    } catch (e) {
      st.showToast('删除失败：$e');
    }
  }

  Future<void> _editArchive(BuildContext context) async {
    final st = context.read<AppState>();
    final targets = _targets(st);
    if (targets.length != 1 || targets.single.kind != 'archive') {
      st.showToast('请选择一个归档进行内容编辑');
      return;
    }
    await showDialog<void>(
      context: context,
      builder: (_) => ArchiveEditorDialog(archive: targets.single),
    );
    await st.refreshCurrentBrowse();
  }

  Future<String?> _promptText(
    BuildContext context, {
    required String title,
    required String label,
    String initial = '',
  }) async {
    final controller = TextEditingController(text: initial);
    final result = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: InputDecoration(labelText: label),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, controller.text.trim()),
            child: const Text('确定'),
          ),
        ],
      ),
    );
    controller.dispose();
    return result;
  }

  Future<void> _showFileActions(BuildContext context) async {
    final action = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.content_cut),
              title: const Text('剪切'),
              onTap: () => Navigator.pop(ctx, 'cut'),
            ),
            ListTile(
              leading: const Icon(Icons.content_copy),
              title: const Text('复制'),
              onTap: () => Navigator.pop(ctx, 'clipboardCopy'),
            ),
            ListTile(
              leading: const Icon(Icons.content_paste),
              title: const Text('粘贴'),
              enabled: _clipboard.isNotEmpty,
              onTap: () => Navigator.pop(ctx, 'paste'),
            ),
            ListTile(
              leading: const Icon(Icons.drive_file_rename_outline),
              title: const Text('重命名'),
              onTap: () => Navigator.pop(ctx, 'rename'),
            ),
            ListTile(
              leading: const Icon(Icons.content_copy),
              title: const Text('复制到…'),
              onTap: () => Navigator.pop(ctx, 'copy'),
            ),
            ListTile(
              leading: const Icon(Icons.drive_file_move),
              title: const Text('移动到…'),
              onTap: () => Navigator.pop(ctx, 'move'),
            ),
            if (_targets(context.read<AppState>()).length > 1)
              ListTile(
                leading: const Icon(Icons.drive_file_rename_outline),
                title: const Text('批量重命名'),
                onTap: () => Navigator.pop(ctx, 'batchRename'),
              ),
            if (_targets(context.read<AppState>()).length == 2)
              ListTile(
                leading: const Icon(Icons.compare_arrows),
                title: const Text('比较两个项目'),
                onTap: () => Navigator.pop(ctx, 'compare'),
              ),
            ListTile(
              leading: const Icon(Icons.star_outline),
              title: const Text('收藏 / 取消收藏'),
              onTap: () => Navigator.pop(ctx, 'favorite'),
            ),
            ListTile(
              leading: const Icon(Icons.label_outline),
              title: const Text('编辑标签'),
              onTap: () => Navigator.pop(ctx, 'tags'),
            ),
            ListTile(
              leading: const Icon(Icons.admin_panel_settings_outlined),
              title: const Text('权限、ACL 与扩展属性'),
              onTap: () => Navigator.pop(ctx, 'permissions'),
            ),
            ListTile(
              leading: const Icon(Icons.star, color: Colors.amber),
              title: const Text('收藏夹管理'),
              onTap: () => Navigator.pop(ctx, 'favoritesManager'),
            ),
            ListTile(
              leading: const Icon(Icons.label),
              title: const Text('标签颜色管理'),
              onTap: () => Navigator.pop(ctx, 'tagManager'),
            ),
            ListTile(
              leading: const Icon(Icons.saved_search),
              title: const Text('保存搜索 / 搜索管理'),
              onTap: () => Navigator.pop(ctx, 'savedSearches'),
            ),
            ListTile(
              leading: const Icon(Icons.storage),
              title: const Text('挂载设备管理'),
              onTap: () => Navigator.pop(ctx, 'volumes'),
            ),
            ListTile(
              leading: const Icon(Icons.folder_special_outlined),
              title: const Text('归档挂载管理'),
              onTap: () => Navigator.pop(ctx, 'archiveMounts'),
            ),
            ListTile(
              leading: const Icon(Icons.inventory_2_outlined),
              title: const Text('编辑归档内容'),
              onTap: () => Navigator.pop(ctx, 'edit'),
            ),
            ListTile(
              leading: const Icon(Icons.delete_outline),
              title: const Text('删除'),
              onTap: () => Navigator.pop(ctx, 'delete'),
            ),
          ],
        ),
      ),
    );
    if (!context.mounted || action == null) return;
    switch (action) {
      case 'cut':
        _cutSelection();
      case 'clipboardCopy':
        _copySelection();
      case 'paste':
        await _paste();
      case 'rename':
        await _rename(context);
      case 'copy':
        await _copyOrMove(context, move: false);
      case 'move':
        await _copyOrMove(context, move: true);
      case 'batchRename':
        await _batchRename(context);
      case 'compare':
        await _compareSelection(context);
      case 'favorite':
        _toggleFavorites();
      case 'tags':
        await _editTags(context);
      case 'permissions':
        await _editPermissions(context);
      case 'favoritesManager':
        await _showFavoritesManager(context);
      case 'tagManager':
        await _showTagManager(context);
      case 'savedSearches':
        await _showSavedSearches(context);
      case 'volumes':
        await showDialog<void>(
          context: context,
          builder: (_) => VolumeManagerDialog(
            onOpenInApp: (path) async {
              final st = context.read<AppState>();
              await st.scanRealDirectory(path);
            },
          ),
        );
        if (!context.mounted) return;
        await context.read<AppState>().refreshMountLocations();
      case 'archiveMounts':
        await showDialog<void>(
          context: context,
          builder: (_) => const ArchiveMountsDialog(),
        );
        if (!context.mounted) return;
        await context.read<AppState>().refreshMountLocations();
      case 'edit':
        await _editArchive(context);
      case 'delete':
        await _delete(context);
    }
  }

  Future<void> _showContextMenu(
    BuildContext context,
    Offset position,
    int index,
  ) async {
    final action = await showMenu<String>(
      context: context,
      position: RelativeRect.fromLTRB(
        position.dx,
        position.dy,
        position.dx,
        position.dy,
      ),
      items: const [
        PopupMenuItem(value: 'cut', child: Text('剪切')),
        PopupMenuItem(value: 'clipboardCopy', child: Text('复制')),
        PopupMenuItem(value: 'paste', child: Text('粘贴')),
        PopupMenuItem(value: 'rename', child: Text('重命名')),
        PopupMenuItem(value: 'batchRename', child: Text('批量重命名')),
        PopupMenuItem(value: 'compare', child: Text('比较两个项目')),
        PopupMenuItem(value: 'copy', child: Text('复制到…')),
        PopupMenuItem(value: 'move', child: Text('移动到…')),
        PopupMenuItem(value: 'favorite', child: Text('收藏 / 取消收藏')),
        PopupMenuItem(value: 'tags', child: Text('编辑标签')),
        PopupMenuItem(value: 'permissions', child: Text('权限 / ACL / xattr')),
        PopupMenuItem(value: 'edit', child: Text('编辑归档内容')),
        PopupMenuItem(value: 'delete', child: Text('删除')),
      ],
    );
    if (!context.mounted || action == null) return;
    switch (action) {
      case 'cut':
        _cutSelection();
      case 'clipboardCopy':
        _copySelection();
      case 'paste':
        await _paste();
      case 'rename':
        await _rename(context);
      case 'batchRename':
        await _batchRename(context);
      case 'compare':
        await _compareSelection(context);
      case 'copy':
        await _copyOrMove(context, move: false);
      case 'move':
        await _copyOrMove(context, move: true);
      case 'favorite':
        _toggleFavorites();
      case 'tags':
        await _editTags(context);
      case 'permissions':
        await _editPermissions(context);
      case 'edit':
        await _editArchive(context);
      case 'delete':
        await _delete(context);
    }
  }

  Widget _transferDock(BuildContext context) {
    final a7 = context.a7;
    final st = context.watch<AppState>();
    final transfers = st.syncCenter.transfers;
    return ListenableBuilder(
      listenable: _transferQueue,
      builder: (context, _) {
        final jobs = _transferQueue.jobs;
        if (transfers.isEmpty && jobs.isEmpty) return const SizedBox.shrink();
        return Container(
          margin: const EdgeInsets.fromLTRB(12, 0, 12, 8),
          decoration: BoxDecoration(
            color: a7.panel2,
            borderRadius: BorderRadius.circular(9),
            border: Border.all(color: a7.line2),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (transfers.isNotEmpty)
                Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
                  child: Row(
                    children: [
                      Icon(
                        transfers.first.direction == SyncDirection.upload
                            ? Icons.cloud_upload_outlined
                            : Icons.cloud_download_outlined,
                        size: 15,
                        color: a7.brand,
                      ),
                      const SizedBox(width: 8),
                      Flexible(
                        child: Text(
                          '${transfers.first.direction == SyncDirection.upload ? '上传' : '下载'} ${transfers.first.fileName}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 11, color: a7.t2),
                        ),
                      ),
                      if (transfers.first.totalBytes > 0) ...[
                        const SizedBox(width: 10),
                        SizedBox(
                          width: 90,
                          child: LinearProgressIndicator(
                            value: transfers.first.progress,
                            minHeight: 4,
                            backgroundColor: a7.line2,
                            color: a7.brand,
                          ),
                        ),
                        const SizedBox(width: 7),
                        Text('${(transfers.first.progress * 100).round()}%',
                            style: TextStyle(fontSize: 10.5, color: a7.t3)),
                      ],
                      A7IconButton(
                        icon: A7Icons.x,
                        size: 24,
                        tooltip: '取消同步传输',
                        onTap: () => st.cancelSyncTransfer(transfers.first.id),
                      ),
                    ],
                  ),
                ),
              if (jobs.isNotEmpty) ...[
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 7, 12, 4),
                  child: Row(
                    children: [
                      Icon(Icons.swap_vert, size: 15, color: a7.brand),
                      const SizedBox(width: 8),
                      Text(
                          '传输队列 · ${_transferQueue.finished}/${_transferQueue.total}',
                          style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                              color: a7.t2)),
                      const SizedBox(width: 10),
                      Expanded(
                        child: LinearProgressIndicator(
                          value: _transferQueue.progress,
                          minHeight: 4,
                          backgroundColor: a7.line2,
                          color: a7.brand,
                        ),
                      ),
                      if (_transferQueue.canCancel)
                        TextButton(
                          onPressed: _transferQueue.cancelPending,
                          child: const Text('取消剩余'),
                        ),
                      if (!_transferQueue.running)
                        TextButton(
                          onPressed: _transferQueue.clearFinished,
                          child: const Text('清除'),
                        ),
                      if (_undo.canUndo)
                        TextButton(
                          onPressed: _undoLast,
                          child: const Text('撤销'),
                        ),
                    ],
                  ),
                ),
                for (final job in jobs.reversed.take(3))
                  Padding(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 12, vertical: 3),
                    child: Row(
                      children: [
                        Icon(
                          switch (job.status) {
                            TransferStatus.completed =>
                              Icons.check_circle_outline,
                            TransferStatus.failed => Icons.error_outline,
                            TransferStatus.cancelled => Icons.cancel_outlined,
                            TransferStatus.running => Icons.sync,
                            _ => Icons.schedule,
                          },
                          size: 14,
                          color: switch (job.status) {
                            TransferStatus.completed => a7.green,
                            TransferStatus.failed => a7.red,
                            TransferStatus.cancelled => a7.t4,
                            _ => a7.brand,
                          },
                        ),
                        const SizedBox(width: 7),
                        Expanded(
                          child: Text(
                            '${job.move ? '移动' : '复制'} ${p.basename(job.source)} → ${p.basename(job.destination)}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 10.5, color: a7.t2),
                          ),
                        ),
                        if (job.error != null || job.undoError != null)
                          Flexible(
                            child: Text(job.error ?? job.undoError!,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(fontSize: 10, color: a7.red)),
                          )
                        else
                          Text(transferStatusLabel(job.status),
                              style: TextStyle(fontSize: 10, color: a7.t3)),
                        if (job.status == TransferStatus.queued)
                          IconButton(
                            tooltip: '取消此项',
                            visualDensity: VisualDensity.compact,
                            onPressed: () => _transferQueue.cancelJob(job.id),
                            icon: const Icon(Icons.close, size: 14),
                          ),
                      ],
                    ),
                  ),
              ],
            ],
          ),
        );
      },
    );
  }

  Widget _statusBar(BuildContext context) {
    final a7 = context.a7;
    final st = context.watch<AppState>();

    return Container(
      height: 30,
      padding: const EdgeInsets.symmetric(horizontal: 16),
      decoration: BoxDecoration(
        color: a7.panel2,
        border: Border(top: BorderSide(color: a7.line)),
      ),
      child: Row(
        children: [
          Text.rich(
            TextSpan(
              children: [
                TextSpan(
                  text: '共 ',
                  style: TextStyle(
                      fontSize: 11, color: a7.t3, fontFamily: 'Inter'),
                ),
                TextSpan(
                  text: '${st.files.length}',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: a7.t2,
                    fontFamily: 'Inter',
                  ),
                ),
                TextSpan(
                  text: ' 项 · 已选 ',
                  style: TextStyle(
                      fontSize: 11, color: a7.t3, fontFamily: 'Inter'),
                ),
                TextSpan(
                  text: '${st.selectedCount}',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: a7.t2,
                    fontFamily: 'Inter',
                  ),
                ),
                TextSpan(
                  text: ' 项',
                  style: TextStyle(
                      fontSize: 11, color: a7.t3, fontFamily: 'Inter'),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// 按指定方式排序文件列表，返回新列表（不修改原列表）。
  List<ArchiveFile> _applySort(List<ArchiveFile> input, String by) {
    final list = List<ArchiveFile>.from(input);
    switch (by) {
      case '按名称':
        list.sort((a, b) =>
            a.fullName.toLowerCase().compareTo(b.fullName.toLowerCase()));
      case '按大小':
        list.sort((a, b) => b.sizeBytes.compareTo(a.sizeBytes));
      case '按修改日期':
        list.sort((a, b) => b.date.compareTo(a.date));
      case '按体积变化':
        list.sort((a, b) => b.ratio.compareTo(a.ratio));
    }
    return list;
  }

  void _showSortSheet(BuildContext context) {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: context.a7.panel,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final s in ['按名称', '按大小', '按修改日期', '按体积变化'])
              ListTile(
                dense: true,
                leading: s == _sortBy
                    ? Icon(Icons.check, size: 15, color: ctx.a7.brand)
                    : const SizedBox(width: 15),
                title: Text(s,
                    style: TextStyle(
                        fontSize: 13, color: ctx.a7.t1, fontFamily: 'Inter')),
                onTap: () {
                  setState(() => _sortBy = s);
                  final st = ctx.read<AppState>();
                  st.setFiles(_applySort(List<ArchiveFile>.from(st.files), s));
                  Navigator.pop(ctx);
                },
              ),
          ],
        ),
      ),
    );
  }
}
