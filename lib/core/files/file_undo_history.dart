import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../state/app_paths.dart';
import 'file_operations.dart';

class FileUndoEntry {
  final String label;
  final Future<void> Function() undo;
  final Future<void> Function() redo;
  final Future<void> Function()? dispose;
  final Map<String, dynamic>? persisted;

  /// 事务发生时间。旧版本持久化的条目没有该字段，值为 null。
  final DateTime? createdAt;

  const FileUndoEntry({
    required this.label,
    required this.undo,
    required this.redo,
    this.dispose,
    this.persisted,
    this.createdAt,
  });
}

/// 应用会话内文件操作撤销/重做历史。
class FileUndoHistory extends ChangeNotifier {
  int maxEntries;
  final bool persist;
  final List<FileUndoEntry> _undo = [];
  final List<FileUndoEntry> _redo = [];

  FileUndoHistory({this.maxEntries = 20, this.persist = true});

  String get _manifestPath =>
      '${AppPaths.ensureDataDir()}/file-undo/history.json';

  /// 清空全部撤销/重做历史与磁盘快照（不可恢复，UI 须二次确认）。
  Future<void> clearAll() async {
    for (final e in [..._undo, ..._redo]) {
      final d = e.dispose;
      if (d != null) unawaited(d());
    }
    _undo.clear();
    _redo.clear();
    try {
      final dir = Directory('${AppPaths.ensureDataDir()}/file-undo');
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (_) {}
    notifyListeners();
  }

  bool get canUndo => _undo.isNotEmpty;
  bool get canRedo => _redo.isNotEmpty;
  String? get undoLabel => canUndo ? _undo.last.label : null;
  String? get redoLabel => canRedo ? _redo.last.label : null;

  void record(FileUndoEntry entry) {
    for (final discarded in _redo) {
      unawaited(discarded.dispose?.call() ?? Future<void>.value());
    }
    _redo.clear();
    _undo.add(entry);
    while (_undo.length > maxEntries) {
      final discarded = _undo.removeAt(0);
      unawaited(discarded.dispose?.call() ?? Future<void>.value());
    }
    notifyListeners();
    unawaited(_persistManifest());
  }

  Future<void> recordSnapshots({
    required String label,
    required FileSnapshotSet before,
    required List<String> affectedPaths,
  }) async {
    final after = await FileSnapshotSet.capture(affectedPaths);
    final createdAt = DateTime.now();
    record(FileUndoEntry(
      label: label,
      undo: before.restore,
      redo: after.restore,
      dispose: () async {
        await before.dispose();
        await after.dispose();
      },
      createdAt: createdAt,
      persisted: {
        'label': label,
        'createdAt': createdAt.toIso8601String(),
        'beforeRoot': before.root.path,
        'beforePaths': before.backups,
        'afterRoot': after.root.path,
        'afterPaths': after.backups,
      },
    ));
    await _persistManifest();
  }

  Future<void> undo() async {
    if (_undo.isEmpty) return;
    final entry = _undo.removeLast();
    await entry.undo();
    _redo.add(entry);
    notifyListeners();
    await _persistManifest();
  }

  Future<void> redo() async {
    if (_redo.isEmpty) return;
    final entry = _redo.removeLast();
    await entry.redo();
    _undo.add(entry);
    notifyListeners();
    await _persistManifest();
  }

  Future<void> clear() async {
    for (final entry in [..._undo, ..._redo]) {
      await entry.dispose?.call();
    }
    _undo.clear();
    _redo.clear();
    notifyListeners();
    await _persistManifest();
  }

  /// 撤销栈只读视图，顺序为最旧 → 最新。供清理 UI 展示。
  List<FileUndoEntry> get undoEntries => List.unmodifiable(_undo);

  /// 重做栈只读视图，顺序为最旧 → 最新。
  List<FileUndoEntry> get redoEntries => List.unmodifiable(_redo);

  /// 返回事务中与 [path] 相关的撤销/重做条目。
  List<FileUndoEntry> entriesForPath(String path) {
    final normalized = p.normalize(path);
    bool contains(Map<String, dynamic>? persisted, String key) {
      final paths = persisted?[key];
      if (paths is! Map) return false;
      return paths.keys
          .any((candidate) => p.normalize('$candidate') == normalized);
    }

    return [
      ..._undo.where((entry) =>
          contains(entry.persisted, 'beforePaths') ||
          contains(entry.persisted, 'afterPaths')),
      ..._redo.where((entry) =>
          contains(entry.persisted, 'beforePaths') ||
          contains(entry.persisted, 'afterPaths')),
    ];
  }

  /// 获取事务中指定路径的操作前快照。
  String? beforeSnapshotPath(FileUndoEntry entry, String path) {
    final paths = entry.persisted?['beforePaths'];
    if (paths is! Map) return null;
    final normalized = p.normalize(path);
    for (final candidate in paths.keys) {
      if (p.normalize('$candidate') == normalized) {
        return '${paths[candidate]}';
      }
    }
    return null;
  }

  /// 删除撤销栈中指定位置的事务（并释放其快照）。
  Future<void> removeUndoAt(int index) async {
    if (index < 0 || index >= _undo.length) return;
    final entry = _undo.removeAt(index);
    await entry.dispose?.call();
    notifyListeners();
    await _persistManifest();
  }

  /// 删除重做栈中指定位置的事务（并释放其快照）。
  Future<void> removeRedoAt(int index) async {
    if (index < 0 || index >= _redo.length) return;
    final entry = _redo.removeAt(index);
    await entry.dispose?.call();
    notifyListeners();
    await _persistManifest();
  }

  /// 按「保留最近 N 条」与「丢弃早于 maxAge 的条目」清理。
  ///
  /// - `keepLast` 只作用于撤销栈；重做栈仅按时间清理。
  /// - 没有时间戳的旧条目按时间清理时保留（保守策略），仍可单条删除。
  /// 返回被删除的事务数。
  Future<int> prune({int? keepLast, Duration? maxAge}) async {
    final cutoff = maxAge == null ? null : DateTime.now().subtract(maxAge);
    final keptUndo = <FileUndoEntry>[];
    final keepFrom = keepLast == null ? 0 : _undo.length - keepLast;
    for (var i = 0; i < _undo.length; i++) {
      final entry = _undo[i];
      final beyondKeep = keepLast != null && i < keepFrom;
      final stale = cutoff != null &&
          entry.createdAt != null &&
          entry.createdAt!.isBefore(cutoff);
      if (beyondKeep || stale) {
        await entry.dispose?.call();
      } else {
        keptUndo.add(entry);
      }
    }
    final keptRedo = <FileUndoEntry>[];
    for (final entry in _redo) {
      final stale = cutoff != null &&
          entry.createdAt != null &&
          entry.createdAt!.isBefore(cutoff);
      if (stale) {
        await entry.dispose?.call();
      } else {
        keptRedo.add(entry);
      }
    }
    final removed =
        (_undo.length - keptUndo.length) + (_redo.length - keptRedo.length);
    _undo
      ..clear()
      ..addAll(keptUndo);
    _redo
      ..clear()
      ..addAll(keptRedo);
    if (removed > 0) {
      notifyListeners();
      await _persistManifest();
    }
    return removed;
  }

  /// 立即把撤销栈裁剪到 [maxEntries]（改上限后同步生效）。
  Future<int> trimToMaxEntries() async {
    var removed = 0;
    while (_undo.length > maxEntries) {
      final entry = _undo.removeAt(0);
      await entry.dispose?.call();
      removed++;
    }
    if (removed > 0) {
      notifyListeners();
      await _persistManifest();
    }
    return removed;
  }

  Future<void> loadPersistent() async {
    if (!persist) return;
    try {
      final file = File(_manifestPath);
      if (!await file.exists()) return;
      final data = jsonDecode(await file.readAsString());
      if (data is! Map) return;
      _undo
        ..clear()
        ..addAll(_decodeEntries(data['undo']));
      _redo
        ..clear()
        ..addAll(_decodeEntries(data['redo']));
      notifyListeners();
    } catch (_) {}
  }

  List<FileUndoEntry> _decodeEntries(dynamic raw) {
    if (raw is! List) return const [];
    final out = <FileUndoEntry>[];
    for (final item in raw) {
      if (item is! Map) continue;
      try {
        final before = FileSnapshotSet.fromPersisted(
          item['beforeRoot'].toString(),
          _stringMap(item['beforePaths']),
        );
        final after = FileSnapshotSet.fromPersisted(
          item['afterRoot'].toString(),
          _stringMap(item['afterPaths']),
        );
        final label = item['label']?.toString() ?? '文件操作';
        final createdAt =
            DateTime.tryParse(item['createdAt']?.toString() ?? '');
        out.add(FileUndoEntry(
          label: label,
          undo: before.restore,
          redo: after.restore,
          dispose: () async {
            await before.dispose();
            await after.dispose();
          },
          createdAt: createdAt,
          persisted: Map<String, dynamic>.from(item),
        ));
      } catch (_) {}
    }
    return out;
  }

  static Map<String, String?> _stringMap(dynamic raw) {
    if (raw is! Map) return {};
    return raw.map(
      (key, value) => MapEntry(key.toString(), value?.toString()),
    );
  }

  Future<void> _persistManifest() async {
    if (!persist) return;
    try {
      final file = File(_manifestPath);
      await file.parent.create(recursive: true);
      final temp = File('${file.path}.tmp');
      await temp.writeAsString(jsonEncode({
        'undo': _undo.map((e) => e.persisted).whereType<Map>().toList(),
        'redo': _redo.map((e) => e.persisted).whereType<Map>().toList(),
      }));
      await temp.rename(file.path);
    } catch (_) {}
  }
}
