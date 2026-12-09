import 'app_paths.dart';

/// 设置持久化服务。
///
/// 把「个性化设置 / 同步标记 / 浏览偏好 / 选中项 / 任务历史」落到磁盘，
/// 使其在应用重启后仍保留。
///
/// 实现说明：不依赖 `shared_preferences` 插件——该插件在 Linux 上通过
/// `path_provider` 定位目录，而 `path_provider_linux` 在部分环境
/// （缺 `xdg-user-dir`、环境变量不完整）会返回 null，导致设置静默丢失。
/// 这里直接按 XDG 规范推导路径并自行读写 JSON，保证任何环境都能落盘。
///
/// 写入策略：内存镜像即时更新 + 延迟落盘（合并连续写入，避免频繁 IO）。
class PreferencesService {
  PreferencesService._(this._data, {this.persistent = true});

  /// 内存镜像：key → 值。
  final Map<String, dynamic> _data;
  final bool persistent;

  /// 键名常量（集中管理，避免拼写错误）。
  static const kIsDark = 'a7.isDark';
  static const kAccent = 'a7.accent';
  static const kHighContrast = 'a7.highContrast';
  static const kCompactDensity = 'a7.compactDensity';
  static const kTextScale = 'a7.textScale';
  static const kPrivacyMode = 'a7.privacyMode';
  static const kGridMode = 'a7.gridMode';
  static const kShowCrcColumn = 'a7.columns.crc';
  static const kShowRatioColumn = 'a7.columns.ratio';
  static const kSyncVault = 'a7.sync.vault';
  static const kSyncHistory = 'a7.sync.history';
  static const kSyncPresets = 'a7.sync.presets';
  static const kSyncCenter = 'a7.sync.center';
  static const kCurrentDir = 'a7.currentDir';

  // ── 扩展键 ────────────────────────────────────────────────────

  /// 选中项索引集合。
  static const kSelectedPaths = 'a7.selectedPaths';

  /// 最近打开的文件路径。
  static const kRecentFiles = 'a7.recentFiles';

  /// 任务历史（已完成任务摘要）。
  static const kTaskHistory = 'a7.taskHistory';

  /// 回收台账。
  static const kReclaimLog = 'a7.reclaimLog';

  /// 后台监控是否启用。
  static const kWatchEnabled = 'a7.watch.enabled';

  /// 后台监控的目录列表。
  static const kWatchPaths = 'a7.watch.paths';

  /// 密码本是否启用（存系统密钥环）。
  static const kVaultEnabled = 'a7.vault.enabled';

  /// 上次停留的视图。
  static const kLastView = 'a7.lastView';

  // ── 集成与无障碍开关 ──────────────────────────────────────────

  /// 键盘导航（Tab 遍历、方向键移动、快捷键面板）。
  static const kKeyboardNav = 'a7.keyboardNav';

  /// 减少动态效果（全局动画降级）。
  static const kReduceMotion = 'a7.reduceMotion';

  /// 完整性校验脉冲（后台周期校验）。
  static const kIntegrityPulse = 'a7.integrityPulse';

  /// 拖拽打包。
  static const kDragPack = 'a7.dragPack';

  /// 右键菜单集成。
  static const kContextMenu = 'a7.contextMenu';

  /// 文件管理器扩展。
  static const kFileManagerExt = 'a7.fileManagerExt';

  /// 悬浮快速入口。
  static const kQuickEntry = 'a7.quickEntry';

  /// 完整性校验脉冲间隔（秒）。
  static const kPulseInterval = 'a7.pulseInterval';

  /// 任务限速偏好（0–100，后端暂不支持真实节流时仅作偏好记录）。
  static const kSpeedLimit = 'a7.speedLimit';

  /// 默认压缩格式（预设应用后写入）。
  static const kDefaultFormat = 'a7.defaultFormat';

  /// 默认压缩级别（预设应用后写入）。
  static const kDefaultLevel = 'a7.defaultLevel';

  /// 默认是否加密内容。
  static const kDefaultEncrypt = 'a7.defaultEncrypt';

  /// 默认加密文件名。
  static const kDefaultEncryptNames = 'a7.defaultEncryptNames';

  /// 默认分卷大小（MB）。
  static const kDefaultVolumeMb = 'a7.defaultVolumeMb';

  /// 压缩内存上限（MB）；0 表示根据当前系统可用内存自动计算。
  static const kCompressionMemoryMb = 'a7.compression.memoryMb';

  /// 压缩线程数；0 表示按内存预算自动推荐。
  static const kCompressionThreads = 'a7.compression.threads';

  /// 压缩 7z/ZIP 时是否默认写入 .a7-meta POSIX 元数据清单。
  static const kDefaultPosixMeta = 'a7.defaultPosixMeta';

  /// 任务历史保留条数上限。
  static const kTaskHistoryCap = 'a7.taskHistoryCap';

  /// 撤销历史保留事务数上限。
  static const kUndoMaxEntries = 'a7.undoMaxEntries';

  /// 二进制比较读取上限（KB）。
  static const kCompareMaxKb = 'a7.compareMaxKb';

  /// 二进制比较差异行上限。
  static const kCompareMaxRows = 'a7.compareMaxRows';

  /// 全文搜索单文件上限（MB）。
  static const kSearchMaxFileMb = 'a7.searchMaxFileMb';

