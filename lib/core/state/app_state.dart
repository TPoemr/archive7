import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path/path.dart' as path_util;

import '../../core/integrity/integrity_service.dart';
import '../../core/localservice/local_service_manager.dart';
import '../../core/diagnostics/crash_reporter.dart';
import '../../core/diagnostics/diagnostic_bundle.dart';
import '../../core/ai/ai_analyzer.dart';
import '../../core/ai/ai_service.dart';
import '../../core/integration/system_integration.dart';
import '../../core/picker/dir_reader.dart';
import '../../core/picker/dir_reader_entry.dart';
import '../../core/picker/file_probe_entry.dart';
import '../../core/preset/preset_repository.dart';
import '../../core/update/release_config.dart';
import '../../core/update/update_installer.dart';
import '../../core/update/update_lifecycle.dart';
import '../../core/update/update_service.dart';
import '../../core/remote/models.dart';
import '../../core/remote/oauth.dart';
import '../../core/remote/remote_registry.dart';
import '../../core/remote/remote_upload_service.dart';
import '../../core/organization/organization_session.dart';
import '../../core/sync/sync_backend.dart';
import '../../core/sync/sync_backend_factory.dart';
import '../../core/sync/sync_center_state.dart';
import '../../core/sync/sync_credential_store.dart';
import '../../core/sync/sync_manager.dart';
import '../../core/trash/recycle_scanner.dart';
import '../../core/vault/vault_service.dart';
import '../files/archive_version_service.dart';
import '../archive/archive_models.dart'
    show ArchiveIngestRequest, ArchivePreflight;
import '../archive/archive_platform.dart';
import '../files/archive_mount_service.dart';
import '../files/batch_extract_classifier.dart';
import '../files/directory_metrics_service.dart';
import '../files/file_undo_history.dart';
import '../files/volume_service.dart';
import '../search/archive_text_index.dart';
import '../search/archive_index_service.dart';
import '../search/bundled_tool_resolver.dart';
import '../../core/watch/directory_watcher.dart';
import '../../core/watch/watcher_factory_entry.dart';
import '../../core/trash/trash_entry.dart';
import '../../core/trash/trash_models.dart';
import '../../engine/archive_engine.dart';
import '../../engine/archive_service.dart';
import '../router.dart';
import '../theme/theme_extension.dart';
import '../theme/tokens.dart';
import 'app_paths.dart';
import 'catalog.dart';
import 'models.dart';
import 'preferences_service.dart';
import 'secondary_browse_state.dart';

class AppState extends ChangeNotifier {
  /// 归档后端服务。
  final ArchiveService service;
  ArchivePlatform? _archivePlatform;
  String? _archiveError;
  final Map<String, ArchiveIngestRequest> _archiveIngestRequests = {};
  List<String>? _archivePreflightSources;
  Future<ArchivePreflight>? _archivePreflightFuture;
  String? archiveFocusUnitId;

  ArchivePlatform get archivePlatform =>
      _archivePlatform ?? (throw StateError('归档平台尚未初始化'));
  bool get archiveReady => _archivePlatform?.ready ?? false;
  String? get archiveError => _archiveError;
  String? get archiveRootPath => _archivePlatform?.root.path;

  Future<void> initializeArchivePlatform() async {
    if (_archivePlatform != null) return;
    _archiveError = null;
    final configured = prefs.getString('a7.archiveRoot').trim();
    final directory = configured.isEmpty
        ? Directory(
            path_util.join(AppPaths.ensureDataDir(), 'archive-platform'))
        : Directory(configured);
    await _openArchiveAt(directory);
  }

  Future<void> _openArchiveAt(Directory directory) async {
    try {
      final platform = await ArchivePlatform.open(dataDirectory: directory);
      await platform.initialize();
      if (_disposed) {
        await platform.close();
        return;
      }
      _archivePlatform = platform;
      platform.addListener(_onArchiveChanged);
      notifyListeners();
    } catch (error) {
      _archiveError = '$error';
      notifyListeners();
    }
  }

  Future<void> switchArchiveRoot(Directory directory) async {
    final previous = _archivePlatform;
    final previousRoot = previous?.root;
    _archivePlatform = null;
    _archiveError = null;
    if (previous != null) {
      previous.removeListener(_onArchiveChanged);
      await previous.close();
    }
    await _openArchiveAt(directory);
    if (!archiveReady && previousRoot != null) {
      await _openArchiveAt(previousRoot);
    }
    if (archiveReady) {
      await prefs.setString('a7.archiveRoot', directory.absolute.path);
      archiveFocusUnitId = null;
    }
    notifyListeners();
  }

  void _onArchiveChanged() {
    if (!_disposed) notifyListeners();
  }

  Future<ArchivePreflight> preflightArchive(List<String> sources) async {
    await initializeArchivePlatform();
    if (!archiveReady) throw StateError(_archiveError ?? '归档平台不可用');
    final previous = _archivePreflightSources;
    if (previous != null &&
        previous.length == sources.length &&
        List<String>.of(previous).join('\u0000') == sources.join('\u0000')) {
      return _archivePreflightFuture!;
    }
    final future = archivePlatform.preflight(sources);
    _archivePreflightSources = List<String>.of(sources);
    _archivePreflightFuture = future;
    return future;
  }

  Future<ArcTask> startArchiveIngest(ArchiveIngestRequest request) async {
    await initializeArchivePlatform();
    if (!archiveReady) throw StateError(_archiveError ?? '归档平台不可用');
    final task = addTask(
      name: '归档入库 · ${request.title}',
      sub: '${request.source} · ${request.accessLevel.name}',
      color: const Color(0xFF5B6CFF),
      op: 'archiveIngest',
      source: request.source,
      output: '',
      format: 'AIP',
      sources: [request.source],
      inputBytes: 0,
    );
    _archiveIngestRequests[task.id] = request;
    runTask(task);
    return task;
  }

  late final SecondaryBrowseState secondaryBrowse;

  /// 状态是否仍挂载（异步回调中用它避免 setState-after-dispose）。
  bool _disposed = false;
  bool get mounted => !_disposed;

  @override
  void dispose() {
    _disposed = true;
    // 未取消的 Timer 会在对象销毁后回调，触发 notifyListeners 崩溃。
    _toastTimer?.cancel();
    integrity.dispose();
    _updateHealthTimer?.cancel();
    _localServices?.dispose();
    secondaryBrowse.dispose();
    _archivePlatform?.removeListener(_onArchiveChanged);
    unawaited(_archivePlatform?.close() ?? Future<void>.value());
    unawaited(_syncManager.dispose());
    _organization.dispose();
    super.dispose();
  }

  /// 设置持久化服务（启动后由 [attachPreferences] 替换为真实存储）。
  PreferencesService prefs;

  RemoteRegistry? _remoteRegistry;

  /// 自建服务器注册表（配置存偏好，凭据存系统密钥环）。
  RemoteRegistry get remoteRegistry =>
      _remoteRegistry ??= RemoteRegistry(prefs: prefs);

  /// 上传并生成分享链接的编排服务。
  RemoteUploadService get remoteUpload => RemoteUploadService(remoteRegistry);

  /// 当前平台是否可跨重启保存服务器凭据。
  bool get remoteCredentialPersistent => remoteRegistry.credentials.persistent;

  List<RemoteServerConfig> get remoteServers => remoteRegistry.servers;

  static String get defaultBrowseDirectory {
    final home = Platform.environment['HOME'] ??
        Platform.environment['USERPROFILE'] ??
        Directory.current.path;
    return path_util.normalize(home);
  }

  Map<String, String> get userDirectories {
    final home = defaultBrowseDirectory;
    final directories = <String, String>{
      '文档': path_util.join(home, 'Documents'),
      '音乐': path_util.join(home, 'Music'),
      '图片': path_util.join(home, 'Pictures'),
      '视频': path_util.join(home, 'Videos'),
      '下载': path_util.join(home, 'Downloads'),
    };
    final configHome = Platform.environment['XDG_CONFIG_HOME'] ??
        path_util.join(home, '.config');
    final file = File(path_util.join(configHome, 'user-dirs.dirs'));
    if (!file.existsSync()) return directories;
    try {
      final keys = {
        'DOCUMENTS': '文档',
        'MUSIC': '音乐',
        'PICTURES': '图片',
        'VIDEOS': '视频',
        'DOWNLOAD': '下载',
      };
      for (final line in file.readAsLinesSync()) {
        final match =
            RegExp(r'^XDG_([A-Z_]+)_DIR="?([^"]+)"?$').firstMatch(line.trim());
        if (match == null) continue;
        final label = keys[match.group(1)];
        if (label == null) continue;
        final raw = match.group(2)!.replaceAll(r'$HOME', home);
        if (raw.isNotEmpty) directories[label] = path_util.normalize(raw);
      }
    } catch (_) {}
    return directories;
  }

  /// 当前浏览目录（始终为规范化的绝对路径）。
  String currentDir = defaultBrowseDirectory;

  /// 当前文件空间范围；local 仍保持普通目录浏览语义。
  FileSpaceScope _fileSpaceScope = FileSpaceScope.local;
  FileSpaceScope get fileSpaceScope => _fileSpaceScope;
  bool get isAggregateView => _fileSpaceScope != FileSpaceScope.local;
  bool _recursiveSyncView = false;
  bool get viewingAllSyncFiles =>
      _fileSpaceScope == FileSpaceScope.sync && _recursiveSyncView;
  bool _syncBrowseLoading = false;
  bool get syncBrowseLoading => _syncBrowseLoading;
  final Map<FileSpaceScope, int> _fileSpaceCounts = {};
  int fileSpaceCount(FileSpaceScope scope) => _fileSpaceCounts[scope] ?? 0;
  String get fileSpaceScopeLabel => switch (_fileSpaceScope) {
        FileSpaceScope.all => '所有位置',
        FileSpaceScope.local => '本地磁盘',
        FileSpaceScope.mount => '挂载位置',
        FileSpaceScope.sync => _recursiveSyncView ? '全部同步文件' : '远程同步',
        FileSpaceScope.recent => '最近文件',
        FileSpaceScope.favorites => '收藏',
      };
  int _browseGeneration = 0;

  final Future<List<VolumeInfo>> Function() volumeLoader;
  final List<ArchiveMount> Function() archiveMountLoader;
  List<ArchiveFile> _mountLocations = const [];
  List<ArchiveFile> get mountLocations => List.unmodifiable(_mountLocations);
  String get localRoot => path_util.rootPrefix(currentDir);

  final Set<String> _favoritePaths = {};
  final Map<String, List<String>> _fileTags = {};
  final Map<String, int> _tagColors = {};
  final List<SavedFileSearch> _savedFileSearches = [];

  bool isFavorite(String path) => _favoritePaths.contains(path);

  List<String> tagsFor(String path) =>
      List.unmodifiable(_fileTags[path] ?? const []);

  Set<String> get allTags => {
        for (final tags in _fileTags.values) ...tags,
        ..._tagColors.keys,
      };

  void createTag(String tag, int color) {
    final clean = tag.trim();
    if (clean.isEmpty) return;
    setTagColor(clean, color);
  }

  int tagColor(String tag) => _tagColors[tag] ?? 0xFF7C83FD;

  void setTagColor(String tag, int color) {
    _tagColors[tag.trim()] = color;
    prefs.setString(
      PreferencesService.kTagColors,
      jsonEncode(_tagColors),
    );
    notifyListeners();
  }

  List<SavedFileSearch> get savedFileSearches =>
      List.unmodifiable(_savedFileSearches);

  void saveFileSearch(SavedFileSearch search) {
    _savedFileSearches.removeWhere((item) => item.name == search.name);
    _savedFileSearches.insert(0, search);
    prefs.setString(
      PreferencesService.kSavedFileSearches,
      jsonEncode(_savedFileSearches.map((e) => e.toJson()).toList()),
    );
    notifyListeners();
  }

  void removeFileSearch(String name) {
    _savedFileSearches.removeWhere((item) => item.name == name);
    prefs.setString(
      PreferencesService.kSavedFileSearches,
      jsonEncode(_savedFileSearches.map((e) => e.toJson()).toList()),
    );
    notifyListeners();
  }

  Set<String> get favoritePaths => Set.unmodifiable(_favoritePaths);

  void toggleFavorite(String path) {
    if (path.isEmpty) return;
    if (!_favoritePaths.remove(path)) _favoritePaths.add(path);
    prefs.setString(
      PreferencesService.kFavoritePaths,
      jsonEncode(_favoritePaths.toList()),
    );
    if (_fileSpaceScope == FileSpaceScope.favorites) {
      _files = List<ArchiveFile>.unmodifiable(favoriteFileEntries);
      _prunePathSelection();
    }
    notifyListeners();
  }

  void setTags(String path, List<String> tags) {
    if (path.isEmpty) return;
    final clean = tags
        .map((tag) => tag.trim())
        .where((tag) => tag.isNotEmpty)
        .toSet()
        .toList()
      ..sort();
    if (clean.isEmpty) {
      _fileTags.remove(path);
    } else {
      _fileTags[path] = clean;
    }
    prefs.setString(
      PreferencesService.kFileTags,
      jsonEncode(_fileTags),
    );
    notifyListeners();
  }

  /// 把用户输入或旧版本保存的相对路径规范成可比较的绝对目录路径。
  static String normalizeDirectoryPath(String raw) {
    var value = raw.trim();
    if (value.isEmpty || value == '.') value = defaultBrowseDirectory;
    if (value == '~') value = defaultBrowseDirectory;
    if (value.startsWith('~/') || value.startsWith(r'~\')) {
      value = path_util.join(defaultBrowseDirectory, value.substring(2));
    }
    if (!path_util.isAbsolute(value)) {
      value = path_util.join(Directory.current.path, value);
    }
    return path_util.normalize(value);
  }

  static List<String> _decodeStringList(String raw) {
    if (raw.isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      return decoded is List
          ? decoded.map((e) => e.toString()).where((e) => e.isNotEmpty).toList()
          : const [];
    } catch (_) {
      return const [];
    }
  }

  static Map<String, List<String>> _decodeTags(String raw) {
    if (raw.isEmpty) return const {};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return const {};
      return {
        for (final entry in decoded.entries)
          entry.key.toString(): entry.value is List
              ? (entry.value as List)
                  .map((e) => e.toString())
                  .where((e) => e.isNotEmpty)
                  .toList()
              : <String>[],
      };
    } catch (_) {
      return const {};
    }
  }

