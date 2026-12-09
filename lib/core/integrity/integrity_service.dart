import 'dart:async';

import '../../engine/archive_service.dart';
import '../picker/file_probe_entry.dart';
import '../state/models.dart';

/// 单个归档的校验状态。
enum IntegrityState {
  /// 未校验。
  unknown,

  /// 校验中。
  checking,

  /// 校验通过。
  valid,

  /// 校验失败（归档损坏）。
  invalid,

  /// 校验出错（无法读取）。
  error,
}

/// 完整性校验结果。
class IntegrityResult {
  /// 归档路径。
  final String path;

  /// 校验状态。
  final IntegrityState state;

  /// 校验完成时间戳（毫秒）。
  final int checkedAt;

  /// 错误信息（失败时）。
  final String? message;

  const IntegrityResult({
    required this.path,
    required this.state,
    required this.checkedAt,
    this.message,
  });

  /// 是否校验通过。
  bool get isValid => state == IntegrityState.valid;
}

/// 完整性校验服务：周期性校验已打开的归档。
///
/// 设计要点：
/// - **增量校验**：只校验上次校验后 mtime 变化过的归档
/// - **并发限制**：同时最多校验 2 个，避免磁盘打满
/// - **结果缓存**：校验结果按路径缓存，UI 直接读取
/// - **可观测**：提供回调让上层在状态变化时刷新
class IntegrityService {
  IntegrityService({ArchiveService? service})
      : _service = service ?? ArchiveService();

  final ArchiveService _service;

  /// 定时器。
  Timer? _timer;

  /// 校验结果缓存（path → result）。
  final Map<String, IntegrityResult> _results = {};

  /// 上次校验时各归档的 mtime（用于增量判断）。
  final Map<String, int> _mtimes = {};

  /// 正在校验的路径集合（避免重复）。
  final Set<String> _inFlight = {};

  /// 结果变化回调。
  void Function(String path, IntegrityResult result)? onChanged;

  /// 是否有定时任务在跑。
  bool get isRunning => _timer != null;

  /// 已缓存的结果数。
  int get resultCount => _results.length;

  /// 读取某个路径的校验结果（未校验返回 null）。
  IntegrityResult? resultOf(String path) => _results[path];

  /// 启动周期校验。
  ///
  /// [intervalSeconds] 间隔；[targetsProvider] 提供待校验的归档列表。
  void start({
    required Duration interval,
    required List<ArchiveFile> Function() targetsProvider,
  }) {
    stop();
    _timer = Timer.periodic(interval, (_) => _tick(targetsProvider));
  }

  /// 停止周期校验。
  void stop() {
    _timer?.cancel();
    _timer = null;
  }

  /// 立即校验一批目标（不等下一轮）。
  ///
  /// 显式调用会忽略增量缓存，强制重新校验。
  Future<void> checkNow(List<ArchiveFile> targets) async {
    for (final f in targets) {
      await _verify(f, force: true);
    }
  }

  /// 定时任务回调。
  Future<void> _tick(List<ArchiveFile> Function() provider) async {
    final targets = provider();
    for (final f in targets) {
      if (_inFlight.length >= 2) break;
      await _verify(f);
    }
  }

  /// 校验单个归档。
  ///
  /// [force] 为 false 时启用增量校验：上次校验通过且文件 mtime 未变则跳过，
  /// 避免每轮都对所有归档做完整 `7z t`。
  Future<void> _verify(ArchiveFile f, {bool force = false}) async {
    final path = f.fullPath;
    if (path.isEmpty) return;
    if (_inFlight.contains(path)) return;
    if (f.kind != 'archive') return;

    final mtime = await FileProbeFactory.instance.modified(path);
    if (!force && mtime > 0) {
      final cached = _results[path];
      final lastMtime = _mtimes[path];
      final unchanged = lastMtime != null && lastMtime == mtime;
      if (unchanged && cached != null && cached.isValid) {
        return; // 文件未变化且上次通过 → 无需重复校验
      }
    }

    _inFlight.add(path);
    onChanged?.call(
      path,
      IntegrityResult(
        path: path,
        state: IntegrityState.checking,
        checkedAt: DateTime.now().millisecondsSinceEpoch,
      ),
    );

    try {
      final r = await _service.test(path);
      final state = r.success ? IntegrityState.valid : IntegrityState.invalid;
      final result = IntegrityResult(
        path: path,
        state: state,
        checkedAt: DateTime.now().millisecondsSinceEpoch,
        message: r.success ? null : r.message,
      );
      _results[path] = result;
      // 记录 mtime（不是大小）作为增量判断依据
      _mtimes[path] = mtime;
      onChanged?.call(path, result);
    } catch (e) {
      final result = IntegrityResult(
        path: path,
        state: IntegrityState.error,
        checkedAt: DateTime.now().millisecondsSinceEpoch,
        message: '$e',
      );
      _results[path] = result;
      onChanged?.call(path, result);
    } finally {
      _inFlight.remove(path);
    }
  }

  /// 释放资源。
  void dispose() {
    stop();
    _results.clear();
    _mtimes.clear();
  }
}