  /// 扫描 PDF OCR 页数上限。
  static const kOcrMaxPages = 'a7.ocrMaxPages';

  /// OCR 识别语言（逗号分隔的 tesseract 语言代码）。
  static const kOcrLanguages = 'a7.ocrLanguages';

  /// OCR 语言包下载源 ID（见 OcrDownloadSource）。
  static const kOcrDownloadSource = 'a7.ocrDownloadSource';

  /// OCR 语言包自定义下载源 URL 模板（含 {repo} 与 {lang} 占位符）。
  static const kOcrCustomSourceUrl = 'a7.ocrCustomSourceUrl';

  /// 版本仓库每归档保留条数。
  static const kVersionKeepLast = 'a7.versionKeepLast';

  /// 版本仓库最大保留天数。
  static const kVersionMaxAgeDays = 'a7.versionMaxAgeDays';

  /// 版本仓库总体积上限 MB。
  static const kVersionMaxTotalMb = 'a7.versionMaxTotalMb';

  /// 远程预设源地址。
  static const kPresetMarketUrl = 'a7.presetMarket.url';

  /// 远程预设缓存（JSON）。
  static const kPresetMarketCache = 'a7.presetMarket.cache';

  /// 上次成功安装更新前的备份目录（供回滚）。
  static const kUpdateBackupPath = 'a7.update.backupPath';

  /// 嵌入式本地 WebDAV 端口 / 根目录。
  static const kLocalWebDavPort = 'a7.localService.webdav.port';
  static const kLocalWebDavRoot = 'a7.localService.webdav.root';

  /// 悬浮入口偏移量（dx, dy）。
  static const kQuickEntryOffset = 'a7.quickEntryOffset';
  static const kFavoritePaths = 'a7.favoritePaths';
  static const kFileTags = 'a7.fileTags';
  static const kTagColors = 'a7.tagColors';
  static const kSavedFileSearches = 'a7.savedFileSearches';

  /// 打开偏好存储：读取磁盘内容（不存在则用空存储）。
  static PreferencesService open() {
    return PreferencesService._(AppPaths.readSettings());
  }

  /// 纯内存存储（测试与降级用，不落盘）。
  static PreferencesService memory() =>
      PreferencesService._({}, persistent: false);

  // ── 读取 ────────────────────────────────────────────────────

  bool getBool(String key, {bool fallback = false}) {
    final v = _data[key];
    return v is bool ? v : fallback;
  }

  double getDouble(String key, {double fallback = 1.0}) {
    final v = _data[key];
    return v is num ? v.toDouble() : fallback;
  }

  String getString(String key, {String fallback = ''}) {
    final v = _data[key];
    return v is String ? v : fallback;
  }

  /// 读取字符串列表（自动过滤非字符串项）。
  List<String> getStringList(String key) {
    final v = _data[key];
    if (v is List) {
      return v.whereType<String>().toList(growable: false);
    }
    return const [];
  }

  /// 读取整数列表。
  List<int> getIntList(String key) {
    final v = _data[key];
    if (v is List) {
      return v.whereType<num>().map((e) => e.toInt()).toList(growable: false);
    }
    return const [];
  }

  /// 读取 Map（值统一转字符串）。
  Map<String, String> getStringMap(String key) {
    final v = _data[key];
    if (v is Map) {
      final out = <String, String>{};
      v.forEach((k, val) {
        if (k is String && val != null) out[k] = val.toString();
      });
      return out;
    }
    return const {};
  }

  /// 读取嵌套 Map 列表（每项是 Map<String, String>）。
  List<Map<String, String>> getMapList(String key) {
    final v = _data[key];
    if (v is! List) return const [];
    final out = <Map<String, String>>[];
    for (final e in v) {
      if (e is Map) {
        final m = <String, String>{};
        e.forEach((k, val) {
          if (k is String && val != null) m[k] = val.toString();
        });
        out.add(m);
      }
    }
    return out;
  }

  // ── 写入（内存即时 + 延迟落盘）────────────────────────────────

  Future<void> setBool(String key, bool value) async {
    _data[key] = value;
    _flush();
  }

  Future<void> setDouble(String key, double value) async {
    _data[key] = value;
    _flush();
  }

  Future<void> setString(String key, String value) async {
    _data[key] = value;
    _flush();
  }

  Future<void> setStringList(String key, List<String> value) async {
    _data[key] = value;
    _flush();
  }

  Future<void> setIntList(String key, List<int> value) async {
    _data[key] = value;
    _flush();
  }

  Future<void> setStringMap(String key, Map<String, String> value) async {
    _data[key] = value;
    _flush();
  }

  Future<void> setMapList(String key, List<Map<String, String>> value) async {
    _data[key] = value;
    _flush();
  }

  /// 立即落盘（退出前等需要确定已写入的时机）。
  void flushNow() {
    if (persistent) AppPaths.writeSettings(Map<String, dynamic>.from(_data));
  }

  /// 清除全部持久化设置（设置页「恢复默认」用）。
  Future<void> clear() async {
    _data.clear();
    _flush();
  }

  /// 落盘（延迟一帧合并连续写入，避免频繁 IO）。
  void _flush() {
    if (!persistent) return;
    // ignore: unawaited_futures
    Future<void>.delayed(const Duration(milliseconds: 120), () {
      AppPaths.writeSettings(Map<String, dynamic>.from(_data));
    });
  }
}