  static Map<String, int> _decodeIntMap(String raw) {
    if (raw.isEmpty) return const {};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return const {};
      final out = <String, int>{};
      for (final entry in decoded.entries) {
        final value = int.tryParse(entry.value.toString());
        if (value != null) out[entry.key.toString()] = value;
      }
      return out;
    } catch (_) {
      return const {};
    }
  }

  static List<SavedFileSearch> _decodeSavedSearches(String raw) {
    if (raw.isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      return [
        for (final item in decoded)
          if (item is Map && item['name']?.toString().isNotEmpty == true)
            SavedFileSearch(
              name: item['name'].toString(),
              query: item['query']?.toString() ?? '',
              favoritesOnly: item['favoritesOnly'] == true,
            ),
      ];
    } catch (_) {
      return const [];
    }
  }

  /// 当前目录的父目录；已经在文件系统根目录时返回 null。
  String? get parentDirectory {
    if (isAggregateView) return null;
    final current = normalizeDirectoryPath(currentDir);
    final parent = path_util.dirname(current);
    return path_util.equals(parent, current) ? null : parent;
  }

  bool get canNavigateUp => parentDirectory != null;

  /// 最近一次目录扫描的失败原因（null 表示成功，结果可能为空）。
  String? _scanError;
  String? get scanError => _scanError;

  DirectoryMetrics? _directoryMetrics;
  bool _directoryMetricsLoading = false;
  bool _directoryMetricsFromCache = false;
  String _directoryMetricsProgress = '';
  String? _directoryMetricsError;
  int _directoryMetricsGeneration = 0;

  DirectoryMetrics? get directoryMetrics {
    if (isAggregateView) return null;
    final metrics = _directoryMetrics;
    return metrics?.path == currentDir ? metrics : null;
  }

  bool get directoryMetricsLoading => _directoryMetricsLoading;
  bool get directoryMetricsFromCache => _directoryMetricsFromCache;
  String get directoryMetricsProgress => _directoryMetricsProgress;
  String? get directoryMetricsError => _directoryMetricsError;

  Future<FolderPreviewMetrics> inspectFolder(
    String path, {
    bool force = false,
  }) =>
      DirectoryMetricsService.inspectFolder(path, force: force);

  /// 最近打开的文件路径。
  List<String> get recentFiles => List.unmodifiable(_recentFiles);

  /// 最近打开的文件（供首页展示，最多 5 项）。
  List<ArchiveFile> get recentFileEntries =>
      recentBrowseEntries.take(5).toList();

  /// 最近文件虚拟视图的完整条目。
  List<ArchiveFile> get recentBrowseEntries => _entriesForPaths(_recentFiles);

  /// 收藏虚拟视图的完整条目。
  List<ArchiveFile> get favoriteFileEntries => _entriesForPaths(
        _favoritePaths.toList()
          ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase())),
      );

  List<ArchiveFile> _entriesForPaths(Iterable<String> paths) {
    final byPath = {for (final f in _files) f.fullPath: f};
    final out = <ArchiveFile>[];
    for (final p in paths) {
      final hit = byPath[p];
      if (hit != null) {
        out.add(hit);
        continue;
      }
      final norm = p.replaceAll('\\', '/');
      final leaf = norm.substring(norm.lastIndexOf('/') + 1);
      final dot = leaf.lastIndexOf('.');
      final ext = dot > 0 ? leaf.substring(dot + 1) : '';
      final name = dot > 0 ? leaf.substring(0, dot) : leaf;
      if (name.isEmpty) continue;
      final slash = norm.lastIndexOf('/');
      out.add(ArchiveFile(
        name: name,
        ext: ext,
        size: '—',
        packed: '—',
        ratio: 0,
        type: ext.isEmpty ? '文件' : ext.toUpperCase(),
        date: '—',
        crc: '—',
        kind: ext.toLowerCase() == 'zip' ||
                ext.toLowerCase() == '7z' ||
                ext.toLowerCase() == 'rar' ||
                ext.toLowerCase() == 'tar' ||
                ext.toLowerCase() == 'gz'
            ? 'archive'
            : 'file',
        path: slash > 0 ? norm.substring(0, slash) : '.',
        color: const Color(0xFF6366f1),
        sourceKind: FileSourceKind.local,
        sourceLabel: '本地磁盘',
        availability: '可用',
        fullPath: p,
      ));
    }
    return out;
  }

  /// 已完成的任务历史。
  List<TaskHistoryEntry> get taskHistory => List.unmodifiable(_taskHistory);

  /// 密码本是否启用。
  bool get vaultEnabled => _vaultEnabled;

  /// 后台监控是否启用。
  bool get watchEnabled => _watchEnabled;

  /// 后台监控目录列表。
  List<String> get watchPaths => List.unmodifiable(_watchPaths);

  // ── 集成与无障碍开关 ──────────────────────────────────────────

  /// 键盘导航是否启用。
  bool get keyboardNav => _keyboardNav;

  /// 减少动态效果是否启用。
  bool get reduceMotion => _reduceMotion;

  /// 完整性校验脉冲是否启用。
  bool get integrityPulse => _integrityPulse;

  /// 拖拽打包是否启用。
  bool get dragPack => _dragPack;

  /// 右键菜单集成是否启用。
  bool get contextMenu => _contextMenu;

  /// 文件管理器扩展是否启用。
  bool get fileManagerExt => _fileManagerExt;

  /// 悬浮快速入口是否启用。
  bool get quickEntry => _quickEntry;

  /// 校验脉冲间隔（秒）。
  int get pulseInterval => _pulseInterval;

  /// 任务限速偏好（0–100 百分比）。
  ///
  /// 进程后端通过周期性 SIGSTOP/SIGCONT 实现真实节流；不支持进程控制的
  /// 后端会明确返回失败，不会把仅保存偏好伪装成限速成功。
  int get speedLimit => _speedLimit;

  /// 开关键盘导航。
  void setKeyboardNav(bool v) {
    _keyboardNav = v;
    prefs.setBool(PreferencesService.kKeyboardNav, v);
    notifyListeners();
  }

  /// 开关减少动态效果。
  void setReduceMotion(bool v) {
    _reduceMotion = v;
    prefs.setBool(PreferencesService.kReduceMotion, v);
    notifyListeners();
  }

  /// 开关完整性校验脉冲。
  void setIntegrityPulse(bool v) {
    _integrityPulse = v;
    prefs.setBool(PreferencesService.kIntegrityPulse, v);
    if (v) {
      startIntegrityPulse();
    } else {
      integrity.stop();
    }
    notifyListeners();
  }

  /// 启动完整性校验脉冲。
  void startIntegrityPulse() {
    if (!_integrityPulse) return;
    integrity.onChanged = (path, result) {
      _integrityVersion++;
      if (mounted) notifyListeners();
    };
    integrity.start(
      interval: Duration(seconds: _pulseInterval),
      targetsProvider: () => _files.where((f) => f.kind == 'archive').toList(),
    );
  }

  /// 开关拖拽打包。
  void setDragPack(bool v) {
    _dragPack = v;
    prefs.setBool(PreferencesService.kDragPack, v);
    _applyIntegration();
    notifyListeners();
  }

  /// 开关右键菜单集成。
  void setContextMenu(bool v) {
    _contextMenu = v;
    prefs.setBool(PreferencesService.kContextMenu, v);
    _applyIntegration();
    notifyListeners();
  }

  /// 开关文件管理器扩展。
  void setFileManagerExt(bool v) {
    _fileManagerExt = v;
    prefs.setBool(PreferencesService.kFileManagerExt, v);
    _applyIntegration();
    notifyListeners();
  }

  /// 开关悬浮快速入口。
  void setQuickEntry(bool v) {
    _quickEntry = v;
    prefs.setBool(PreferencesService.kQuickEntry, v);
    notifyListeners();
  }

  /// 悬浮入口偏移量。
  Offset get quickEntryOffset => _quickEntryOffset;

  /// 保存悬浮入口偏移量。
  void setQuickEntryOffset(Offset o) {
    _quickEntryOffset = o;
    prefs.setString(
      PreferencesService.kQuickEntryOffset,
      '${o.dx.toStringAsFixed(1)},${o.dy.toStringAsFixed(1)}',
    );
    notifyListeners();
  }

  /// 应用系统集成配置（写入 mime / desktop / nautilus 产物）。
  void _applyIntegration() {
    integration.install(
      enableContextMenu: _contextMenu,
      enableFileManagerExt: _fileManagerExt,
      enableDragDrop: _dragPack,
    );
  }

  /// 系统集成当前状态。
  Map<String, bool> get integrationStatus => integration.status();

  /// 按当前开关状态应用系统集成配置。
  void applyIntegrationConfig() {
    _applyIntegration();
  }

  /// 默认压缩格式（预设应用后更新）。
  String get defaultFormat => _defaultFormat;

  /// 默认压缩级别（预设应用后更新）。
  int get defaultLevel => _defaultLevel;

  /// 默认是否加密内容。
  bool get defaultEncrypt => _defaultEncrypt;

  /// 默认是否加密文件名。
  bool get defaultEncryptNames => _defaultEncryptNames;

  /// 压缩 7z/ZIP 时默认写入 .a7-meta POSIX 元数据清单（ACL/xattr 等）。
  bool get defaultPosixMeta => _defaultPosixMeta;

  void setDefaultPosixMeta(bool value) {
    if (_defaultPosixMeta == value) return;
    _defaultPosixMeta = value;
    prefs.setBool(PreferencesService.kDefaultPosixMeta, value);
    notifyListeners();
  }

  /// 任务历史保留条数（持久化 override，默认 50）。
  int get taskHistoryCap => _taskHistoryCap;
  void setTaskHistoryCap(int v) {
    final n = v.clamp(10, 500).toInt();
    if (_taskHistoryCap == n) return;
    _taskHistoryCap = n;
    prefs.setString(PreferencesService.kTaskHistoryCap, '$n');
    if (_taskHistory.length > n) {
      _taskHistory.removeRange(n, _taskHistory.length);
    }
    notifyListeners();
  }

  /// 撤销历史保留事务数（持久化 override，默认 20）。
  int get undoMaxEntries => _undoMaxEntries;
  void setUndoMaxEntries(int v) {
    final n = v.clamp(5, 100).toInt();
    if (_undoMaxEntries == n) return;
    _undoMaxEntries = n;
    prefs.setString(PreferencesService.kUndoMaxEntries, '$n');
    final history = undoHistory;
    if (history != null) {
      history.maxEntries = n;
      unawaited(history.trimToMaxEntries());
    }
    notifyListeners();
  }

  /// 二进制比较读取上限 KB（默认 64）。
  int get compareMaxKb => _compareMaxKb;
  void setCompareMaxKb(int v) {
    final n = v.clamp(8, 4096).toInt();
    if (_compareMaxKb == n) return;
    _compareMaxKb = n;
    prefs.setString(PreferencesService.kCompareMaxKb, '$n');
    notifyListeners();
  }

  /// 二进制比较差异行上限（默认 512）。
  int get compareMaxRows => _compareMaxRows;
  void setCompareMaxRows(int v) {
    final n = v.clamp(64, 8192).toInt();
    if (_compareMaxRows == n) return;
    _compareMaxRows = n;
    prefs.setString(PreferencesService.kCompareMaxRows, '$n');
    notifyListeners();
  }

  /// 全文搜索单文件上限 MB（默认 64）。
  int get searchMaxFileMb => _searchMaxFileMb;
  void setSearchMaxFileMb(int v) {
    final n = v.clamp(1, 1024).toInt();
    if (_searchMaxFileMb == n) return;
    _searchMaxFileMb = n;
    prefs.setString(PreferencesService.kSearchMaxFileMb, '$n');
    notifyListeners();
  }

  /// 扫描 PDF OCR 页数上限（默认 20）。
  int get ocrMaxPages => _ocrMaxPages;
  void setOcrMaxPages(int v) {
    final n = v.clamp(1, 200).toInt();
    if (_ocrMaxPages == n) return;
    _ocrMaxPages = n;
    prefs.setString(PreferencesService.kOcrMaxPages, '$n');
    notifyListeners();
  }

  /// OCR 识别语言（逗号分隔）；空字符串表示按可用语言自动选择。
  String get ocrLanguages => _ocrLanguages;
  void setOcrLanguages(String value) {
    final normalized = value
        .split(RegExp(r'[,+;]'))
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toSet()
        .join(',');
    if (_ocrLanguages == normalized) return;
    _ocrLanguages = normalized;
    prefs.setString(PreferencesService.kOcrLanguages, normalized);
    notifyListeners();
  }

  /// 当前可用（已安装）的 OCR 语言代码。
  List<String> get availableOcrLanguages =>
      BundledToolResolver.availableOcrLanguages();

  /// 版本仓库每归档保留条数（默认 5）。
  int get versionKeepLast => _versionKeepLast;
  void setVersionKeepLast(int v) {
    final n = v.clamp(1, 50).toInt();
    if (_versionKeepLast == n) return;
    _versionKeepLast = n;
    prefs.setString(PreferencesService.kVersionKeepLast, '$n');
    notifyListeners();
  }

  /// 版本仓库最大保留天数（默认 30）。
  int get versionMaxAgeDays => _versionMaxAgeDays;
  void setVersionMaxAgeDays(int v) {
    final n = v.clamp(1, 365).toInt();
    if (_versionMaxAgeDays == n) return;
    _versionMaxAgeDays = n;
    prefs.setString(PreferencesService.kVersionMaxAgeDays, '$n');
    notifyListeners();
  }

  /// 版本仓库总体积上限 MB（默认 2048）。
  int get versionMaxTotalMb => _versionMaxTotalMb;
  void setVersionMaxTotalMb(int v) {
    final n = v.clamp(64, 65536).toInt();
    if (_versionMaxTotalMb == n) return;
    _versionMaxTotalMb = n;
    prefs.setString(PreferencesService.kVersionMaxTotalMb, '$n');
    notifyListeners();
  }

  /// 按当前策略清理版本仓库，返回删除条数。
  Future<int> pruneVersions() => ArchiveVersionService.prune(
        keepLastN: _versionKeepLast,
        maxAgeDays: _versionMaxAgeDays,
        maxTotalMb: _versionMaxTotalMb,
      );

  /// 浏览页注册的撤销历史实例（设置页清理入口共用）。
  FileUndoHistory? undoHistory;
  void registerUndoHistory(FileUndoHistory h) {
    undoHistory = h;
    h.maxEntries = _undoMaxEntries;
  }

  Future<void> clearUndoHistory() async {
    await undoHistory?.clearAll();
    notifyListeners();
  }

  /// 搜索索引台账（真实磁盘统计）。
  Future<List<IndexStat>> indexStats() => ArchiveTextIndex().stats();

  Future<void> clearIndex(String archivePath) async {
    await ArchiveTextIndex().clear(archivePath);
    notifyListeners();
  }

  Future<void> clearAllIndex() async {
    await ArchiveTextIndex().clearAll();
    notifyListeners();
  }

  /// 按年龄清理索引（早于 [days] 天未更新的索引）。
  Future<int> pruneIndexOlderThan(int days) async {
    final cutoff = DateTime.now().subtract(Duration(days: days));
    final removed = await ArchiveTextIndex().pruneOlderThan(cutoff);
    notifyListeners();
    return removed;
  }

  /// 索引台账总占用字节数。
  Future<int> indexTotalBytes() => ArchiveTextIndex().totalBytes();

  /// 当前后台索引运行态；为 null 表示没有在跑或已结束。
  ArchiveIndexRun? get indexRun => _indexRun;

  ArchiveIndexRun? _indexRun;
  bool _indexCancelRequested = false;

  /// 启动后台增量索引。
  ///
  /// [archivePaths] 为空时不做任何事并返回 null。同一时刻只允许一个
  /// 后台索引任务；已在运行时直接返回当前运行态，避免重复解析抢 I/O。
  Future<ArchiveIndexRun?> startBackgroundIndex(
      List<String> archivePaths) async {
    if (archivePaths.isEmpty) return null;
    final running = _indexRun;
    if (running != null && !running.finished) return running;

    final run = ArchiveIndexRun(
      total: archivePaths.length,
      startedAt: DateTime.now(),
    );
    _indexRun = run;
    _indexCancelRequested = false;
    notifyListeners();

    try {
      final service = ArchiveIndexService(this.service);
      await service.build(
        archivePaths: archivePaths,
        onProgress: (p) {
          run.apply(p);
          notifyListeners();
        },
        shouldCancel: () => _indexCancelRequested,
      );
      run.finished = true;
      run.cancelled = _indexCancelRequested;
    } catch (e) {
      run.finished = true;
      run.error = '$e';
    } finally {
      // 结束后保留运行态供 UI 展示结果，但不再标记为“进行中”。
      notifyListeners();
    }
    return run;
  }

  /// 请求取消后台索引；已完成的归档索引会保留。
  void cancelBackgroundIndex() {
    final run = _indexRun;
    if (run == null || run.finished) return;
    _indexCancelRequested = true;
    notifyListeners();
  }

  /// 清除已完成的后台索引运行态（用于关闭结果条）。
  void clearIndexRun() {
    final run = _indexRun;
    if (run != null && !run.finished) return;
    _indexRun = null;
    notifyListeners();
  }

  /// 默认分卷大小（MB）。
  int? get defaultVolumeMb => _defaultVolumeMb;

  /// 压缩内存上限（MB）；0 表示自动保护。
  int get compressionMemoryLimitMb => _compressionMemoryLimitMb;

  /// 设置压缩内存上限；0 恢复自动计算。
  void setCompressionMemoryLimitMb(int value) {
    final normalized = value <= 0 ? 0 : value.clamp(256, 32768).toInt();
    if (_compressionMemoryLimitMb == normalized) return;
    _compressionMemoryLimitMb = normalized;
    prefs.setString(
      PreferencesService.kCompressionMemoryMb,
      '$normalized',
    );
    notifyListeners();
  }

  /// 压缩线程数；0 表示按内存预算自动推荐。
  int get compressionThreads => _compressionThreads;

  /// 设置压缩线程数；0 恢复自动推荐。执行时仍会钳制到本机 CPU 数。
  void setCompressionThreads(int value) {
    final normalized = value <= 0 ? 0 : value.clamp(1, 256).toInt();
    if (_compressionThreads == normalized) return;
    _compressionThreads = normalized;
    prefs.setString(PreferencesService.kCompressionThreads, '$normalized');
    notifyListeners();
  }

  /// 内置与远程市场预设。
  List<Preset> get marketPresets => [
        ...A7Catalog.presets,
        ..._remotePresets,
      ];

  List<Preset> get remotePresets => List.unmodifiable(_remotePresets);
  String get presetMarketUrl => _presetMarketUrl;
  String? get presetMarketError => _presetMarketError;
  bool get presetMarketLoading => _presetMarketLoading;

  /// 最近一次成功加载的市场快照（含分类、评分、来源与签名状态）。
  MarketSnapshot? get presetMarketSnapshot => _marketSnapshot;

  /// 市场分类 id → 显示名；没有分类时为空。
  Map<String, String> get presetMarketCategories =>
      _marketSnapshot?.categories ?? const {};

  /// 市场来源签名状态。`invalid` 表示索引被篡改，UI 应拒绝应用。
  MarketSignatureStatus get presetMarketSignature =>
      _marketSnapshot?.signatureStatus ?? MarketSignatureStatus.unsigned;

  /// 加载过程中的非致命问题（被跳过的条目等），供 UI 如实展示。
  List<String> get presetMarketWarnings =>
      List.unmodifiable(_marketSnapshot?.warnings ?? const <String>[]);

  /// 市场关键词过滤（名称/描述/标签，不区分大小写）。
  String get presetMarketKeyword => _marketKeyword;

  void setPresetMarketKeyword(String value) {
    if (value == _marketKeyword) return;
    _marketKeyword = value;
    notifyListeners();
  }

  /// 市场分类过滤；空串表示全部。
  String get presetMarketCategory => _marketCategory;

  void setPresetMarketCategory(String value) {
    if (value == _marketCategory) return;
    _marketCategory = value;
    notifyListeners();
  }

  /// 当前过滤条件下、且被本机后端支持的市场条目。
  List<MarketEntry> get visibleMarketEntries {
    final snapshot = _marketSnapshot;
    if (snapshot == null) return const [];
    final allowed = archiveFormats.toSet();
    return snapshot
        .filter(keyword: _marketKeyword, category: _marketCategory)
        .where((e) => e.supportedBy(allowed))
        .toList();
  }

  /// 已被当前过滤条件排除（格式不受支持）的条目数，用于如实提示。
  int get unsupportedMarketCount {
    final snapshot = _marketSnapshot;
    if (snapshot == null) return 0;
    final allowed = archiveFormats.toSet();
    final matched = snapshot.filter(
      keyword: _marketKeyword,
      category: _marketCategory,
    );
    return matched.where((e) => !e.supportedBy(allowed)).length;
  }

  /// 是否已安装该市场条目（按「格式+名称+级别」判定）。
  bool isMarketEntryInstalled(MarketEntry entry) {
    final key = _presetKey(entry.preset);
    return _remotePresets.any((p) => _presetKey(p) == key);
  }

  static String _presetKey(Preset p) => '${p.fmt}|${p.name}|${p.lvl}';

  /// 从市场安装一个条目到本地预设列表。
  Future<bool> installMarketEntry(MarketEntry entry) async {
    if (presetMarketSignature == MarketSignatureStatus.invalid) {
      showToast('市场索引签名校验失败，已拒绝安装');
      return false;
    }
    final allowed = archiveFormats.toSet();
    if (!entry.supportedBy(allowed)) {
      showToast('当前后端不支持 ${entry.preset.fmt.toUpperCase()}，无法安装');
      return false;
    }
    if (isMarketEntryInstalled(entry)) {
      showToast('「${entry.preset.name}」已在预设列表中');
      return false;
    }
    _remotePresets = [..._remotePresets, entry.preset];
    await prefs.setString(
      PreferencesService.kPresetMarketCache,
      PresetRepository.encode(_remotePresets),
    );
    showToast('已安装预设「${entry.preset.name}」：${entry.preset.summary}');
    notifyListeners();
    return true;
  }

  /// 卸载一个已安装的市场预设。
  Future<bool> uninstallPreset(Preset preset) async {
    final key = _presetKey(preset);
    final next = _remotePresets.where((p) => _presetKey(p) != key).toList();
    if (next.length == _remotePresets.length) return false;
    _remotePresets = next;
    await prefs.setString(
      PreferencesService.kPresetMarketCache,
      PresetRepository.encode(_remotePresets),
    );
    showToast('已卸载预设「${preset.name}」');
    notifyListeners();
    return true;
  }

  /// 应用一个压缩预设：写入默认参数并持久化。
  ///
  /// 之后打开「新建压缩包」向导即使用该预设的格式与级别。
  void applyPreset(Preset p) {
    _defaultFormat = p.fmt;
    _defaultLevel = p.lvl;
    _defaultEncrypt = p.encryptContent;
    _defaultEncryptNames = p.encryptNames;
    _defaultVolumeMb = p.volumeMb;
    prefs.setString(PreferencesService.kDefaultFormat, p.fmt);
    prefs.setString(PreferencesService.kDefaultLevel, '${p.lvl}');
    prefs.setBool(PreferencesService.kDefaultEncrypt, p.encryptContent);
    prefs.setBool(
      PreferencesService.kDefaultEncryptNames,
      p.encryptNames,
    );
    prefs.setString(
      PreferencesService.kDefaultVolumeMb,
      p.volumeMb?.toString() ?? '',
    );
    showToast('已应用预设「${p.name}」：${p.summary}');
    notifyListeners();
  }

  /// 从远程源刷新预设市场，并缓存最后一次成功结果。
  ///
  /// 签名校验失败的索引**不会**被应用：`_marketSnapshot` 保留为原值，
  /// 只在 `_presetMarketError` 中给出原因，避免把被篡改的内容当成可安装项。
  Future<bool> refreshPresetMarket([String? url]) async {
    final source = (url ?? _presetMarketUrl).trim();
    if (source.isEmpty) {
      _presetMarketError = '请输入远程预设市场地址';
      notifyListeners();
      return false;
    }

    _presetMarketUrl = source;
    _presetMarketLoading = true;
    _presetMarketError = null;
    notifyListeners();
    try {
      final snapshot = await const PresetRepository().fetchSnapshot(source);
      if (snapshot.signatureStatus == MarketSignatureStatus.invalid) {
        _presetMarketLoading = false;
        _presetMarketError = '市场索引签名校验失败，内容可能被篡改，已拒绝加载';
        notifyListeners();
        return false;
      }
      final allowed = archiveFormats.toSet();
      final supported =
          snapshot.entries.where((e) => e.supportedBy(allowed)).toList();
      if (supported.isEmpty) {
        throw const FormatException('市场中的预设格式均不受当前后端支持');
      }
      _marketSnapshot = snapshot;
      _remotePresets = supported.map((e) => e.preset).toList();
      await prefs.setString(PreferencesService.kPresetMarketUrl, source);
      await prefs.setString(
        PreferencesService.kPresetMarketCache,
        PresetRepository.encode(_remotePresets),
      );
      _presetMarketLoading = false;
      if (snapshot.warnings.isNotEmpty) {
        showToast('市场已加载，但有 ${snapshot.warnings.length} 项被跳过');
      }
      notifyListeners();
      return true;
    } catch (e) {
      _presetMarketLoading = false;
      _presetMarketError = '$e';
      notifyListeners();
      return false;
    }
  }

  /// 检查更新。
  ///
  /// 未内置信任公钥时 [UpdateService.check] 本身会拒绝执行（不跳过验签），
  /// 这里只是把结果如实透出并在 UI 上呈现，不做任何降级尝试。
  Future<UpdateCheckResult> checkForUpdate() async {
    if (_updateChecking) {
      return _lastUpdateResult ??
          const UpdateCheckResult(
            status: UpdateStatus.failed,
            message: '正在检查更新',
          );
    }
    _updateChecking = true;
    notifyListeners();
    try {
      final result = await UpdateService().check();
      _lastUpdateResult = result;
      if (result.hasUpdate) {
        showToast('发现新版本 ${result.manifest?.version}');
      }
      return result;
    } finally {
      _updateChecking = false;
      notifyListeners();
    }
  }

  /// 启动后处理「上次安装待确认」状态：崩溃则自动回滚，正常则开始健康计时。
  Future<void> recoverUpdateOnStartup() async {
    final result = await updateLifecycle.handleStartup(
      crashTime: CrashReporter.pendingCrashTime(),
    );
    if (result != null) {
      if (result.ok && result.completionMarker.isEmpty) {
        CrashReporter.clearPendingCrash();
        await prefs.setString(PreferencesService.kUpdateBackupPath, '');
        _updateMessage = '检测到新版本异常退出，已自动回滚到上一版本';
      } else if (result.ok) {
        await prefs.setString(
          PreferencesService.kUpdateBackupPath,
          result.backupPath,
        );
        _updateMessage = result.message;
      } else {
        if (result.backupPath.isNotEmpty) {
          await prefs.setString(
            PreferencesService.kUpdateBackupPath,
            result.backupPath,
          );
        }
        _updateMessage = result.message;
      }
      showToast(_updateMessage);
      notifyListeners();
      return;
    }
    if (updateLifecycle.hasPending && await updateLifecycle.isSwapComplete()) {
      // Dart 已启动到恢复流程，立即解除外部原生崩溃监护；pending 仍保留，
      // 由现有 30 秒无崩溃自检决定最终确认或下次启动回滚。
      await updateLifecycle.markStartupHealthy();
      // 进入新的健康观察期：清除安装前遗留的崩溃标记，
      // 之后 30 秒内若产生新标记才说明这次更新确实有问题。
      CrashReporter.clearPendingCrash();
      _updateHealthTimer?.cancel();
      _updateHealthTimer = Timer(const Duration(seconds: 30), () async {
        if (!CrashReporter.hasPendingCrash()) {
          await updateLifecycle.confirmHealthy();
        }
      });
    }
  }

  /// 下载、校验并安装最近一次检查到的更新。
  ///
  /// 三层校验（HTTPS/本机 loopback → SHA-256 → Ed25519）全部在
  /// [UpdateService.downloadAndVerify] 内完成；校验不过的文件会被删掉，
  /// 绝不交给安装器。安装器只在替换成功后保存备份路径。
  Future<UpdateInstallResult> installUpdate() async {
    final check = _lastUpdateResult;
    final artifact = check?.artifact;
    if (check == null || artifact == null || !check.hasUpdate) {
      const failure = UpdateInstallResult(
        ok: false,
        message: '没有可安装的更新，请先检查更新',
      );
      _updateMessage = failure.message;
      notifyListeners();
      return failure;
    }
    if (_updateInstalling) {
      const failure = UpdateInstallResult(ok: false, message: '正在安装更新');
      return failure;
    }
    _updateInstalling = true;
    _updatePercent = 0;
    _updateMessage = '正在下载并校验更新包…';
    notifyListeners();
    Directory? tmp;
    try {
      tmp = await Directory.systemTemp.createTemp('a7_update_');
      final service = UpdateService();
      final keyId = check.manifest?.keyId.isEmpty ?? true
          ? ReleaseConfig.keyId
          : check.manifest!.keyId;
      final downloaded = await service.downloadAndVerify(
        artifact: artifact,
        targetDir: tmp.path,
        keyId: keyId,
        onProgress: (done, total) {
          _updatePercent = total <= 0 ? 0 : (done * 100 ~/ total).clamp(0, 100);
          notifyListeners();
        },
      );
      if (!downloaded.ok) {
        final failure =
            UpdateInstallResult(ok: false, message: downloaded.error);
        _updateMessage = failure.message;
        notifyListeners();
        return failure;
      }

      // 增量优先：仅当本地基准包版本与清单 fromVersion 完全匹配时尝试。
      // 补丁失败不阻断安装，直接用已经双校验通过的全量包。
      var installPath = downloaded.path;
      final delta = artifact.delta;
      if (delta != null &&
          await updateLifecycle.hasUsableBase(delta.fromVersion)) {
        _updateMessage = '基准包可用，尝试增量更新…';
        notifyListeners();
        final patched = await service.downloadDeltaAndApply(
          artifact: artifact,
          delta: delta,
          basePath: updateLifecycle.baseFile.path,
          targetDir: tmp.path,
          keyId: keyId,
        );
        if (patched.ok) {
          installPath = patched.path;
        } else {
          _updateMessage = '增量更新失败（${patched.error}），改用全量包';
          notifyListeners();
        }
      }

      _updateMessage = '校验通过，正在替换安装文件…';
      _updatePercent = 100;
      notifyListeners();
      final versionLabel = check.manifest?.version.toString() ?? '';
      const installer = UpdateInstaller();
      final installed = Platform.isWindows
          ? await installer.installZip(installPath, versionLabel: versionLabel)
          : await installer.installTarGz(installPath,
              versionLabel: versionLabel);
      if (installed.ok && installed.backupPath.isNotEmpty) {
        _updateHealthTimer?.cancel();
        _updateHealthTimer = null;
        await prefs.setString(
          PreferencesService.kUpdateBackupPath,
          installed.backupPath,
        );
        await updateLifecycle.markPending(
          backupPath: installed.backupPath,
          version: versionLabel,
          completionMarker: installed.completionMarker,
        );
        await updateLifecycle.saveBase(File(installPath), versionLabel);
        if (!Platform.isWindows) {
          // 新版本启动后 30 秒内无崩溃视为成功；否则下次启动自动回滚。
          _updateHealthTimer = Timer(const Duration(seconds: 30), () async {
            if (!CrashReporter.hasPendingCrash()) {
              await updateLifecycle.confirmHealthy();
            }
          });
        }
      }
      _updateMessage = installed.message;
      notifyListeners();
      return installed;
    } catch (e) {
      final failure = UpdateInstallResult(ok: false, message: '安装更新失败：$e');
      _updateMessage = failure.message;
      notifyListeners();
      return failure;
    } finally {
      _updateInstalling = false;
      if (tmp != null) {
        try {
          await tmp.delete(recursive: true);
        } catch (_) {}
      }
    }
  }

  /// 回滚到上次更新前的版本。
  Future<UpdateInstallResult> rollbackUpdate() async {
    if (Platform.isWindows &&
        updateLifecycle.hasPending &&
        !await updateLifecycle.isSwapComplete()) {
      return const UpdateInstallResult(
        ok: false,
        message: 'Windows 更新尚未完成替换，请先退出并重新启动应用',
      );
    }
    final backup = updateBackupPath;
    if (backup.isEmpty) {
      const failure = UpdateInstallResult(
        ok: false,
        message: '没有可回滚的备份',
      );
      _updateMessage = failure.message;
      notifyListeners();
      return failure;
    }
    if (_updateInstalling) {
      return const UpdateInstallResult(ok: false, message: '正在安装更新');
    }
    _updateInstalling = true;
    _updateMessage = '正在回滚…';
    notifyListeners();
    try {
      final result = await const UpdateInstaller().rollback(backup);
      if (result.ok) {
        if (result.completionMarker.isEmpty) {
          await prefs.setString(PreferencesService.kUpdateBackupPath, '');
          await updateLifecycle.confirmHealthy();
        } else {
          _updateHealthTimer?.cancel();
          _updateHealthTimer = null;
          await prefs.setString(
            PreferencesService.kUpdateBackupPath,
            result.backupPath,
          );
          await updateLifecycle.markPending(
            backupPath: result.backupPath,
            version: 'rollback',
            completionMarker: result.completionMarker,
            previousBackupPath: backup,
          );
        }
      }
      _updateMessage = result.message;
      notifyListeners();
      return result;
    } catch (e) {
      final failure = UpdateInstallResult(ok: false, message: '回滚失败：$e');
      _updateMessage = failure.message;
      notifyListeners();
      return failure;
    } finally {
      _updateInstalling = false;
    }
  }

  /// 设置任务限速偏好（10–100）。
  void setSpeedLimit(int value) {
    final v = value.clamp(10, 100).toInt();
    if (v == _speedLimit) return;
    _speedLimit = v;
    prefs.setString(PreferencesService.kSpeedLimit, v.toString());
    for (final task in _tasks.where((t) => t.hasRealTarget)) {
      if (task.state == TaskState.running || task.state == TaskState.paused) {
        unawaited(service.setTaskSpeedLimit(task.id, v));
      }
    }
    notifyListeners();
  }

  /// 设置校验脉冲间隔（秒，最小 10）。
  void setPulseInterval(int seconds) {
    _pulseInterval = seconds < 10 ? 10 : seconds;
    prefs.setString(
      PreferencesService.kPulseInterval,
      _pulseInterval.toString(),
    );
    if (_integrityPulse) startIntegrityPulse();
    notifyListeners();
  }

  /// 开关密码本。
  void setVaultEnabled(bool v) {
    _vaultEnabled = v;
    prefs.setBool(PreferencesService.kVaultEnabled, v);
    notifyListeners();
  }

  /// 开关后台监控。
  void setWatchEnabled(bool v) {
    _watchEnabled = v;
    prefs.setBool(PreferencesService.kWatchEnabled, v);
    notifyListeners();
  }

  /// 追加监控目录。
  void addWatchPath(String path) {
    if (path.isEmpty || _watchPaths.contains(path)) return;
    _watchPaths = [..._watchPaths, path];
    prefs.setStringList(PreferencesService.kWatchPaths, _watchPaths);
    notifyListeners();
  }

  /// 移除监控目录。
  void removeWatchPath(String path) {
    _watchPaths = _watchPaths.where((p) => p != path).toList();
    prefs.setStringList(PreferencesService.kWatchPaths, _watchPaths);
    notifyListeners();
  }

  /// 记录一次最近打开的文件。
  void pushRecentFile(String path) {
    if (path.isEmpty) return;
    _recentFiles =
        [path, ..._recentFiles.where((p) => p != path)].take(20).toList();
    _persistRecentFiles();
    if (_fileSpaceScope == FileSpaceScope.recent) {
      _files = List<ArchiveFile>.unmodifiable(recentBrowseEntries);
    }
    notifyListeners();
  }

  AppState({
    ArchiveService? service,
    PreferencesService? prefs,
    SyncBackendFactory? syncBackendFactory,
    SecureSyncCredentialStore? syncCredentials,
    Future<List<VolumeInfo>> Function()? volumeLoader,
    List<ArchiveMount> Function()? archiveMountLoader,
    OrganizationSession? organizationSession,
  })  : service = service ?? ArchiveService(),
        prefs = prefs ?? PreferencesService.memory(),
        volumeLoader = volumeLoader ?? VolumeService.list,
        archiveMountLoader =
            archiveMountLoader ?? (() => ArchiveMountService.mounted) {
    _organization = organizationSession ??
        OrganizationSession(
          preferences: prefs ?? PreferencesService.memory(),
          credentials: syncCredentials ?? SecureSyncCredentialStore(),
        );
    secondaryBrowse = SecondaryBrowseState(
      initialDirectory: defaultBrowseDirectory,
      scanDirectory: _scanSecondaryDirectory,
    );
    // 启动时一律为空：文件由真实目录扫描填充，任务/建议由真实操作与扫描产生。
    // 不再用种子数据填充首屏，避免把不存在的文件/任务/建议展示给用户。
    _files = [];
    _tasks = [];
    _suggestions = [];
    _notices = [];
    _syncManager = SyncManager(
      initial: _syncCenter,
      backendFactory: syncBackendFactory ??
          (config, credentials) => createSyncBackend(
                config,
                credentials,
                onStateChanged: (state) =>
                    _syncManager.acceptBackendState(state),
              ),
      credentials: syncCredentials,
    );
    _syncManager.changes.listen((state) {
      if (_disposed) return;
      final store = this.prefs;
      _syncCenter = state;
      final encoded = jsonEncode(state.toJson());
      if (encoded != _lastSyncConfigJson) {
        _lastSyncConfigJson = encoded;
        store.setString(PreferencesService.kSyncCenter, encoded);
      }
      notifyListeners();
    });
  }

  late final SyncManager _syncManager;
  late final OrganizationSession _organization;
  OrganizationSession get organizationSession => _organization;
  String _lastSyncConfigJson = '';
  SyncManager get syncManager => _syncManager;
  bool get syncSupported => _syncManager.isSupported;

  /// 绑定真实的偏好存储（启动时异步打开 SharedPreferences 后调用）。
  void attachPreferences(PreferencesService p) {
    prefs = p;
    // 注册表持有 prefs 引用，替换后必须重建，否则配置会写进内存存储。
    _remoteRegistry = RemoteRegistry(prefs: p);
    _organization.attachPreferences(p);
    _aiService = null;
    _localServices = LocalServiceManager(prefs: p);
  }

  Future<void> restoreOrganizationSession() => _organization.restore();

  /// 从持久化存储恢复设置（应用启动时调用）。
  void restoreFromPrefs() {
    _isDark = prefs.getBool(PreferencesService.kIsDark, fallback: true);
    _highContrast = prefs.getBool(PreferencesService.kHighContrast);
    _compactDensity = prefs.getBool(PreferencesService.kCompactDensity);
    _privacyMode = prefs.getBool(PreferencesService.kPrivacyMode);
    _gridMode = prefs.getBool(PreferencesService.kGridMode);
    _showCrcColumn = prefs.getBool(PreferencesService.kShowCrcColumn);
    _showRatioColumn = prefs.getBool(PreferencesService.kShowRatioColumn);
    _textScale = prefs.getDouble(PreferencesService.kTextScale, fallback: 1.0);

    final accentName = prefs.getString(PreferencesService.kAccent);
    if (accentName.isNotEmpty) {
      for (final a in Accent.values) {
        if (a.name == accentName) {
          _accent = a;
          break;
        }
      }
    }

    currentDir = normalizeDirectoryPath(
      prefs.getString(
        PreferencesService.kCurrentDir,
        fallback: defaultBrowseDirectory,
      ),
    );
    _fileSpaceScope = FileSpaceScope.local;
    _recursiveSyncView = false;
    _syncBrowseLoading = false;
    _fileSpaceCounts.clear();
    _mountLocations = const [];
    _favoritePaths
      ..clear()
      ..addAll(_decodeStringList(
        prefs.getString(PreferencesService.kFavoritePaths),
      ));
    _fileTags
      ..clear()
      ..addAll(_decodeTags(
        prefs.getString(PreferencesService.kFileTags),
      ));
    _tagColors
      ..clear()
      ..addAll(_decodeIntMap(
        prefs.getString(PreferencesService.kTagColors),
      ));
    _savedFileSearches
      ..clear()
      ..addAll(_decodeSavedSearches(
        prefs.getString(PreferencesService.kSavedFileSearches),
      ));

    // 只恢复同步配置；连接与运行数据由后端重新建立。
    _syncCenter = const SyncCenterState();
    final syncJson = prefs.getString(PreferencesService.kSyncCenter);
    if (syncJson.isNotEmpty) {
      try {
        _syncCenter = SyncCenterState.fromJson(
          Map<String, dynamic>.from(jsonDecode(syncJson) as Map),
        );
      } catch (_) {
        _syncCenter = const SyncCenterState();
      }
    }
    _syncManager.restoreConfig(_syncCenter);

    // 选中项按真实路径恢复；文件列表变化后仍能保持同一文件身份。
    _selectedPaths
      ..clear()
      ..addAll(prefs.getStringList(PreferencesService.kSelectedPaths));
    _focusedPath = null;
    _selectionSource = null;

    // 最近打开的文件
    _recentFiles = prefs.getStringList(PreferencesService.kRecentFiles);

    // 回收台账
    _reclaimLog
      ..clear()
      ..addAll(prefs.getMapList(PreferencesService.kReclaimLog).map(
            (m) => ReclaimRecord(
              title: m['title'] ?? '',
              gain: m['gain'] ?? '',
              mb: int.tryParse(m['mb'] ?? '0') ?? 0,
              bytes: int.tryParse(m['bytes'] ?? '') ??
                  (int.tryParse(m['mb'] ?? '0') ?? 0) * 1024 * 1024,
              count: int.tryParse(m['count'] ?? '0') ?? 0,
            ),
          ));

    // 任务历史（只恢复已完成的）
    _taskHistory
      ..clear()
      ..addAll(prefs.getMapList(PreferencesService.kTaskHistory).map(
            (m) => TaskHistoryEntry(
              name: m['name'] ?? '',
              sub: m['sub'] ?? '',
              at: m['at'] ?? '',
              ok: m['ok'] == '1',
            ),
          ));

    // 密码本开关
    _vaultEnabled = prefs.getBool(PreferencesService.kVaultEnabled);

    // 后台监控
    _watchEnabled = prefs.getBool(PreferencesService.kWatchEnabled);
    _watchPaths = prefs.getStringList(PreferencesService.kWatchPaths);

    // 集成与无障碍开关
    _keyboardNav =
        prefs.getBool(PreferencesService.kKeyboardNav, fallback: true);
    _reduceMotion = prefs.getBool(PreferencesService.kReduceMotion);
    _integrityPulse = prefs.getBool(PreferencesService.kIntegrityPulse);
    _dragPack = prefs.getBool(PreferencesService.kDragPack, fallback: true);
    _contextMenu = prefs.getBool(
      PreferencesService.kContextMenu,
      fallback: Platform.isLinux,
    );
    _fileManagerExt = prefs.getBool(
      PreferencesService.kFileManagerExt,
      fallback: Platform.isLinux,
    );
    _quickEntry = prefs.getBool(PreferencesService.kQuickEntry);
    final qeo = prefs.getString(PreferencesService.kQuickEntryOffset);
    if (qeo.isNotEmpty) {
      final parts = qeo.split(',');
      if (parts.length == 2) {
        _quickEntryOffset = Offset(
          double.tryParse(parts[0]) ?? 0,
          double.tryParse(parts[1]) ?? 0,
        );
      }
    }
    _pulseInterval = int.tryParse(
          prefs.getString(PreferencesService.kPulseInterval),
        ) ??
        30;
    _speedLimit =
        (int.tryParse(prefs.getString(PreferencesService.kSpeedLimit)) ?? 100)
            .clamp(10, 100)
            .toInt();
    final df = prefs.getString(PreferencesService.kDefaultFormat);
    if (df.isNotEmpty) _defaultFormat = df;
    _defaultLevel =
        int.tryParse(prefs.getString(PreferencesService.kDefaultLevel)) ?? 5;
    _defaultEncrypt = prefs.getBool(PreferencesService.kDefaultEncrypt);
    _defaultEncryptNames =
        prefs.getBool(PreferencesService.kDefaultEncryptNames);
    _defaultPosixMeta = prefs.getBool(
      PreferencesService.kDefaultPosixMeta,
      fallback: true,
    );
    _defaultVolumeMb =
        int.tryParse(prefs.getString(PreferencesService.kDefaultVolumeMb));
    _compressionMemoryLimitMb = (int.tryParse(
              prefs.getString(PreferencesService.kCompressionMemoryMb),
            ) ??
            0)
        .clamp(0, 32768)
        .toInt();
    _compressionThreads = (int.tryParse(
              prefs.getString(PreferencesService.kCompressionThreads),
            ) ??
            0)
        .clamp(0, 256)
        .toInt();
    _taskHistoryCap = (int.tryParse(
              prefs.getString(PreferencesService.kTaskHistoryCap),
            ) ??
            50)
        .clamp(10, 500)
        .toInt();
    _undoMaxEntries = (int.tryParse(
              prefs.getString(PreferencesService.kUndoMaxEntries),
            ) ??
            20)
        .clamp(5, 100)
        .toInt();
    _compareMaxKb = (int.tryParse(
              prefs.getString(PreferencesService.kCompareMaxKb),
            ) ??
            64)
        .clamp(8, 4096)
        .toInt();
    _compareMaxRows = (int.tryParse(
              prefs.getString(PreferencesService.kCompareMaxRows),
            ) ??
            512)
        .clamp(64, 8192)
        .toInt();
    _searchMaxFileMb = (int.tryParse(
              prefs.getString(PreferencesService.kSearchMaxFileMb),
            ) ??
            64)
        .clamp(1, 1024)
        .toInt();
    _ocrMaxPages = (int.tryParse(
              prefs.getString(PreferencesService.kOcrMaxPages),
            ) ??
            20)
        .clamp(1, 200)
        .toInt();
    _ocrLanguages = prefs.getString(PreferencesService.kOcrLanguages);
    _versionKeepLast = (int.tryParse(
              prefs.getString(PreferencesService.kVersionKeepLast),
            ) ??
            5)
        .clamp(1, 50)
        .toInt();
    _versionMaxAgeDays = (int.tryParse(
              prefs.getString(PreferencesService.kVersionMaxAgeDays),
            ) ??
            30)
        .clamp(1, 365)
        .toInt();
    _versionMaxTotalMb = (int.tryParse(
              prefs.getString(PreferencesService.kVersionMaxTotalMb),
            ) ??
            2048)
        .clamp(64, 65536)
        .toInt();
    // 开发构建默认指向本机自建市场；Release 构建由发布配置注入 HTTPS 地址。
    final storedMarketUrl =
        prefs.getString(PreferencesService.kPresetMarketUrl);
    _presetMarketUrl = storedMarketUrl.isEmpty
        ? ReleaseConfig.presetMarketUrl
        : storedMarketUrl;
    final presetCache = prefs.getString(PreferencesService.kPresetMarketCache);
    if (presetCache.isNotEmpty) {
      try {
        _remotePresets = PresetRepository.decode(presetCache);
      } catch (_) {
        _remotePresets = const [];
      }
    }

    // 上次停留的视图
    final lastView = prefs.getString(PreferencesService.kLastView);
    if (lastView.isNotEmpty) {
      for (final k in ViewKey.values) {
        if (k.name == lastView) {
          _currentView = k;
          break;
        }
      }
    }
  }

  /// 把回收台账落盘。
  void _persistReclaimLog() {
    prefs.setMapList(
      PreferencesService.kReclaimLog,
      _reclaimLog
          .take(50)
          .map((r) => {
                'title': r.title,
                'gain': r.gain,
                'mb': r.mb.toString(),
                'bytes': r.bytes.toString(),
                'count': r.count.toString(),
              })
          .toList(),
    );
  }

  /// 把任务历史落盘。
  void _persistTaskHistory() {
    prefs.setMapList(
      PreferencesService.kTaskHistory,
      _taskHistory
          .take(_taskHistoryCap)
          .map((h) => {
                'name': h.name,
                'sub': h.sub,
                'at': h.at,
                'ok': h.ok ? '1' : '0',
              })
          .toList(),
    );
    // 任务刚结束时用户可能立即关闭应用，历史记录必须当场落盘，
    // 不能只等待 PreferencesService 的 120ms 合并写入。
    prefs.flushNow();
  }

  /// 把最近文件落盘。
  void _persistRecentFiles() {
    prefs.setStringList(PreferencesService.kRecentFiles, _recentFiles);
  }

  // ── 数据 ────────────────────────────────────────────────────
  List<ArchiveFile> _files = [];
  List<ArcTask> _tasks = [];
  List<Suggestion> _suggestions = [];
  List<Notice> _notices = [];
  final List<ReclaimRecord> _reclaimLog = [];

  /// 最近打开的文件路径（最近优先）。
  List<String> _recentFiles = [];

  /// 已完成的任务历史（最近优先）。
  final List<TaskHistoryEntry> _taskHistory = [];

  /// 密码本是否启用（凭据存系统密钥环）。
  bool _vaultEnabled = false;

  /// 后台文件监控是否启用。
  bool _watchEnabled = false;

  /// 后台监控的目录列表。
  List<String> _watchPaths = [];

  // ── 集成与无障碍开关 ──────────────────────────────────────────

  /// 键盘导航启用。
  bool _keyboardNav = true;

  /// 减少动态效果启用。
  bool _reduceMotion = false;

  /// 完整性校验脉冲启用。
  bool _integrityPulse = false;

  /// 拖拽打包启用。
  bool _dragPack = true;

  /// 右键菜单集成启用。
  bool _contextMenu = Platform.isLinux;

  /// 文件管理器扩展启用。
  bool _fileManagerExt = Platform.isLinux;

  /// 悬浮快速入口启用。
  bool _quickEntry = false;

  /// 悬浮入口偏移量。
  Offset _quickEntryOffset = Offset.zero;

  /// 校验脉冲间隔（秒）。
  int _pulseInterval = 30;

  /// 任务限速偏好（0–100）。
  int _speedLimit = 100;

  /// 默认压缩格式。
  String _defaultFormat = '7z';

  /// 默认压缩级别。
  int _defaultLevel = 5;

  /// 默认是否加密内容。
  bool _defaultEncrypt = false;
  bool _defaultEncryptNames = false;
  bool _defaultPosixMeta = true;
  int? _defaultVolumeMb;
  int _compressionMemoryLimitMb = 0;
  int _compressionThreads = 0;
  int _taskHistoryCap = 50;
  int _undoMaxEntries = 20;
  int _compareMaxKb = 64;
  int _compareMaxRows = 512;
  int _searchMaxFileMb = 64;
  int _ocrMaxPages = 20;
  String _ocrLanguages = '';
  int _versionKeepLast = 5;
  int _versionMaxAgeDays = 30;
  int _versionMaxTotalMb = 2048;
  String _presetMarketUrl = '';
  List<Preset> _remotePresets = const [];
  bool _presetMarketLoading = false;
  String? _presetMarketError;

  /// 最近一次成功加载的市场快照（含分类/评分/签名状态）。
  MarketSnapshot? _marketSnapshot;

  /// 市场筛选条件（不持久化：每次进入市场都从「全部 + 空关键词」开始）。
  String _marketKeyword = '';
  String _marketCategory = '';

  /// 更新检查状态（仅内存，不持久化）。
  bool _updateChecking = false;
  UpdateCheckResult? _lastUpdateResult;
  bool _updateInstalling = false;
  String _updateMessage = '';
  int _updatePercent = 0;

  bool get updateChecking => _updateChecking;

  UpdateCheckResult? get lastUpdateResult => _lastUpdateResult;

  bool get updateInstalling => _updateInstalling;
  String get updateMessage => _updateMessage;
  int get updatePercent => _updatePercent;

  /// 上次安装前保存的备份目录（持久化，跨重启可回滚）。
  String get updateBackupPath =>
      prefs.getString(PreferencesService.kUpdateBackupPath);

  /// 更新生命周期（基准包 / 待确认安装 / 自动回滚）。
  UpdateLifecycle? _updateLifecycle;
  UpdateLifecycle get updateLifecycle => _updateLifecycle ??=
      UpdateLifecycle(dir: '${AppPaths.ensureDataDir()}/update');

  Timer? _updateHealthTimer;

  /// 完整性校验服务。
  final IntegrityService integrity = IntegrityService();

  /// 自带 AI 服务（默认关闭；凭据只进系统密钥环）。
  AiService? _aiService;
  AiService get aiService => _aiService ??= AiService(
        prefs: prefs,
        credentials: remoteRegistry.credentials,
      );

  /// 本机服务管理器（WebDAV / MinIO / SMB / 发布服务状态）。
  LocalServiceManager? _localServices;
  LocalServiceManager get localServices =>
      _localServices ??= LocalServiceManager(prefs: prefs);

  bool get localWebDavRunning => localServices.isWebDavRunning;
  String get localWebDavEndpoint => localServices.webDavEndpoint;

  /// 诊断：最近崩溃数量与导出入口。
  int get crashCount => CrashReporter.readAll().length;

  bool get hadPendingCrash => CrashReporter.hasPendingCrash();

  Future<File> exportDiagnosticBundle() => DiagnosticBundle.build();

  Future<LocalServiceInfo> toggleLocalWebDav() async {
    if (localWebDavRunning) {
      await localServices.stopWebDav();
      notifyListeners();
      return const LocalServiceInfo(
        kind: LocalServiceKind.webdav,
        name: '嵌入式 WebDAV',
        endpoint: '',
        status: '未启动',
        detail: '已停止',
      );
    }
    final info = await localServices.startWebDav();
    notifyListeners();
    return info;
  }

  /// 向导待预填的路径（拖拽打包用）。
  List<String> _pendingWizardPaths = const [];

  /// 取走向导待预填的路径（取出后清空）。
  List<String> takePendingWizardPaths() {
    final p = _pendingWizardPaths;
    _pendingWizardPaths = const [];
    return p;
  }

  /// 系统集成服务（右键菜单 / 文件管理器扩展 / 拖拽）。
  final SystemIntegrationService integration = const SystemIntegrationService();

  /// 校验状态版本号（变化时通知 UI 刷新）。
  int _integrityVersion = 0;

  /// 校验状态版本（UI 监听它以触发重绘）。
  int get integrityVersion => _integrityVersion;

  /// 读取某个归档的校验结果。
  IntegrityResult? integrityOf(String path) => integrity.resultOf(path);

  /// 立即校验指定路径的归档（不等待周期脉冲）。
  ///
  /// 返回校验结果；路径为空或不是归档时返回 null。
  Future<IntegrityResult?> checkIntegrityNow(String path) async {
    if (path.isEmpty) return null;
    final target = _files.where(
      (f) => f.fullPath == path && f.kind == 'archive',
    );
    if (target.isEmpty) return null;
    await integrity.checkNow(target.toList());
    final r = integrity.resultOf(path);
    if (r != null) {
      _integrityVersion++;
      if (mounted) notifyListeners();
    }
    return r;
  }

  List<ArchiveFile> get files => _files;
  List<ArcTask> get tasks => _tasks;
  List<Suggestion> get suggestions => _suggestions;
  List<Notice> get notices => _notices;
  List<ReclaimRecord> get reclaimLog => _reclaimLog;

  /// 仅供测试注入建议列表。
  @visibleForTesting
  void debugSetSuggestions(List<Suggestion> list) {
    _suggestions = list;
    notifyListeners();
  }

  /// 按 id 查找任务（用于向导进度页绑定真实任务状态）。
  ArcTask? taskById(String id) {
    for (final t in _tasks) {
      if (t.id == id) return t;
    }
    return null;
  }

  // ── 视图与导航 ──────────────────────────────────────────────
  ViewKey _currentView = ViewKey.browse;
  final List<ViewKey> _history = [ViewKey.browse];
  int _histAt = 0;

  ViewKey get currentView => _currentView;
  bool get canGoBack => _histAt > 0;
  bool get canGoForward => _histAt < _history.length - 1;

  // ── 选择与视图模式 ──────────────────────────────────────────
  final Set<String> _selectedPaths = {};
  List<ArchiveFile>? _selectionSource;
  Set<int> _selectedIndexes = const {};
  List<ArchiveFile>? _pathIndexSource;
  Map<String, int> _pathIndexes = const {};
  bool _gridMode = false;

  /// 表格中默认隐藏的低价值列（CRC32 / 体积变化），可按需开启。
  bool _showCrcColumn = false;
  bool _showRatioColumn = false;

  Set<String> get selectedPaths => Set.unmodifiable(_selectedPaths);

  Set<int> get selected {
    if (!identical(_selectionSource, _files)) {
      _selectionSource = _files;
      final indexes = _indexByPath;
      _selectedIndexes = Set<int>.unmodifiable({
        for (final path in _selectedPaths)
          if (indexes[_pathKey(path)] != null) indexes[_pathKey(path)]!,
      });
    }
    return _selectedIndexes;
  }

  Map<String, int> get _indexByPath {
    if (!identical(_pathIndexSource, _files)) {
      _pathIndexSource = _files;
      _pathIndexes = {
        for (var i = 0; i < _files.length; i++)
          if (_files[i].fullPath.isNotEmpty) _pathKey(_files[i].fullPath): i,
      };
    }
    return _pathIndexes;
  }

  String _pathKey(String value) {
    final normalized = path_util.normalize(path_util.absolute(value));
    return Platform.isWindows ? normalized.toLowerCase() : normalized;
  }

  void _invalidateSelectionIndexes() {
    _selectionSource = null;
  }

  void _prunePathSelection() {
    final indexes = _indexByPath;
    final before = _selectedPaths.length;
    _selectedPaths.removeWhere((path) => !indexes.containsKey(_pathKey(path)));
    if (_focusedPath != null &&
        _externalFocusedFile == null &&
        !indexes.containsKey(_pathKey(_focusedPath!))) {
      _focusedPath = null;
    }
    _invalidateSelectionIndexes();
    if (_selectedPaths.length != before) _persistSelection();
  }

  bool get gridMode => _gridMode;
  bool get showCrcColumn => _showCrcColumn;
  bool get showRatioColumn => _showRatioColumn;
  int get selectedCount => selected.length;

  // ── 个性化设置（对应原型 data-* 属性） ──────────────────────
  bool _isDark = true;
  Accent _accent = Accent.indigo;
  bool _highContrast = false;
  bool _compactDensity = false;
  double _textScale = 1.0;
  bool _privacyMode = false;

  bool get isDark => _isDark;
  Accent get accent => _accent;
  bool get highContrast => _highContrast;
  bool get compactDensity => _compactDensity;
  double get textScale => _textScale;
  bool get privacyMode => _privacyMode;

  // ── 同步中心（真实后端生命周期由 SyncManager 管理） ───────────

  SyncCenterState _syncCenter = const SyncCenterState();

  SyncCenterState get syncCenter => _syncCenter;

  void _saveSyncCenter() {
    _lastSyncConfigJson = jsonEncode(_syncCenter.toJson());
    prefs.setString(
      PreferencesService.kSyncCenter,
      _lastSyncConfigJson,
    );
  }

  Future<void> configurePeerToPeer(String deviceName) async {
    final name = deviceName.trim();
    if (name.isEmpty) return;
    await _syncManager.configure(SyncMode.peerToPeer, deviceName: name);
    _saveSyncCenter();
    showToast('已保存无服务器 P2P 配置');
    notifyListeners();
  }

  Future<void> configureSeafile(String serverUrl, String username) async {
    final url = serverUrl.trim().replaceFirst(RegExp(r'/+$'), '');
    final user = username.trim();
    if (url.isEmpty || user.isEmpty) return;
    await _syncManager.configure(
      SyncMode.seafile,
      serverUrl: url,
      username: user,
    );
    _saveSyncCenter();
    showToast('已保存 Seafile 配置，请验证并连接');
    notifyListeners();
  }

  Future<void> clearSyncCenter() async {
    await _syncManager.clearCredentials();
    await _syncManager.configure(SyncMode.unconfigured);
    _saveSyncCenter();
    notifyListeners();
  }

  Future<void> connectSync({String? secret}) async {
    if (!syncSupported) {
      showToast('当前平台不支持本地文件夹同步，请使用桌面客户端');
      return;
    }
    await _syncManager.connect(secret: secret);
    if (_disposed) return;
    _saveSyncCenter();
    if (syncCenter.connected) {
      showToast('${syncCenter.modeLabel}已连接');
    } else if (syncCenter.lastError.isNotEmpty) {
      showToast(syncCenter.lastError);
    }
    notifyListeners();
  }

  Future<void> startSyncIfConfigured() async {
    if (!syncCenter.configured || !syncSupported || syncCenter.connected) {
      return;
    }
    await connectSync();
  }

  Future<void> disconnectSync() async {
    await _syncManager.disconnect();
    if (!_disposed) notifyListeners();
  }

  Future<void> refreshSync() => _syncManager.refresh();

  Future<void> addSyncDevice(String deviceId, {String? name}) =>
      _syncManager.addDevice(deviceId, name: name);

  Future<void> acceptSyncDevice(String deviceId) =>
      _syncManager.acceptPendingDevice(deviceId);

  Future<void> addSyncFolder(SyncFolderInput input) async {
    await _syncManager.addFolder(input);
    if (!_disposed) {
      _saveSyncCenter();
      notifyListeners();
    }
  }

  Future<void> setSyncFolderPaused(String folderId, bool paused) async {
    await _syncManager.setFolderPaused(folderId, paused);
    if (!_disposed) {
      _saveSyncCenter();
      notifyListeners();
    }
  }

  Future<void> cancelSyncTransfer(String transferId) =>
      _syncManager.cancelTransfer(transferId);

  Future<void> setSyncConflictPolicy(ConflictResolutionPolicy policy) async {
    await _syncManager.setConflictPolicy(policy);
    _saveSyncCenter();
    notifyListeners();
  }

  Future<void> resolveSyncConflict(
    SyncConflict conflict,
    ConflictResolutionPolicy policy,
  ) =>
      _syncManager.resolveConflict(conflict, policy);

  Future<void> resolveAllSyncConflicts(ConflictResolutionPolicy policy) =>
      _syncManager.resolveConflicts(policy);

  Future<List<SyncRepository>> listSyncRepositories() =>
      _syncManager.listRepositories();

  // ── 向导 ────────────────────────────────────────────────────
  String? _wizardTool;
  bool _wizardOpen = false;

  String? get wizardTool => _wizardTool;
  bool get wizardOpen => _wizardOpen;

  // ── 检查器侧栏 ──────────────────────────────────────────────

  /// 当前聚焦（检查器展示）的文件索引；null 表示未选中。
  String? _focusedPath;
  ArchiveFile? _externalFocusedFile;

  int? get focusedFile {
    final path = _focusedPath;
    return path == null ? null : _indexByPath[_pathKey(path)];
  }

  void focusFile(int? index, {bool revealInspector = true}) {
    if (index == null || index < 0 || index >= _files.length) {
      _focusedPath = null;
      _externalFocusedFile = null;
      notifyListeners();
      return;
    }
    focusArchiveFile(_files[index], revealInspector: revealInspector);
  }

  void focusArchiveFile(ArchiveFile file, {bool revealInspector = true}) {
    if (file.fullPath.isEmpty) return;
    _focusedPath = _pathKey(file.fullPath);
    _externalFocusedFile = _indexByPath.containsKey(_focusedPath) ? null : file;
    if (revealInspector &&
        focusedArchiveFile != null &&
        !_inspectorManuallyClosed &&
        !_inspectorOpen) {
      _inspectorOpen = true;
    }
    notifyListeners();
  }

  ArchiveFile? get focusedArchiveFile {
    final path = _focusedPath;
    if (path == null) return null;
    final index = _indexByPath[_pathKey(path)];
    if (index != null && index >= 0 && index < _files.length) {
      return _files[index];
    }
    return _externalFocusedFile != null &&
            _pathKey(_externalFocusedFile!.fullPath) == _pathKey(path)
        ? _externalFocusedFile
        : null;
  }

  /// 桌面端右侧文件预览/检查器是否展开。
  bool _inspectorOpen = true;

  /// 用户是否手动关闭过预览（手动关闭后不再因选中文件自动展开）。
  bool _inspectorManuallyClosed = false;

  /// 预览面板是否有可展示的内容（必须有聚焦的文件）。
  bool get inspectorHasContent => focusedArchiveFile != null;

  /// 实际是否显示预览面板：没有选中文件时一律折叠，避免空面板占宽。
  bool get inspectorEffectiveOpen => _inspectorOpen && inspectorHasContent;

  bool get inspectorOpen => _inspectorOpen;

  void closeInspector() {
    _inspectorManuallyClosed = true;
    if (!_inspectorOpen) return;
    _inspectorOpen = false;
    notifyListeners();
  }

  void openInspector() {
    _inspectorManuallyClosed = false;
    if (_inspectorOpen) return;
    _inspectorOpen = true;
    notifyListeners();
  }

  void toggleInspector() {
    if (_inspectorOpen) {
      closeInspector();
    } else {
      openInspector();
    }
  }

  // ── 全局覆盖层 ──────────────────────────────────────────────
  bool _paletteOpen = false;
  bool _noticeOpen = false;
  bool _lightboxOpen = false;
  String? _lightboxTitle;
  List<ArchiveFile> _lightboxItems = const [];
  int _lightboxIndex = -1;

  /// 灯箱预览的文件真实路径（为空表示仅标题，无实际图片）。
  String? _lightboxPath;

  /// 灯箱预览的文件扩展名（决定渲染方式）。
  String? _lightboxExt;
  String? _toastMessage;
  Timer? _toastTimer;

  bool get paletteOpen => _paletteOpen;
  bool get noticeOpen => _noticeOpen;
  bool get lightboxOpen => _lightboxOpen;
  String? get lightboxTitle => _lightboxTitle;

  /// 灯箱预览的文件真实路径。
  String? get lightboxPath => _lightboxPath;

  /// 灯箱预览的文件扩展名（小写，不含点）。
  String? get lightboxExt => _lightboxExt;
  int get lightboxIndex => _lightboxIndex;
  int get lightboxCount => _lightboxItems.length;
  bool get canPreviousLightbox => _lightboxIndex > 0;
  bool get canNextLightbox =>
      _lightboxIndex >= 0 && _lightboxIndex < _lightboxItems.length - 1;
  String? get toastMessage => _toastMessage;

  /// 显示全局 toast（原型 `toast(tone,action)`）。
  void showToast(String message,
      {Duration duration = const Duration(seconds: 2)}) {
    // 已销毁时直接丢弃：调用方可能持有一个过期的 AppState 引用
    // （例如异步任务完成后才回到 UI 层），此时弹 toast 无意义且会崩溃。
    if (_disposed) return;
    _toastTimer?.cancel();
    _toastMessage = message;
    notifyListeners();
    _toastTimer = Timer(duration, () {
      if (_disposed) return;
      _toastMessage = null;
      notifyListeners();
    });
  }

  // ══════════════════════════════════════════════════════════════
  //  派生统计
  // ══════════════════════════════════════════════════════════════

  /// 原型 `deriveStats()`：文件总数、压缩后体积、平均压缩率。
  Map<String, String> get stats {
    final total = _files.length;
    final packed = _files.fold<int>(0, (s, f) => s + f.packedBytes);
    final size = _files.fold<int>(0, (s, f) => s + f.sizeBytes);
    final ratio = size > 0 ? (packed * 100 / size).round() : 0;
    return {
      'files': '$total',
      'packed': fmtBytes(packed),
      'ratio': '$ratio%',
      'saved': fmtBytes(size - packed),
    };
  }

  /// 原型 `reclaimTotalMB()`：建议可回收总量。
  int get reclaimTotalMb =>
      _suggestions.where((s) => !s.applied).fold(0, (s, x) => s + x.gainMb);

  int get reclaimTotalBytes => _suggestions.where((s) => !s.applied).fold(0,
      (s, x) => s + (x.gainBytes > 0 ? x.gainBytes : x.gainMb * 1024 * 1024));

  /// 原型 `reclaimedMB()`：已回收总量。
  int get reclaimedMb => _reclaimLog.fold(0, (s, x) => s + x.mb);

  int get reclaimedBytes => _reclaimLog.fold(
      0, (s, x) => s + (x.bytes > 0 ? x.bytes : x.mb * 1024 * 1024));

  /// 原型 `unreadCount()`：未读通知数。
  int get unreadCount => _notices.where((n) => n.unread).length;

  int get runningTasks =>
      _tasks.where((t) => t.state == TaskState.running).length;

  // ══════════════════════════════════════════════════════════════
  //  写操作（全部经 commit 统一通知）
  // ══════════════════════════════════════════════════════════════

  void commit([VoidCallback? mutation]) {
    mutation?.call();
    notifyListeners();
  }

  void navigate(ViewKey v, {bool record = true}) {
    if (_currentView == v) return;
    _currentView = v;
    if (record) {
      // 截断前进历史
      if (_histAt < _history.length - 1) {
        _history.removeRange(_histAt + 1, _history.length);
      }
      _history.add(v);
      _histAt = _history.length - 1;
    }
    notifyListeners();
  }

  void navigateBack() {
    if (!canGoBack) return;
    _histAt--;
    _currentView = _history[_histAt];
    notifyListeners();
  }

  void navigateForward() {
    if (!canGoForward) return;
    _histAt++;
    _currentView = _history[_histAt];
    notifyListeners();
  }

  void toggleSelect(int index) {
    if (index < 0 || index >= _files.length) return;
    final path = _files[index].fullPath;
    if (path.isEmpty) return;
    if (!_selectedPaths.remove(path)) _selectedPaths.add(path);
    _invalidateSelectionIndexes();
    _persistSelection();
    notifyListeners();
  }

  void clearSelect() {
    _selectedPaths.clear();
    _invalidateSelectionIndexes();
    _persistSelection();
    notifyListeners();
  }

  void _clearPathSelectionAndFocus() {
    _selectedPaths.clear();
    _focusedPath = null;
    _externalFocusedFile = null;
    _invalidateSelectionIndexes();
    _persistSelection();
  }

  void _persistSelection() {
    prefs.setStringList(
      PreferencesService.kSelectedPaths,
      _selectedPaths.toList(),
    );
  }

  void toggleGridMode() {
    _gridMode = !_gridMode;
    prefs.setBool(PreferencesService.kGridMode, _gridMode);
    notifyListeners();
  }

  void setShowCrcColumn(bool value) {
    if (_showCrcColumn == value) return;
    _showCrcColumn = value;
    prefs.setBool(PreferencesService.kShowCrcColumn, value);
    notifyListeners();
  }

  void setShowRatioColumn(bool value) {
    if (_showRatioColumn == value) return;
    _showRatioColumn = value;
    prefs.setBool(PreferencesService.kShowRatioColumn, value);
    notifyListeners();
  }

  void toggleTheme() {
    _isDark = !_isDark;
    prefs.setBool(PreferencesService.kIsDark, _isDark);
    notifyListeners();
  }

  /// 显式设置明暗主题（偏好设置向导使用）。
  void setDark(bool dark) {
    if (_isDark == dark) return;
    _isDark = dark;
    prefs.setBool(PreferencesService.kIsDark, _isDark);
    notifyListeners();
  }

  /// 设置默认压缩级别（1–9，偏好设置向导使用）。
  void setDefaultLevel(int level) {
    final v = level.clamp(1, 9);
    if (_defaultLevel == v) return;
    _defaultLevel = v;
    prefs.setString(PreferencesService.kDefaultLevel, '$v');
    notifyListeners();
  }

  void setAccent(Accent a) {
    _accent = a;
    prefs.setString(PreferencesService.kAccent, a.name);
    notifyListeners();
  }

  void toggleContrast() {
    _highContrast = !_highContrast;
    prefs.setBool(PreferencesService.kHighContrast, _highContrast);
    notifyListeners();
  }

  void setDensity(bool compact) {
    _compactDensity = compact;
    prefs.setBool(PreferencesService.kCompactDensity, _compactDensity);
    notifyListeners();
  }

  void setTextScale(double s) {
    _textScale = s;
    prefs.setDouble(PreferencesService.kTextScale, _textScale);
    notifyListeners();
  }

  void togglePrivacy() {
    _privacyMode = !_privacyMode;
    prefs.setBool(PreferencesService.kPrivacyMode, _privacyMode);
    notifyListeners();
  }

  /// 打开同步中心。内核未接入时不伪造同步结果。
  void syncNow() {
    navigate(ViewKey.sync);
    pushNotice(
      'wifi',
      '同步中心',
      _syncCenter.configured
          ? '配置已保存；连接状态：${_syncCenter.connectionLabel}'
          : '请选择无服务器 P2P 或 Seafile 模式',
      'sync',
    );
    notifyListeners();
  }

  // ── 自建服务器（BYOS） ──────────────────────────────────────

  /// 保存自建服务器配置与凭据。凭据只进系统密钥环/会话内存，不落 JSON。
  Future<void> saveRemoteServer(
    RemoteServerConfig config, {
    String? secret,
    String? accessKey,
    String? secretKey,
    OAuthTokens? tokens,
    String? clientSecret,
  }) async {
    await remoteRegistry.save(
      config,
      secret: secret,
      accessKey: accessKey,
      secretKey: secretKey,
      tokens: tokens,
      clientSecret: clientSecret,
    );
    notifyListeners();
  }

  Future<void> removeRemoteServer(String id) async {
    await remoteRegistry.remove(id);
    notifyListeners();
  }

  /// 上传归档到自建服务器并生成链接（失败原因逐阶段返回）。
  Future<RemoteQuery<RemoteShare?>> uploadToRemote({
    required String serverId,
    required String localPath,
    required String remoteName,
    bool generateShare = true,
    void Function(int done, int total)? onProgress,
  }) =>
      remoteUpload.uploadAndShare(
        serverId: serverId,
        localPath: localPath,
        remoteName: remoteName,
        generateShare: generateShare,
        onProgress: onProgress,
      );

  void openWizard(String tool, {List<String> initialPaths = const []}) {
    if (initialPaths.isNotEmpty) _pendingWizardPaths = initialPaths;
    _wizardTool = tool;
    _wizardOpen = true;
    notifyListeners();
  }

  void closeWizard() {
    _wizardOpen = false;
    _wizardTool = null;
    notifyListeners();
  }

  void openPalette() {
    _paletteOpen = true;
    notifyListeners();
  }

  void closePalette() {
    _paletteOpen = false;
    notifyListeners();
  }

  void toggleNoticePanel() {
    _noticeOpen = !_noticeOpen;
    if (_noticeOpen) {
      for (final n in _notices) {
        n.unread = false;
      }
    }
    notifyListeners();
  }

  /// 打开灯箱预览。
  ///
  /// [title] 为展示标题；[path] 为真实磁盘路径（可空——为空时只显示标题与占位图）。
  void openLightbox(
    String title, {
    String? path,
    List<ArchiveFile>? candidates,
  }) {
    final source = (candidates ?? _files)
        .where(
          (file) => file.kind != 'directory' && file.fullPath.isNotEmpty,
        )
        .toList();
    ArchiveFile? current;
    for (final file in candidates ?? _files) {
      if (file.fullPath == path) {
        current = file;
        break;
      }
    }
    final items = <ArchiveFile>[];
    if (current != null) {
      items.addAll(source.where((file) => file.kind == current!.kind));
      final at = items.indexWhere((file) => file.fullPath == current!.fullPath);
      if (at < 0) {
        items.add(current);
      }
      _lightboxIndex = items.indexWhere(
        (file) => file.fullPath == current!.fullPath,
      );
    } else if (path != null && path.isNotEmpty) {
      _lightboxIndex = -1;
    }
    _lightboxItems = List.unmodifiable(items);
    if (current != null) focusArchiveFile(current, revealInspector: false);
    _lightboxTitle = title;
    _lightboxPath = path;
    _lightboxExt = path == null || path.isEmpty
        ? null
        : path.split('.').last.toLowerCase();
    _lightboxOpen = true;
    // 打开即记录到「最近文件」，首页展示的才是真实打开历史
    if (path != null && path.isNotEmpty) pushRecentFile(path);
    notifyListeners();
  }

  void navigateLightbox(int delta) {
    final next = _lightboxIndex + delta;
    if (!_lightboxOpen || next < 0 || next >= _lightboxItems.length) return;
    final file = _lightboxItems[next];
    _lightboxIndex = next;
    _lightboxTitle = file.fullName;
    _lightboxPath = file.fullPath;
    focusArchiveFile(file, revealInspector: false);
    final dot = file.fullName.lastIndexOf('.');
    _lightboxExt =
        dot < 0 ? null : file.fullName.substring(dot + 1).toLowerCase();
    pushRecentFile(file.fullPath);
    notifyListeners();
  }

  void closeLightbox() {
    _lightboxOpen = false;
    _lightboxItems = const [];
    _lightboxIndex = -1;
    _lightboxPath = null;
    _lightboxExt = null;
    notifyListeners();
  }

  /// 原型 `pushNotice()`。
  void pushNotice(String icon, String title, String sub, String view) {
    _notices.insert(
      0,
      Notice(icon: icon, title: title, sub: sub, time: '刚刚', view: view),
    );
    notifyListeners();
  }

  /// 应用建议：有真实路径时把文件真正移动到回收站，否则仅记台账。
  Future<void> applySuggestion(int i) async {
    if (i < 0 || i >= _suggestions.length) return;
    final s = _suggestions[i];
    if (s.applied) return;

    // 真实执行：移动文件到 XDG 回收站
    if (s.isActionable) {
      final moved = await _moveToTrashStats(s.paths);
      if (moved.count == 0) {
        pushNotice('alert', '回收失败', '未能移动任何文件：${s.title}', 'insights');
        return;
      }
      s.applied = true;
      _reclaimLog.insert(
        0,
        ReclaimRecord(
          title: s.title,
          gain: fmtBytes(moved.bytes),
          mb: moved.bytes ~/ (1024 * 1024),
          bytes: moved.bytes,
          count: moved.count,
        ),
      );
      _persistReclaimLog();
      pushNotice('check', '已回收 ${fmtBytes(moved.bytes)}',
          '${s.title} · ${moved.count} 个文件', 'insights');
      notifyListeners();
      // 重新扫描当前目录，刷新建议
      await refreshSuggestions();
      return;
    }

    // 无可执行路径的建议：不执行任何操作，也不伪造回收台账
    pushNotice('alert', '无法执行', '「${s.title}」未关联可处理的文件', 'insights');
  }

  /// 把一组文件移动到回收站，返回成功数量。
  Future<int> moveToTrash(List<String> paths) async {
    return (await _moveToTrashStats(paths)).count;
  }

  Future<({int count, int bytes})> _moveToTrashStats(
    List<String> paths,
  ) async {
    var count = 0;
    var bytes = 0;
    for (final path in paths) {
      var size = 0;
      try {
        size = await FileProbeFactory.instance.size(path);
      } catch (_) {
        size = 0;
      }
      final ok = await TrashEntry.moveToTrash(path);
      if (ok != null) {
        count++;
        bytes += size;
      }
    }
    return (count: count, bytes: bytes);
  }

  // ── 后台文件监控 ──────────────────────────────────────────────

  /// 目录监控器（惰性创建）。
  DirectoryWatcher? _watcher;

  /// 目录监控器实例。
  DirectoryWatcher get watcher => _watcher ??= (WatcherFactory.create()
    ..onChanged = _onWatchChanged
    ..onError = (e) => pushNotice('alert', '监控异常', '$e', 'browse'));

  /// 当前平台是否支持文件监控。
  bool get watchSupported => WatcherFactory.isSupported;

  /// 启动监控指定目录。
  void startWatching(String dir) {
    if (dir.isEmpty) return;
    if (watcher.watch(dir)) {
      addWatchPath(dir);
      setWatchEnabled(true);
    }
  }

  /// 停止监控。
  void stopWatching() {
    _watcher?.stopAll();
    setWatchEnabled(false);
  }

  /// 监控事件回调：刷新当前目录并推送通知。
  Future<void> _onWatchChanged(List<WatchEvent> events) async {
    if (events.isEmpty) return;

    // 变化的是当前浏览目录 → 刷新列表
    final touched = events.any((e) => e.path.startsWith(currentDir));
    if (touched) {
      await scanRealDirectory(currentDir);
    }

    final kind = events.first.type;
    final label = switch (kind) {
      'created' => '新增',
      'deleted' => '删除',
      _ => '修改',
    };
    pushNotice(
      'info',
      '检测到文件$label',
      '${events.length} 项变化 · ${events.first.path.split('/').last}',
      'browse',
    );
  }

  // ── 密码本 ────────────────────────────────────────────────────

  /// 密码本服务。
  final VaultService vault = const VaultService();

  /// 密码本是否可用（系统密钥环存在）。
  bool get vaultAvailable => VaultService.isAvailable;

  /// 已保存的密码条目。
  List<VaultEntry> _vaultEntries = const [];

  /// 密码本条目列表。
  List<VaultEntry> get vaultEntries => List.unmodifiable(_vaultEntries);

  /// 保存一条归档密码到系统密钥环。
  Future<bool> saveVaultEntry(String target, String password,
      {String note = ''}) async {
    final ok = await vault.save(target, password, note: note);
    if (ok) {
      _vaultEntries = await vault.list();
      notifyListeners();
    }
    return ok;
  }

  /// 读取一条已保存的密码。
  Future<String?> lookupVaultEntry(String target) => vault.lookup(target);

  /// 删除一条已保存的密码。
  Future<bool> removeVaultEntry(String target) async {
    final ok = await vault.remove(target);
    _vaultEntries = await vault.list();
    notifyListeners();
    return ok;
  }

  /// 刷新密码本列表。
  Future<void> refreshVault() async {
    _vaultEntries = await vault.list();
    if (mounted) notifyListeners();
  }

  /// 扫描真实目录并刷新建议列表。
  ///
  /// 无发现问题时如实返回空列表（UI 显示「未发现可优化项」），
  /// 不用种子建议冒充真实扫描结果。
  Future<void> refreshSuggestions() async {
    final list = await RecycleScanner.scan(currentDir);
    if (!mounted) return;
    _suggestions = list;
    notifyListeners();
  }

  /// 基于当前文件列表生成智能洞察（纯元数据，不联网、不读文件内容）。
  /// 与回收建议合并展示；执行动作仍复用原来的确认与回收站链路。
  Future<void> refreshAiSuggestions() async {
    if (!mounted) return;
    final generated = AiAnalyzer.analyze(_files);
    final keys = _suggestions.map((s) => '${s.kind}-${s.title}').toSet();
    for (final s in generated) {
      final key = '${s.kind}-${s.title}';
      if (keys.add(key)) _suggestions.add(s);
    }
    notifyListeners();
  }

  List<ArchiveEntry> _archiveInsightEntries = const [];
  String? _archiveInsightError;
  bool _archiveInsightsLoading = false;

  /// 当前文件列表中的归档内部条目（跨归档汇总）。
  List<ArchiveEntry> get archiveInsightEntries =>
      List.unmodifiable(_archiveInsightEntries);

  String? get archiveInsightError => _archiveInsightError;
  bool get archiveInsightsLoading => _archiveInsightsLoading;

  /// 读取当前列表中所有归档的真实内部目录。
  Future<void> refreshArchiveInsights() async {
    if (_archiveInsightsLoading) return;
    final archivesByPath = <String, ArchiveFile>{
      for (final f
          in _files.where((f) => f.kind == 'archive' && f.fullPath.isNotEmpty))
        f.fullPath: f,
    };
    for (final discovered in await _discoverArchives(currentDir, 0)) {
      archivesByPath.putIfAbsent(discovered.fullPath, () => discovered);
    }
    final archives = archivesByPath.values
        .where((f) => f.kind == 'archive' && f.fullPath.isNotEmpty)
        .toList();
    _archiveInsightsLoading = true;
    _archiveInsightError = null;
    notifyListeners();

    final entries = <ArchiveEntry>[];
    final failures = <String>[];
    for (final archive in archives) {
      final result = await service.listInsideChecked(archive.fullPath);
      if (result.failed) {
        failures.add('${archive.fullName}: ${result.error}');
        continue;
      }
      for (final entry in result.data) {
        entries.add(ArchiveEntry(
          path: '${archive.fullPath}::${entry.path}',
          name: entry.name,
          size: entry.size,
          packedSize: entry.packedSize,
          crc: entry.crc,
          modified: entry.modified,
          isDirectory: entry.isDirectory,
          attributes: entry.attributes,
        ));
      }
    }
    if (!mounted) return;
    _archiveInsightEntries = entries;
    _archiveInsightError = failures.isEmpty ? null : failures.take(3).join('；');
    _archiveInsightsLoading = false;
    notifyListeners();
  }

  static const _archiveExtensions = {
    '7z',
    'zip',
    'rar',
    'tar',
    'gz',
    'tgz',
    'bz2',
    'xz',
    'zst',
    'lzma',
    'iso',
    'cab',
    'lzh',
    'arj',
    'cpio',
    'rpm',
    'deb',
    'wim',
  };

  Future<List<ArchiveFile>> _discoverArchives(String dir, int depth) async {
    if (depth > 3 || dir.isEmpty) return const [];
    final entries = await DirReaderFactory.instance.list(dir);
    final out = <ArchiveFile>[];
    for (final entry in entries) {
      if (entry.isDirectory) {
        out.addAll(await _discoverArchives(entry.path, depth + 1));
        continue;
      }
      final dot = entry.name.lastIndexOf('.');
      if (dot < 0) continue;
      final ext = entry.name.substring(dot + 1).toLowerCase();
      if (!_archiveExtensions.contains(ext)) continue;
      out.add(ArchiveFile(
        name: entry.name.substring(0, dot),
        ext: ext,
        size: AppStateBytes.format(entry.size),
        packed: AppStateBytes.format(entry.size),
        ratio: 0,
        type: '归档',
        date: '',
        crc: '—',
        kind: 'archive',
        path: dir,
        color: const Color(0xFF5B6CFF),
        sizeBytes: entry.size,
        packedBytes: entry.size,
        fullPath: entry.path,
      ));
    }
    return out;
  }

  /// 在归档内部移除指定条目，生成新的去重副本，原归档保持不变。
  Future<bool> deduplicateArchive(
    String archivePath,
    List<String> entryPaths,
  ) async {
    if (archivePath.isEmpty || entryPaths.isEmpty) return false;
    final norm = archivePath.replaceAll('\\', '/');
    final slash = norm.lastIndexOf('/');
    final dir = slash > 0 ? norm.substring(0, slash) : '.';
    final name = slash >= 0 ? norm.substring(slash + 1) : norm;
    final dot = name.lastIndexOf('.');
    final stem = dot > 0 ? name.substring(0, dot) : name;
    final ext = dot > 0 ? name.substring(dot + 1) : '7z';
    final output = '$dir/${stem}_dedup.$ext';
    final result = await service.removeEntries(
      archivePath: archivePath,
      entryPaths: entryPaths,
      outputPath: output,
    );
    if (!result.success) {
      pushNotice('alert', '去重副本失败', result.message, 'insights');
      return false;
    }
    pushNotice('check', '去重副本已生成', result.message, 'insights');
    await scanRealDirectory(currentDir);
    await refreshArchiveInsights();
    return true;
  }

  /// 回收站内容（真实读取 XDG Trash）。
  Future<List<TrashItem>> listTrash() => TrashEntry.list();

  /// 从回收站还原一个条目。
  Future<bool> restoreFromTrash(TrashItem item) async {
    final ok = await TrashEntry.restore(item.trashPath);
    if (ok != null) {
      pushNotice('check', '已还原', item.name, 'insights');
      await refreshSuggestions();
    }
    return ok != null;
  }

  /// 手动还原无签名的旧条目到指定目录（用户显式选择目标）。
  Future<bool> restoreFromTrashTo(TrashItem item, String targetDir) async {
    final ok = await TrashEntry.restoreTo(item.trashPath, targetDir);
    if (ok != null) {
      pushNotice('check', '已还原', item.name, 'insights');
      await refreshSuggestions();
    }
    return ok != null;
  }

  /// 从回收站彻底删除一个条目。
  Future<bool> purgeFromTrash(TrashItem item) async {
    final ok = await TrashEntry.purge(item.trashPath);
    if (ok) await refreshSuggestions();
    return ok;
  }

  /// 清空回收站。
  Future<int> emptyTrash() async {
    final n = await TrashEntry.empty();
    if (n > 0) {
      pushNotice('check', '已清空回收站', '移除 $n 个文件', 'insights');
      await refreshSuggestions();
    }
    return n;
  }

  /// 一次性应用全部「可执行」建议（真正移动到回收站）。
  ///
  /// 只统计真实移动成功的体积与文件数；无可执行路径的建议被跳过，
  /// 不写入任何伪造台账。
  Future<void> reclaimAll() async {
    var totalBytes = 0;
    var movedCount = 0;

    for (final s in _suggestions) {
      if (s.applied || !s.isActionable) continue;
      final moved = await _moveToTrashStats(s.paths);
      if (moved.count == 0) continue;

      s.applied = true;
      movedCount += moved.count;
      totalBytes += moved.bytes;
      _reclaimLog.insert(
        0,
        ReclaimRecord(
          title: s.title,
          gain: fmtBytes(moved.bytes),
          mb: moved.bytes ~/ (1024 * 1024),
          bytes: moved.bytes,
          count: moved.count,
        ),
      );
    }

    if (movedCount > 0) {
      _persistReclaimLog();
      pushNotice(
        'check',
        '已回收 ${fmtBytes(totalBytes)}',
        '移动 $movedCount 个文件到回收站',
        'insights',
      );
    } else {
      pushNotice('alert', '无可执行项', '当前没有关联真实文件的优化建议', 'insights');
    }
    notifyListeners();
    if (movedCount > 0) await refreshSuggestions();
  }

  /// 暂停/继续任务。
  ///
  /// 真实归档任务必须由后端成功挂起/恢复系统进程后才改变 UI 状态；
  /// 不支持进程控制的后端会保持原状态并明确提示。
  Future<void> toggleTask(String id) async {
    ArcTask? task;
    for (final t in _tasks) {
      if (t.id == id) {
        task = t;
        break;
      }
    }
    if (task == null ||
        task.state == TaskState.done ||
        task.state == TaskState.failed ||
        task.state == TaskState.cancelled) {
      return;
    }

    if (task.op == 'archiveIngest') {
      pushNotice('alert', '暂不支持暂停', '归档入库可取消，但为保证包完整性不支持中途暂停', 'tasks');
      return;
    }

    // 原型演示任务没有真实进程，仍按内存状态暂停。
    if (!task.hasRealTarget) {
      task.state =
          task.state == TaskState.paused ? TaskState.running : TaskState.paused;
      notifyListeners();
      return;
    }

    final pausing = task.state != TaskState.paused;
    final ok = pausing
        ? await service.pauseTask(task.id)
        : await service.resumeTask(task.id);
    if (!ok) {
      pushNotice(
        'alert',
        pausing ? '无法暂停' : '无法继续',
        service.supportsTaskControl
            ? '归档进程可能已结束，任务状态未改变'
            : '当前归档后端不支持进程暂停，任务仍在运行',
        'tasks',
      );
      return;
    }

    // 进程可能在控制调用返回前刚好完成；完成态不能被一个滞后的
    // “继续”操作重新改写为 running。
    if (task.state == TaskState.done || task.state == TaskState.failed) return;
    task.state = pausing ? TaskState.paused : TaskState.running;
    task.why = pausing ? '已暂停（进程已挂起）' : '正在继续';
    notifyListeners();
  }

  /// 取消任务并终止真实子进程。
  Future<bool> cancelTask(String id) async {
    ArcTask? task;
    for (final t in _tasks) {
      if (t.id == id) {
        task = t;
        break;
      }
    }
    if (task == null ||
        task.state == TaskState.done ||
        task.state == TaskState.failed ||
        task.state == TaskState.cancelled) {
      return false;
    }

    task.state = TaskState.cancelled;
    task.why = '正在取消';
    task.eta = '正在停止';
    task.speed = '—';
    notifyListeners();

    if (task.hasRealTarget) {
      if (task.op == 'archiveIngest') {
        archivePlatform.cancel(task.id);
      } else {
        await service.cancelTask(task.id);
      }
    }
    task.why = '用户已取消';
    task.eta = '已取消';
    notifyListeners();
    return true;
  }

  /// 记录一条任务历史（真实执行结束后调用）。
  void _recordHistory(String name, String sub, {required bool ok}) {
    final now = DateTime.now();
    final hh = now.hour.toString().padLeft(2, '0');
    final mm = now.minute.toString().padLeft(2, '0');
    _taskHistory.insert(
      0,
      TaskHistoryEntry(
        name: name,
        sub: sub,
        at: '$hh:$mm',
        ok: ok,
      ),
    );
    if (_taskHistory.length > _taskHistoryCap) {
      _taskHistory.removeRange(_taskHistoryCap, _taskHistory.length);
    }
    _persistTaskHistory();
  }

  /// 原型 `clearDoneTasks()`。
  void clearDoneTasks() {
    _tasks.removeWhere(
      (t) =>
          t.state == TaskState.done ||
          t.state == TaskState.failed ||
          t.state == TaskState.cancelled,
    );
    notifyListeners();
  }

  /// 原型 `addTask()`：创建任务并入队。
  ArcTask addTask({
    required String name,
    required String sub,
    required Color color,
    int total = 0,
    bool silent = false,
    // 真实执行参数：提供后该任务会调用归档后端实际执行
    String? op,
    String? source,
    String? output,
    String? format,
    int level = 6,
    String? password,
    List<String> sources = const [],
    bool encryptContent = false,
    bool encryptNames = false,
    int? volumeSize,
    int? threads,
    bool preservePosixMeta = false,
    bool keepStructure = true,
    bool createSubFolder = true,
    bool skipExisting = false,
    bool batchClassify = false,
    OverwritePolicy overwrite = OverwritePolicy.ask,
    TarNameConflictPolicy tarNameConflict = TarNameConflictPolicy.reject,
    int stripComponents = 0,
    int inputBytes = 0,
  }) {
    final id = 't${DateTime.now().microsecondsSinceEpoch}';
    final task = ArcTask(
      id: id,
      name: name,
      sub: sub,
      color: color,
      state: TaskState.running,
      pct: 0,
      speed: '—',
      eta: '计算中',
      chart: [],
      total: total,
      op: op,
      source: source,
      output: output,
      format: format,
      level: level,
      password: password,
      sources: sources,
      encryptContent: encryptContent,
      encryptNames: encryptNames,
      volumeSize: volumeSize,
      threads: threads,
      preservePosixMeta: preservePosixMeta,
      keepStructure: keepStructure,
      createSubFolder: createSubFolder,
      skipExisting: skipExisting,
      batchClassify: batchClassify,
      overwrite: overwrite,
      tarNameConflict: tarNameConflict,
      stripComponents: stripComponents,
      inputBytes: inputBytes,
    );
    _tasks.insert(0, task);
    if (!silent) {
      pushNotice('archive', '任务已创建', name, 'tasks');
    }
    notifyListeners();
    return task;
  }

  /// 原型 `runTask()`：定时推进进度并刷新速率曲线。
  ///
  /// [onDone] 在任务完成时回调，用于落地结果（写入文件列表）。
  /// 运行任务。
  ///
  /// - 任务带真实执行参数（[ArcTask.hasRealTarget]）→ 调用归档后端真实执行，
  ///   进度按阶段推进（0% → 30% 执行中 → 100% 完成）。
  /// - 否则按原型行为做模拟进度（用于演示数据）。
  void runTask(
    ArcTask task, {
    Duration tick = const Duration(milliseconds: 220),
    void Function(ArcTask task)? onDone,
  }) {
    if (task.state == TaskState.done ||
        task.state == TaskState.failed ||
        task.state == TaskState.cancelled) {
      return;
    }

    if (task.hasRealTarget) {
      _runRealBackendTask(task, onDone);
      return;
    }

    Timer.periodic(tick, (t) {
      if (task.state == TaskState.done) {
        t.cancel();
        return;
      }
      if (task.state == TaskState.cancelled) {
        t.cancel();
        onDone?.call(task);
        return;
      }
      if (task.state == TaskState.paused) return;

      final step = 0.9 + (task.total * 0.12).clamp(0, 3.0);
      task.pct = (task.pct + step).clamp(0, 100);
      task.doneN =
          '${(task.total * task.pct / 100).round()} / ${task.total} 个文件';
      task.speed = '${(120 + task.pct * 1.4).round()} MB/s';
      final remain = ((100 - task.pct) / 100 * 90).round();
      task.eta = remain > 0 ? '$remain 秒' : '即将完成';
      task.chart = [...task.chart, task.pct];
      if (task.chart.length > 24) task.chart.removeAt(0);

      if (task.pct >= 100) {
        task.state = TaskState.done;
        task.eta = '已完成';
        task.speed = '—';
        task.why = '任务已完成';
        t.cancel();
        onDone?.call(task);
      }
      notifyListeners();
    });
  }

  /// 真实执行任务：调用归档后端。
  Future<void> _runRealBackendTask(
    ArcTask task,
    void Function(ArcTask task)? onDone,
  ) async {
    if (task.op == 'archiveIngest') {
      await _runArchiveIngestTask(task, onDone);
      return;
    }
    task.state = TaskState.running;
    task.pct = 8;
    task.why = '正在调用归档后端…';
    task.curFile = task.source ?? '';
    task.speed = '—';
    task.eta = '执行中';
    task.chart = [...task.chart, task.pct];
    notifyListeners();

    final sw = Stopwatch()..start();
    final outputExistedBefore = task.op == 'compress' &&
        task.output != null &&
        task.output!.isNotEmpty &&
        File(task.output!).existsSync();

    // ── 真实进度回调：把引擎解析出的百分比/当前文件回写到任务 ──
    void onProgress(ArchiveProgressInfo info) {
      if (!mounted) return;
      task.pct = info.percent.toDouble();
      if (info.currentFile.isNotEmpty) {
        task.curFile = info.currentFile;
      }
      task.doneN = info.totalBytes > 0
          ? '${AppStateBytes.format(info.processedBytes)} / '
              '${AppStateBytes.format(info.totalBytes)}'
          : '${info.percent}%';
      // 速度与剩余时间由已处理字节与耗时推算
      if (info.processedBytes > 0) {
        final secs = sw.elapsedMilliseconds / 1000;
        if (secs > 0.05) {
          final bytesPerSec = info.processedBytes / secs;
          task.speed = '${AppStateBytes.format(bytesPerSec.round())}/s';
          if (info.totalBytes > 0 && bytesPerSec > 0) {
            final remain =
                ((info.totalBytes - info.processedBytes) / bytesPerSec).round();
            task.eta = remain > 0 ? '$remain 秒' : '即将完成';
          }
        }
      }
      task.chart = [...task.chart, info.percent.toDouble()];
      if (task.chart.length > 24) task.chart.removeAt(0);
      notifyListeners();
    }

    ArchiveResult result;
    try {
      switch (task.op) {
        case 'compress':
          result = await service.compress(
            inputs: task.sources.isNotEmpty ? task.sources : [task.source!],
            outputPath: task.output ?? 'archive.7z',
            format: task.format ?? '7z',
            level: task.level,
            password: task.password,
            encryptContent: task.encryptContent,
            encryptNames: task.encryptNames,
            volumeSize: task.volumeSize,
            taskId: task.id,
            speedLimit: speedLimit,
            memoryLimitMb:
                compressionMemoryLimitMb == 0 ? null : compressionMemoryLimitMb,
            threads: task.threads ??
                (compressionThreads == 0 ? null : compressionThreads),
            preservePosixMeta: task.preservePosixMeta,
            tarNameConflict: task.tarNameConflict,
            onProgress: onProgress,
          );
        case 'extract':
          result = await service.extract(
            archivePath: task.source!,
            outputDir: task.output ?? '.',
            password: task.password,
            keepStructure: task.keepStructure,
            createSubFolder: task.createSubFolder,
            overwrite: task.overwrite,
            taskId: task.id,
            speedLimit: speedLimit,
            stripComponents: task.stripComponents,
            onProgress: onProgress,
          );
        case 'extractBatch':
          result = await _runBatchExtract(task, onProgress: onProgress);
        case 'repair':
          result = await service.repair(
            archivePath: task.source!,
            outputDir: task.output ?? './recovered',
            password: task.password,
            keepStructure: task.keepStructure,
            taskId: task.id,
            speedLimit: speedLimit,
            onProgress: onProgress,
          );
        default:
          result = await service.test(
            task.source!,
            password: task.password,
            taskId: task.id,
            speedLimit: speedLimit,
          );
      }
    } catch (e) {
      result = ArchiveResult(success: false, message: '执行异常：$e');
    }
    sw.stop();

    if (!mounted) return;

    if (task.state == TaskState.cancelled) {
      if (task.op == 'compress' &&
          !outputExistedBefore &&
          task.output != null &&
          task.output!.isNotEmpty) {
        try {
          final partial = File(task.output!);
          if (await partial.exists()) await partial.delete();
        } catch (_) {}
      }
      task.pct = task.pct.clamp(0, 99);
      task.why = '用户已取消';
      task.eta = '已取消';
      task.speed = '—';
      _recordHistory(task.name, task.sub, ok: false);
      notifyListeners();
      onDone?.call(task);
      return;
    }

    if (result.success) {
      task.state = TaskState.done;
      task.why = '用时 ${sw.elapsedMilliseconds} ms';
      task.resultNote = result.message;
      task.pct = 100;
      task.chart = [...task.chart, 100];
      if (task.chart.length > 24) task.chart.removeAt(0);
      task.doneN = result.partial ? '部分恢复' : '已完成';
      task.speed = '—';
      task.eta = result.partial ? '部分完成' : '已完成';

      if (task.op == 'compress') {
        // 压缩产物：记录输出归档与真实压缩比
        if (task.volumeSize != null && task.volumeSize! > 0) {
          final volumes = await _findVolumeOutputs(task.output);
          if (volumes.isNotEmpty) {
            task.resultPath = volumes.first.path;
            task.resultBytes = volumes.fold<int>(
              0,
              (sum, e) => sum + e.size,
            );
            task.resultNote =
                '已生成 ${volumes.length} 个分卷，首个为 ${volumes.first.name}';
          } else {
            task.resultPath = task.output;
            task.resultBytes = await _fileSizeOf(task.output);
          }
        } else {
          task.resultPath = task.output;
          task.resultBytes = await _fileSizeOf(task.output);
        }
        task.resultRatio = _ratioOf(task.resultBytes, task.inputBytes);
        final resultFile = _archiveFileFromResult(task);
        if (resultFile != null) {
          taskDone(task, resultFile);
          // 揭示只等目录列举；回收建议已在 scanRealDirectory 内后台化，
          // 全量哈希判重不再阻塞任务完成链路。
          await revealFileInBrowser(
            resultFile.fullPath,
            preferred: resultFile,
          );
        }
      } else {
        // 解压 / 校验的输出是目录，没有可入列的归档产物，
        // 也不该拿目录大小去算「压缩率」。
        task.resultPath =
            task.op == 'repair' ? result.repairedArchivePath : task.output;
        task.resultBytes = null;
        task.resultRatio = null;
      }
      if (!mounted) return;
      _recordHistory(task.name, task.sub, ok: !result.partial);
      pushNotice(
        result.partial ? 'alert' : 'check',
        result.partial ? '部分完成' : '任务完成',
        '${task.name} · ${result.message}',
        'tasks',
      );
    } else {
      // 失败：保留已完成的进度，不再伪装成 100%
      task.state = TaskState.failed;
      task.why = result.message;
      task.doneN = '未完成';
      task.speed = '—';
      task.eta = '已中止';
      _recordHistory(task.name, task.sub, ok: false);
      pushNotice('alert', '任务失败', '${task.name} · ${result.message}', 'tasks');
    }
    if (!mounted) return;
    notifyListeners();
    onDone?.call(task);
  }

  /// 批量解压：逐个解压所选归档，各自输出到同名子目录。
  ///
  /// 任一归档失败不影响其余归档；只要有一个失败，整体标记为失败，
  /// 但消息里给出真实的成功/失败数量，避免「部分成功」被当成完全成功。
  Future<ArchiveResult> _runBatchExtract(
    ArcTask task, {
    ArchiveProgress? onProgress,
  }) async {
    final archives = task.sources.isNotEmpty
        ? task.sources
        : (task.source != null ? <String>[task.source!] : const <String>[]);
    if (archives.isEmpty) {
      return const ArchiveResult(success: false, message: '没有可解压的归档');
    }

    final root = (task.output ?? '').isNotEmpty ? task.output! : '.';
    final total = archives.length;
    final failures = <String>[];
    var ok = 0;
    var skipped = 0;
    var skippedFiles = 0;
    var classifiedFiles = 0;
    final touchedCategories = <String>{};

    for (var i = 0; i < total; i++) {
      if (task.state == TaskState.cancelled) break;
      final arc = archives[i];
      final name = _baseNameOf(arc);
      task.curFile = name;
      task.why = '正在解压 ${i + 1}/$total';
      task.doneN = '${i + 1} / $total';
      notifyListeners();

      final stem = archiveStemOf(name);
      final sub = task.createSubFolder ? stem : '';
      final normalDir = sub.isEmpty ? root : '$root/$sub';
      Directory? staging;
      final dir = task.batchClassify
          ? (staging = Directory(
              '$root/.a7batch-${DateTime.now().microsecondsSinceEpoch}-$i',
            )..createSync(recursive: true))
              .path
          : normalDir;

      // 「跳过已存在」：输出目录已存在且非空时不再重复解压
      if (!task.batchClassify &&
          task.skipExisting &&
          await _dirHasContent(dir)) {
        skipped++;
        task.curFile = name;
        task.why = '已跳过（输出目录已存在）';
        task.doneN = '${i + 1} / $total';
        notifyListeners();
        continue;
      }

      final ArchiveResult r;
      try {
        r = await service.extract(
          archivePath: arc,
          outputDir: dir,
          password: task.password,
          keepStructure: task.keepStructure,
          createSubFolder: false,
          overwrite: task.overwrite,
          taskId: task.id,
          speedLimit: speedLimit,
          onProgress: onProgress == null
              ? null
              : (info) {
                  // 把单归档进度映射到整体进度区间
                  final extractionMax = task.batchClassify ? 90.0 : 100.0;
                  final span = extractionMax / total;
                  final overall = i * span + info.percent * span / 100;
                  onProgress(ArchiveProgressInfo(
                    percent: overall.round().clamp(0, 100),
                    currentFile: name,
                    processedBytes: info.processedBytes,
                    totalBytes: info.totalBytes,
                    phase: info.phase,
                  ));
                },
        );
      } catch (e) {
        final failedStage = staging;
        if (failedStage != null) {
          try {
            await failedStage.delete(recursive: true);
          } catch (_) {}
        }
        failures.add('$name：$e');
        continue;
      }

      if (r.success && task.batchClassify) {
        try {
          final classified = await _classifyBatchTree(
            staging: staging!,
            root: root,
            archiveStem: stem,
            overwrite: task.overwrite,
            skipExisting: task.skipExisting,
            isCancelled: () => task.state == TaskState.cancelled,
            onProgress: (path, moved, skipped) {
              task.curFile = path;
              task.why = '正在分类 · 已移动 $moved 个文件'
                  '${skipped > 0 ? '，跳过 $skipped 个' : ''}';
              notifyListeners();
            },
          );
          classifiedFiles += classified.moved;
          skippedFiles += classified.skipped;
          touchedCategories.addAll(classified.categories);
          ok++;
          if (task.batchClassify && onProgress != null) {
            final completed = ((i + 1) * 100 / total).round().clamp(0, 99);
            onProgress(ArchiveProgressInfo(
              percent: completed,
              currentFile: name,
              totalBytes: 0,
              phase: '分类完成',
            ));
          }
        } catch (e) {
          failures.add('$name：分类失败：$e');
        } finally {
          final classifiedStage = staging;
          if (classifiedStage != null) {
            try {
              await classifiedStage.delete(recursive: true);
            } catch (_) {}
          }
        }
      } else if (r.success) {
        ok++;
      } else {
        if (staging != null) {
          try {
            await staging.delete(recursive: true);
          } catch (_) {}
        }
        failures.add('$name：${r.message}');
      }
    }

    if (failures.isEmpty) {
      return ArchiveResult(
        success: true,
        message: skipped > 0
            ? '已解压 $ok 个、跳过 $skipped 个（输出目录已存在），共 $total 个归档'
            : task.batchClassify
                ? '已解压 $ok/$total 个归档并分类 $classifiedFiles 个文件'
                    '${skippedFiles > 0 ? '，跳过 $skippedFiles 个同名文件' : ''}'
                    '${touchedCategories.isEmpty ? '' : ' · ${touchedCategories.join('、')}'}'
                : '已解压 $ok/$total 个归档到 $root',
        exitCode: 0,
      );
    }
    final head = failures.take(3).join('；');
    return ArchiveResult(
      success: false,
      message: '完成 $ok/$total，失败 ${failures.length} 个 · $head',
      exitCode: 1,
    );
  }

  /// 目录是否存在且包含内容（跨平台：走 DirReader，Web 端恒为 false）。
  static Future<bool> _dirHasContent(String dir) async {
    try {
      final entries = await DirReaderFactory.instance.list(dir);
      return entries.isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  Future<({int moved, int skipped, List<String> categories})>
      _classifyBatchTree({
    required Directory staging,
    required String root,
    required String archiveStem,
    required OverwritePolicy overwrite,
    required bool skipExisting,
    required bool Function() isCancelled,
    required void Function(String path, int moved, int skipped) onProgress,
  }) async {
    var moved = 0;
    var skipped = 0;
    final categories = <String>{};
    final movedItems = <({String source, String target})>[];

    Future<void> walk(Directory directory, String relativeBase) async {
      final entries = await directory.list(followLinks: false).toList();
      entries.sort((a, b) => a.path.compareTo(b.path));
      for (final entity in entries) {
        if (isCancelled()) {
          throw StateError('分类已取消');
        }
        final name = path_util.basename(entity.path);
        final relative = relativeBase.isEmpty ? name : '$relativeBase/$name';
        if (entity is Directory) {
          await walk(entity, relative);
          continue;
        }
        if (entity is! File && entity is! Link) continue;
        final category = BatchExtractClassifier.categoryFor(relative);
        categories.add(category);
        final relativeParent = path_util.dirname(relative);
        final targetParent = Directory(
          path_util.join(
            root,
            category,
            archiveStem,
            relativeParent == '.' ? '' : relativeParent,
          ),
        );
        await targetParent.create(recursive: true);
        var target = path_util.join(targetParent.path, name);
        if (await FileSystemEntity.type(target, followLinks: false) !=
            FileSystemEntityType.notFound) {
          if (skipExisting) {
            skipped++;
            onProgress(relative, moved, skipped);
            continue;
          }
          if (overwrite == OverwritePolicy.overwriteAll) {
            try {
              final type =
                  await FileSystemEntity.type(target, followLinks: false);
              if (type == FileSystemEntityType.directory) {
                await Directory(target).delete(recursive: true);
              } else if (type == FileSystemEntityType.link) {
                await Link(target).delete();
              } else {
                await File(target).delete();
              }
            } catch (_) {}
          } else {
            target = _uniqueBatchTarget(target);
          }
        }
        if (entity is Link) {
          await Link(target).create(await entity.target());
        } else if (entity is File) {
          try {
            await entity.rename(target);
          } on FileSystemException {
            await entity.copy(target);
            await entity.delete();
          }
        } else {
          continue;
        }
        moved++;
        movedItems.add((source: entity.path, target: target));
        onProgress(relative, moved, skipped);
      }
    }

    try {
      await walk(staging, '');
    } catch (_) {
      for (final item in movedItems.reversed) {
        try {
          await Directory(path_util.dirname(item.source)).create(
            recursive: true,
          );
          final type = await FileSystemEntity.type(
            item.target,
            followLinks: false,
          );
          if (type == FileSystemEntityType.link) {
            await Link(item.target).rename(item.source);
          } else if (type == FileSystemEntityType.file) {
            await File(item.target).rename(item.source);
          }
        } catch (_) {}
      }
      rethrow;
    }
    return (moved: moved, skipped: skipped, categories: categories.toList());
  }

  static String _uniqueBatchTarget(String path) {
    final parent = path_util.dirname(path);
    final extension = path_util.extension(path);
    final name = path_util.basenameWithoutExtension(path);
    var index = 2;
    var candidate = path;
    while (FileSystemEntity.typeSync(candidate, followLinks: false) !=
        FileSystemEntityType.notFound) {
      candidate = path_util.join(parent, '$name ($index)$extension');
      index++;
    }
    return candidate;
  }

  /// 取路径最后一段。
  static String _baseNameOf(String path) {
    final norm = path.replaceAll('\\', '/');
    final i = norm.lastIndexOf('/');
    return i < 0 ? norm : norm.substring(i + 1);
  }

  /// 读取文件大小（字节）；不存在时返回 0。
  ///
  /// 通过 [FileProbe] 读取，保持平台无关（Web 端无文件系统时返回 0）。
  static Future<int> _fileSizeOf(String? path) async {
    if (path == null || path.isEmpty) return 0;
    try {
      return await FileProbeFactory.instance.size(path);
    } catch (_) {
      return 0;
    }
  }

  /// 找出 7-Zip 生成的分卷产物（`archive.7z.001` 等）。
  static Future<List<DirEntry>> _findVolumeOutputs(String? output) async {
    if (output == null || output.isEmpty) return const [];
    final norm = output.replaceAll('\\', '/');
    final slash = norm.lastIndexOf('/');
    final dir = slash > 0 ? norm.substring(0, slash) : '.';
    final base = slash >= 0 ? norm.substring(slash + 1) : norm;
    try {
      final entries = await DirReaderFactory.instance.list(dir);
      final volumes = entries
          .where(
            (e) =>
                !e.isDirectory &&
                e.name.startsWith('$base.') &&
                RegExp(r'\.\d{3}$').hasMatch(e.name),
          )
          .toList()
        ..sort((a, b) => a.name.compareTo(b.name));
      return volumes;
    } catch (_) {
      return const [];
    }
  }

  /// 计算压缩比（节省百分比）；无法计算时返回 null。
  static int? _ratioOf(int? packed, int? original) {
    if (packed == null || original == null || original <= 0) return null;
    return ((original - packed) * 100 / original).round();
  }

  /// 从真实任务结果构造文件条目；路径为空时返回 null。
  /// 从真实任务结果构造文件条目；路径为空时返回 null。
  ///
  /// 字段语义必须与浏览页扫描结果一致：
  /// - `size`   = 原始大小（压缩输入总字节）
  /// - `packed` = 压缩后大小（归档文件字节）
  /// - `ratio`  = 节省百分比（(原始 - 压缩) / 原始）
  ///
  /// 之前三者都填归档大小，导致「原始 / 压缩后 / 压缩率」三列互相矛盾。
  Future<void> _runArchiveIngestTask(
    ArcTask task,
    void Function(ArcTask task)? onDone,
  ) async {
    final request = _archiveIngestRequests[task.id];
    if (request == null) {
      task.state = TaskState.failed;
      task.why = '归档入库参数缺失';
      notifyListeners();
      onDone?.call(task);
      return;
    }
    task.state = TaskState.running;
    task.why = '正在准备归档入库';
    task.eta = '计算中';
    notifyListeners();
    try {
      final result = await archivePlatform.ingest(
        request,
        taskId: task.id,
        shouldCancel: () => !mounted || task.state == TaskState.cancelled,
        onProgress: (progress) {
          if (!mounted || task.state == TaskState.cancelled) return;
          task.curFile = progress.message;
          task.doneN = progress.totalBytes > 0
              ? '${fmtBytes(progress.completedBytes)} / ${fmtBytes(progress.totalBytes)}'
              : progress.stage;
          if (progress.totalBytes > 0) {
            task.pct = (progress.completedBytes / progress.totalBytes * 100)
                .clamp(0, 99)
                .toDouble();
          } else {
            task.pct = switch (progress.stage) {
              'scan' => 10,
              'hash' => 35,
              'package' => 75,
              'verify' => 92,
              _ => 5,
            };
          }
          task.why = progress.message;
          notifyListeners();
        },
      );
      if (task.state == TaskState.cancelled || !mounted) {
        task.state = TaskState.cancelled;
        task.why = '用户已取消';
        task.eta = '已取消';
      } else {
        task.state = TaskState.done;
        task.pct = 100;
        task.why = 'AIP 已提交并独立验档通过';
        task.eta = '已完成';
        task.resultPath = result.package.rootPath;
        task.resultBytes = result.report.totalBytes;
        task.resultNote =
            '${result.units.length} 个档案单元 · ${result.objects.length} 个对象';
        archiveFocusUnitId =
            result.units.isEmpty ? null : result.units.first.id;
        _recordHistory(task.name, task.sub, ok: true);
        pushNotice('check', '归档入库完成', '${request.title} · ${result.package.id}',
            'enterpriseArchive');
        navigate(ViewKey.enterpriseArchive);
      }
    } catch (error) {
      if (task.state == TaskState.cancelled) {
        task.why = '用户已取消';
        task.eta = '已取消';
      } else {
        task.state = TaskState.failed;
        task.why = '$error';
        task.eta = '已中止';
        _recordHistory(task.name, task.sub, ok: false);
        pushNotice('alert', '归档入库失败', task.why, 'enterpriseArchive');
      }
    } finally {
      _archiveIngestRequests.remove(task.id);
      if (mounted) notifyListeners();
      onDone?.call(task);
    }
  }

  ArchiveFile? _archiveFileFromResult(ArcTask task) {
    final rawPath = task.resultPath;
    if (rawPath == null || rawPath.isEmpty || !rawPath.contains('.')) {
      return null;
    }
    final absolutePath = File(rawPath).absolute.path;
    final dot = absolutePath.lastIndexOf('.');
    final ext = absolutePath.substring(dot + 1).toLowerCase();
    final base = absolutePath.substring(0, dot);
    final slash = absolutePath.lastIndexOf(Platform.pathSeparator);
    final dir =
        slash > 0 ? absolutePath.substring(0, slash) : Directory.current.path;

    final packedBytes = task.resultBytes ?? 0;
    final originalBytes = task.inputBytes > 0
        ? task.inputBytes
        : (task.resultRatio != null ? packedBytes : 0);

    final isVolume = RegExp(r'^\d{3}$').hasMatch(ext);
    return ArchiveFile(
      name: path_util.basename(base),
      ext: ext,
      size: originalBytes > 0 ? fmtBytes(originalBytes) : '—',
      packed: packedBytes > 0 ? fmtBytes(packedBytes) : '—',
      ratio: task.resultRatio ?? 0,
      type: isVolume ? '分卷归档' : ext.toUpperCase(),
      date: '',
      crc: '—',
      kind: 'archive',
      path: dir,
      color: const Color(0xFF5B6CFF),
      sizeBytes: originalBytes,
      packedBytes: packedBytes,
      fullPath: absolutePath,
    );
  }

  /// 原型 `taskDone()`：把结果插入文件列表顶部并高亮。
  void taskDone(ArcTask task, ArchiveFile result) {
    _files = [
      result.copyWith(isNew: true),
      ..._files.where((f) => f.fullPath != result.fullPath),
    ];
    pushNotice('check', '任务完成', '${result.fullName} 已创建', 'browse');
    notifyListeners();
  }

  /// 切到真实文件所在目录并选中它。
  ///
  /// 压缩可以输出到与当前浏览目录不同的位置；如果只把结果插入内存列表，
  /// 下一次目录扫描会把它覆盖掉。这里以磁盘为准重新扫描并定位产物。
  Future<void> revealFileInBrowser(
    String fullPath, {
    ArchiveFile? preferred,
  }) async {
    if (fullPath.isEmpty || !mounted) return;
    final absolutePath = path_util.normalize(File(fullPath).absolute.path);
    final parent = path_util.dirname(absolutePath);
    await scanRealDirectory(parent);
    if (!mounted) return;
    var index = indexOfPath(absolutePath);
    if (index < 0) {
      final name = path_util.basename(absolutePath);
      index = _files.indexWhere((file) => file.fullName == name);
    }
    if (index >= 0) {
      if (preferred != null) {
        final updated = List<ArchiveFile>.of(_files);
        updated[index] = preferred.copyWith(isNew: true);
        _files = List<ArchiveFile>.unmodifiable(updated);
      }
      _focusedPath = absolutePath;
      _selectedPaths
        ..clear()
        ..add(absolutePath);
      _invalidateSelectionIndexes();
      _persistSelection();
    }
    navigate(ViewKey.browse);
    notifyListeners();
  }

  /// 用真实后端数据替换文件列表。
  void setFiles(List<ArchiveFile> list) {
    _files = list;
    notifyListeners();
  }

  /// 打开指定路径的归档：加入列表并选中，联动检查器预览。
  ///
  /// 返回是否成功（文件不存在或无路径时返回 false）。
  Future<bool> openArchiveAt(String path) async {
    if (path.isEmpty) return false;
    final probe = FileProbeFactory.instance;
    if (!await probe.exists(path)) {
      showToast('文件不存在：$path');
      return false;
    }

    final idx = indexOfPath(path);
    if (idx >= 0) {
      selectFileAt(idx);
    } else {
      final dot = path.lastIndexOf('.');
      final ext = dot > 0 ? path.substring(dot + 1) : '';
      final base = dot > 0 ? path.substring(0, dot) : path;
      final size = await probe.size(path);
      addFile(ArchiveFile(
        name: base.split('/').last,
        ext: ext,
        size: fmtBytes(size),
        packed: '—',
        ratio: 0,
        type: ext.toUpperCase(),
        date: '',
        crc: '—',
        kind: 'archive',
        path:
            path.contains('/') ? path.substring(0, path.lastIndexOf('/')) : '.',
        color: const Color(0xFF5B6CFF),
        sizeBytes: size,
        fullPath: path,
      ));
      selectFileAt(files.length - 1);
    }

    // 切换到浏览视图，让检查器显示内容
    navigate(ViewKey.browse);
    pushRecentFile(path);
    showToast('已打开 ${path.split('/').last}');
    return true;
  }

  /// 追加一个文件条目（文件选择器选中归档时用）。
  void addFile(ArchiveFile f) {
    _files = [..._files, f];
    notifyListeners();
  }

  /// 选中指定索引的条目（并清空其他选中）。
  void selectFileAt(int index) {
    if (index < 0 || index >= _files.length) return;
    final path = _files[index].fullPath;
    if (path.isEmpty) return;
    _selectedPaths
      ..clear()
      ..add(path);
    _invalidateSelectionIndexes();
    _persistSelection();
    notifyListeners();
  }

  /// 按完整路径查找条目索引；找不到返回 -1。
  int indexOfPath(String fullPath) =>
      fullPath.isEmpty ? -1 : _indexByPath[_pathKey(fullPath)] ?? -1;

  Future<void> refreshMountLocations() async {
    final locations = await _scanMountFiles();
    if (!mounted) return;
    _mountLocations = List<ArchiveFile>.unmodifiable(locations);
    notifyListeners();
  }

  /// 递归列出所有已配置同步目录中的真实文件与文件夹。
  ///
  /// 该入口保留给「全部同步文件」；普通远程同步范围只显示文件夹根。
  Future<void> scanAllSyncFiles() =>
      _scanFileSpace(FileSpaceScope.sync, recursiveSync: true);

  /// 在同一文件列表中浏览本地、挂载与同步来源。
  ///
  /// 本地范围保持普通目录语义；其他范围是聚合视图，不修改 [currentDir]。
  Future<void> scanFileSpace(FileSpaceScope scope) => _scanFileSpace(scope);

  Future<void> _scanFileSpace(
    FileSpaceScope scope, {
    bool recursiveSync = false,
  }) async {
    if (scope == FileSpaceScope.recent || scope == FileSpaceScope.favorites) {
      final generation = ++_browseGeneration;
      final changed = _fileSpaceScope != scope || _recursiveSyncView;
      _fileSpaceScope = scope;
      _recursiveSyncView = false;
      _syncBrowseLoading = false;
      _scanError = null;
      if (changed) _clearPathSelectionAndFocus();
      final entries = scope == FileSpaceScope.recent
          ? recentBrowseEntries
          : favoriteFileEntries;
      if (!mounted || generation != _browseGeneration) return;
      _files = List<ArchiveFile>.unmodifiable(entries);
      _fileSpaceCounts[scope] = _files.length;
      _directoryMetrics = null;
      _directoryMetricsError = null;
      _directoryMetricsLoading = false;
      _directoryMetricsFromCache = false;
      _directoryMetricsProgress = '';
      _prunePathSelection();
      notifyListeners();
      return;
    }
    if (scope == FileSpaceScope.local) {
      await scanRealDirectory(currentDir);
      return;
    }
    final generation = ++_browseGeneration;
    final changed =
        _fileSpaceScope != scope || _recursiveSyncView != recursiveSync;
    _fileSpaceScope = scope;
    _recursiveSyncView = recursiveSync;
    _syncBrowseLoading = true;
    _scanError = null;
    if (changed) _clearPathSelectionAndFocus();
    _files = const [];
    _invalidateSelectionIndexes();
    _directoryMetrics = null;
    _directoryMetricsError = null;
    _directoryMetricsLoading = false;
    _directoryMetricsFromCache = false;
    _directoryMetricsProgress = '';
    notifyListeners();

    final byPath = <String, ArchiveFile>{};
    final errors = <String>[];
    var lastPublish = DateTime.fromMillisecondsSinceEpoch(0);

    void addEntries(Iterable<ArchiveFile> entries) {
      for (final entry in entries) {
        if (entry.fullPath.isNotEmpty) {
          byPath.putIfAbsent(entry.fullPath, () => entry);
        }
      }
    }

    void publish({bool force = false}) {
      if (!mounted || generation != _browseGeneration) return;
      final now = DateTime.now();
      if (!force &&
          now.difference(lastPublish) < const Duration(milliseconds: 80)) {
        return;
      }
      lastPublish = now;
      int sourceOrder(FileSourceKind kind) => switch (kind) {
            FileSourceKind.local => 0,
            FileSourceKind.mount => 1,
            FileSourceKind.sync => 2,
          };
      final files = byPath.values.toList()
        ..sort((a, b) {
          final source =
              sourceOrder(a.sourceKind).compareTo(sourceOrder(b.sourceKind));
          if (source != 0) return source;
          final label = a.sourceLabel
              .toLowerCase()
              .compareTo(b.sourceLabel.toLowerCase());
          if (label != 0) return label;
          if (a.kind == 'directory' && b.kind != 'directory') return -1;
          if (a.kind != 'directory' && b.kind == 'directory') return 1;
          return a.fullPath.toLowerCase().compareTo(b.fullPath.toLowerCase());
        });
      _files = List<ArchiveFile>.unmodifiable(files);
      if (scope == FileSpaceScope.all) {
        _fileSpaceCounts[FileSpaceScope.all] = files.length;
        _fileSpaceCounts[FileSpaceScope.local] = files
            .where((file) => file.sourceKind == FileSourceKind.local)
            .length;
        _fileSpaceCounts[FileSpaceScope.mount] = files
            .where((file) => file.sourceKind == FileSourceKind.mount)
            .length;
        _fileSpaceCounts[FileSpaceScope.sync] = files
            .where((file) => file.sourceKind == FileSourceKind.sync)
            .length;
      } else {
        _fileSpaceCounts[scope] = files.length;
      }
      _scanError = errors.isEmpty ? null : errors.toSet().join('\n');
      notifyListeners();
    }

    if (scope == FileSpaceScope.all) {
      final result = await service.scanDirectoryChecked(currentDir);
      if (!mounted || generation != _browseGeneration) return;
      final error = result.error;
      if (error != null) errors.add(error);
      addEntries(result.data.map((entry) => entry.copyWith(
            sourceKind: FileSourceKind.local,
            sourceLabel: '本地磁盘',
            availability: '可用',
          )));
    }
    if (scope == FileSpaceScope.all || scope == FileSpaceScope.mount) {
      final mounts = await _scanMountFiles();
      if (!mounted || generation != _browseGeneration) return;
      addEntries(mounts);
    }
    publish(force: true);
    if (!mounted || generation != _browseGeneration) return;

    if (scope == FileSpaceScope.all || scope == FileSpaceScope.sync) {
      lastPublish = DateTime.fromMillisecondsSinceEpoch(0);
      if (recursiveSync) {
        await _scanSyncFiles(
          generation,
          onBatch: (batch, batchErrors) {
            if (!mounted || generation != _browseGeneration) return;
            errors.addAll(batchErrors);
            addEntries(batch);
            publish();
          },
        );
      } else {
        final sync = await _scanSyncRoots();
        if (!mounted || generation != _browseGeneration) return;
        errors.addAll(sync.errors);
        addEntries(sync.files);
      }
    }
    if (!mounted || generation != _browseGeneration) return;
    publish(force: true);
    _syncBrowseLoading = false;
    _directoryMetricsError = _scanError;
    _prunePathSelection();
    notifyListeners();
  }

  Future<List<ArchiveFile>> _scanMountFiles() async {
    final volumes = await volumeLoader();
    const systemMounts = {'/', '/boot', '/boot/efi', '/efi'};
    final files = <ArchiveFile>[];
    for (final volume in volumes) {
      final mountPoint = volume.mountPoint;
      if (!volume.mounted ||
          mountPoint == null ||
          systemMounts.contains(mountPoint) ||
          RegExp(r'^/dev/(zram|ram|loop)').hasMatch(volume.device)) {
        continue;
      }
      final name = volume.label?.trim().isNotEmpty == true
          ? volume.label!.trim()
          : path_util.basename(mountPoint);
      files.add(ArchiveFile(
        name: name,
        ext: '',
        size: '—',
        packed: '—',
        ratio: 0,
        type: '文件夹',
        date: '',
        crc: '',
        kind: 'directory',
        path: '挂载',
        color: const Color(0xFF5B6CFF),
        sourceKind: FileSourceKind.mount,
        sourceLabel: name,
        availability: '已挂载',
        fullPath: normalizeDirectoryPath(mountPoint),
      ));
    }
    for (final mount in archiveMountLoader()) {
      final name = path_util.basename(mount.archivePath);
      files.add(ArchiveFile(
        name: name,
        ext: '',
        size: '—',
        packed: '—',
        ratio: 0,
        type: '文件夹',
        date: '',
        crc: '',
        kind: 'directory',
        path: '挂载',
        color: const Color(0xFF5B6CFF),
        sourceKind: FileSourceKind.mount,
        sourceLabel: name,
        availability: mount.mode == 'fuse' ? '实时挂载' : '工作区挂载',
        fullPath: normalizeDirectoryPath(mount.mountPath),
      ));
    }
    return files;
  }

  Future<List<ArchiveFile>> _scanSecondaryDirectory(String directory) async {
    final result = await service.scanDirectoryChecked(directory);
    if (result.error != null) throw StateError(result.error!);
    final mounts =
        _mountLocations.isNotEmpty ? _mountLocations : await _scanMountFiles();
    return result.data.map((entry) {
      for (final folder in _syncCenter.folders) {
        final root = normalizeDirectoryPath(folder.localPath);
        if (entry.fullPath == root ||
            path_util.isWithin(root, entry.fullPath)) {
          return entry.copyWith(
            sourceKind: FileSourceKind.sync,
            sourceLabel: folder.name,
            availability: '已同步',
          );
        }
      }
      for (final mount in mounts) {
        if (entry.fullPath == mount.fullPath ||
            path_util.isWithin(mount.fullPath, entry.fullPath)) {
          return entry.copyWith(
            sourceKind: FileSourceKind.mount,
            sourceLabel: mount.sourceLabel,
            availability: mount.availability,
          );
        }
      }
      return entry.copyWith(
        sourceKind: FileSourceKind.local,
        sourceLabel: '本地磁盘',
        availability: '可用',
      );
    }).toList();
  }

  Future<({List<ArchiveFile> files, List<String> errors})>
      _scanSyncRoots() async {
    final files = <ArchiveFile>[
      for (final folder in _syncCenter.folders)
        if (folder.localPath.trim().isNotEmpty)
          ArchiveFile(
            name: folder.name,
            ext: '',
            size: '—',
            packed: '—',
            ratio: 0,
            type: '文件夹',
            date: '',
            crc: '',
            kind: 'directory',
            path: '远程同步',
            color: const Color(0xFF7C83FD),
            sourceKind: FileSourceKind.sync,
            sourceLabel: folder.name,
            availability: '同步文件夹',
            fullPath: normalizeDirectoryPath(folder.localPath),
          ),
    ];
    return (files: files, errors: const <String>[]);
  }

  Future<void> _scanSyncFiles(
    int generation, {
    required void Function(List<ArchiveFile>, List<String>) onBatch,
  }) async {
    final roots = <({String path, String name})>[
      for (final folder in _syncCenter.folders)
        if (folder.localPath.trim().isNotEmpty)
          (
            path: normalizeDirectoryPath(folder.localPath),
            name: folder.name,
          ),
    ];
    final uniqueRoots = roots.where((root) => !roots.any(
          (other) =>
              other.path != root.path &&
              path_util.isWithin(root.path, other.path),
        ));
    for (final root in uniqueRoots) {
      final pending = <String>[root.path];
      final visited = <String>{};
      while (pending.isNotEmpty) {
        if (!mounted || generation != _browseGeneration) return;
        final dir = pending.removeLast();
        final normalized = normalizeDirectoryPath(dir);
        if (!visited.add(normalized)) continue;
        final result = await service.scanDirectoryChecked(normalized);
        if (!mounted || generation != _browseGeneration) return;
        if (result.error != null) {
          onBatch(const [], ['$normalized：${result.error}']);
          continue;
        }
        final batch = <ArchiveFile>[];
        for (var i = 0; i < result.data.length; i++) {
          if ((i & 63) == 0 && (!mounted || generation != _browseGeneration)) {
            return;
          }
          final entry = result.data[i];
          if (entry.fullPath.isEmpty) continue;
          final relative = path_util
              .relative(entry.fullPath, from: root.path)
              .replaceAll('\\', '/');
          final parts = relative.split('/');
          if (parts.any((part) =>
              part == '.stfolder' ||
              part == '.stversions' ||
              part == '.qzip-seafile-sync.json' ||
              part.endsWith('.part'))) {
            continue;
          }
          if (entry.kind == 'directory') pending.add(entry.fullPath);
          final dot = relative.lastIndexOf('.');
          final hasExt = entry.kind != 'directory' && dot > 0;
          batch.add(ArchiveFile(
            name: hasExt ? relative.substring(0, dot) : relative,
            ext: hasExt ? relative.substring(dot + 1) : '',
            size: entry.size,
            packed: entry.packed,
            ratio: entry.ratio,
            type: entry.type,
            date: entry.date,
            crc: entry.crc,
            kind: entry.kind,
            path: entry.path,
            color: entry.color,
            isNew: entry.isNew,
            sizeBytes: entry.sizeBytes,
            packedBytes: entry.packedBytes,
            sourceKind: FileSourceKind.sync,
            sourceLabel: root.name,
            availability: '已同步',
            fullPath: entry.fullPath,
          ));
        }
        onBatch(batch, const []);
      }
    }
  }

  void cancelBrowseScan() {
    if (!_syncBrowseLoading) return;
    _browseGeneration++;
    _syncBrowseLoading = false;
    _scanError = '扫描已取消，已保留当前显示的部分结果';
    notifyListeners();
  }

  Future<void> refreshCurrentBrowse() => switch (_fileSpaceScope) {
        FileSpaceScope.local => scanRealDirectory(currentDir),
        FileSpaceScope.all => scanFileSpace(FileSpaceScope.all),
        FileSpaceScope.mount => scanFileSpace(FileSpaceScope.mount),
        FileSpaceScope.sync => viewingAllSyncFiles
            ? scanAllSyncFiles()
            : scanFileSpace(FileSpaceScope.sync),
        FileSpaceScope.recent => scanFileSpace(FileSpaceScope.recent),
        FileSpaceScope.favorites => scanFileSpace(FileSpaceScope.favorites),
      };

  /// 扫描真实目录并刷新文件列表。
  ///
  /// 空目录或扫描失败时**如实清空**列表（由 UI 显示空状态），
  /// 不再用种子数据掩盖空结果。
  Future<void> scanRealDirectory(String dir) async {
    final normalized = normalizeDirectoryPath(dir);
    final changed =
        currentDir != normalized || _fileSpaceScope != FileSpaceScope.local;
    _browseGeneration++;
    _fileSpaceScope = FileSpaceScope.local;
    _recursiveSyncView = false;
    _syncBrowseLoading = false;
    currentDir = normalized;
    if (changed) _clearPathSelectionAndFocus();
    final generation = _browseGeneration;
    _files = const [];
    _invalidateSelectionIndexes();
    _scanError = null;
    notifyListeners();
    await prefs.setString(PreferencesService.kCurrentDir, currentDir);

    final r = await service.scanDirectoryChecked(currentDir);
    if (!mounted || generation != _browseGeneration) return;
    _files =
        List<ArchiveFile>.unmodifiable(r.data.map((entry) => entry.copyWith(
              sourceKind: FileSourceKind.local,
              sourceLabel: '本地磁盘',
              availability: '可用',
            )));
    _fileSpaceCounts[FileSpaceScope.local] = _files.length;
    _prunePathSelection();
    // 区分「空目录」与「读取失败」：失败时把原因留给 UI 展示
    _scanError = r.error;
    final metricsGeneration = ++_directoryMetricsGeneration;
    final snapshot = List<ArchiveFile>.from(_files);
    _directoryMetrics = DirectoryMetrics.initial(currentDir, snapshot);
    _directoryMetricsError = r.error;
    _directoryMetricsFromCache = false;
    _directoryMetricsProgress = '';
    _directoryMetricsLoading = snapshot.any(
          (file) => file.kind == 'directory' || file.kind == 'archive',
        ) &&
        r.error == null;
    if (_directoryMetricsLoading) {
      final cached = await DirectoryMetricsService.cached(
        currentDir,
        snapshot,
      );
      if (cached != null &&
          metricsGeneration == _directoryMetricsGeneration &&
          currentDir == cached.path) {
        _directoryMetrics = cached;
        _directoryMetricsFromCache = true;
        _directoryMetricsProgress = '显示上次统计，正在后台校验';
      }
    }
    if (!mounted || metricsGeneration != _directoryMetricsGeneration) return;
    notifyListeners();
    if (_directoryMetricsLoading) {
      unawaited(_refreshDirectoryMetrics(
        currentDir,
        snapshot,
        generation,
      ));
    }

    // 回收建议后台刷新：全量哈希判重在大目录下耗时不可控，
    // 不能阻塞目录导航与任务完成链路。
    unawaited(refreshSuggestions());
  }

  Future<void> _refreshDirectoryMetrics(
    String path,
    List<ArchiveFile> entries,
    int generation,
  ) async {
    var lastNotify = DateTime.fromMillisecondsSinceEpoch(0);
    try {
      final metrics = await DirectoryMetricsService.scan(
        path,
        entries,
        onProgress: (progress) {
          if (!mounted ||
              generation != _directoryMetricsGeneration ||
              path != currentDir) {
            return;
          }
          final now = DateTime.now();
          if (now.difference(lastNotify) < const Duration(milliseconds: 180)) {
            return;
          }
          lastNotify = now;
          _directoryMetricsProgress =
              '${progress.phase} · ${progress.files} 文件 · '
              '${progress.folders} 文件夹 · ${fmtBytes(progress.bytes)}';
          notifyListeners();
        },
      );
      if (!mounted ||
          generation != _directoryMetricsGeneration ||
          path != currentDir) {
        return;
      }
      _directoryMetrics = metrics;
      _directoryMetricsFromCache = false;
      _directoryMetricsProgress = '';
      _directoryMetricsError = null;
    } catch (e) {
      if (!mounted ||
          generation != _directoryMetricsGeneration ||
          path != currentDir) {
        return;
      }
      _directoryMetricsError = '统计失败：$e';
      _directoryMetricsProgress =
          _directoryMetricsFromCache ? '后台校验失败，继续显示上次统计' : '';
    } finally {
      if (mounted &&
          generation == _directoryMetricsGeneration &&
          path == currentDir) {
        _directoryMetricsLoading = false;
        notifyListeners();
      }
    }
  }

  /// 返回上一级目录。根目录时返回 false，不伪造一次成功导航。
  Future<bool> navigateToParentDirectory() async {
    final parent = parentDirectory;
    if (parent == null) return false;
    await scanRealDirectory(parent);
    return true;
  }

  /// 后端引擎是否可用。
  Future<bool> backendAvailable() => service.engine.isAvailable();

  /// 后端引擎名称。
  String get backendName => service.engine.name;

  /// 后端是否已就绪（异步探测结果）。
  bool _backendReady = false;
  List<String> _backendFormats = const [];
  List<String> _createFormats = const [];

  bool get backendReady => _backendReady;
  List<String> get backendFormats => _backendFormats;

  /// 后端支持的归档格式（供向导格式下拉使用）。
  ///
  /// 探测失败时回退到一组常见格式，保证向导仍可使用。
  List<String> get archiveFormats {
    if (_createFormats.isNotEmpty) return _createFormats;
    return const [
      '7z',
      'zip',
      'tar',
      'gzip',
      'xz',
      'zstd',
      'bzip2',
      'lzma',
    ];
  }

  bool get canCreateEncryptedArchive =>
      archiveFormats.contains('7z') || archiveFormats.contains('zip');

  String get encryptionCapabilitySummary {
    final formats = archiveFormats;
    final parts = <String>[];
    if (formats.contains('7z')) {
      parts.add('7z：AES-256，可隐藏文件名');
    }
    if (formats.contains('zip')) {
      parts.add('ZIP：AES-256 内容加密');
    }
    return parts.isEmpty ? '当前归档后端不支持创建加密归档' : parts.join('；');
  }

  /// 7-Zip 命令行（供「批处理命令行」向导使用）。
  String buildCommand({
    required String operation,
    required String source,
    required String output,
    String format = '7z',
    int level = 5,
    bool recursive = true,
    bool showProgress = false,
    bool overwrite = true,
  }) =>
      service.buildCommand(
        operation: operation,
        source: source,
        output: output,
        format: format,
        level: level,
        recursive: recursive,
        showProgress: showProgress,
        overwrite: overwrite,
      );

  /// 探测后端能力（启动时调用一次）。
  Future<void> probeBackend() async {
    final ready = await service.engine.isAvailable();
    final formats =
        ready ? await service.engine.supportedFormats() : <String>[];
    final createFormats =
        ready ? await service.engine.supportedCreateFormats() : <String>[];
    _backendReady = ready;
    _backendFormats = formats;
    _createFormats = createFormats;
    notifyListeners();
  }

  /// 当前主题扩展（把 accent / contrast / density 合成到令牌上）。
  A7Theme theme() {
    final base = _isDark ? A7Theme.dark : A7Theme.light;
    return base
        .withAccent(_accent, isDark: _isDark)
        .withContrast(_highContrast)
        .withDensity(_compactDensity);
  }

  /// 人类可读字节格式化（原型 `fmtMB` 的通用化）。
  static String fmtBytes(int bytes) {
    if (bytes <= 0) return '0 B';
    const units = ['B', 'KB', 'MB', 'GB', 'TB'];
    var v = bytes.toDouble();
    var i = 0;
    while (v >= 1024 && i < units.length - 1) {
      v /= 1024;
      i++;
    }
    final s = v >= 100 || i == 0 ? v.toStringAsFixed(0) : v.toStringAsFixed(1);
    return '$s ${units[i]}';
  }
}
