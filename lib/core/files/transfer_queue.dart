import 'dart:async';

import 'package:flutter/foundation.dart';

import 'file_operations.dart';
import 'file_undo_history.dart';

enum TransferStatus { queued, running, completed, skipped, failed, cancelled }

String transferStatusLabel(TransferStatus status) => switch (status) {
      TransferStatus.queued => '等待中',
      TransferStatus.running => '正在传输',
      TransferStatus.completed => '已完成',
      TransferStatus.skipped => '已跳过',
      TransferStatus.failed => '失败',
      TransferStatus.cancelled => '已取消',
    };

class TransferJob {
  const TransferJob({
    required this.id,
    required this.source,
    required this.destination,
    required this.move,
    required this.conflictPolicy,
    this.status = TransferStatus.queued,
    this.error,
    this.undoError,
    this.targets = const [],
  });

  final String id;
  final String source;
  final String destination;
  final bool move;
  final FileConflictPolicy conflictPolicy;
  final TransferStatus status;
  final String? error;
  final String? undoError;
  final List<String> targets;

  TransferJob copyWith({
    TransferStatus? status,
    String? error,
    String? undoError,
    List<String>? targets,
  }) =>
      TransferJob(
        id: id,
        source: source,
        destination: destination,
        move: move,
        conflictPolicy: conflictPolicy,
        status: status ?? this.status,
        error: error ?? this.error,
        undoError: undoError ?? this.undoError,
        targets: targets ?? this.targets,
      );
}

typedef TransferExecutor = Future<FileOperationResult> Function(
  String source,
  String destination, {
  required bool move,
  required FileConflictPolicy conflictPolicy,
});

class TransferQueue extends ChangeNotifier {
  TransferQueue({
    FileUndoHistory? undo,
    Future<void> Function()? onChanged,
    TransferExecutor? executor,
  })  : _undo = undo,
        _onChanged = onChanged,
        _executor = executor ?? _defaultExecutor;

  final FileUndoHistory? _undo;
  final Future<void> Function()? _onChanged;
  final TransferExecutor _executor;
  final List<TransferJob> _jobs = [];
  Completer<void>? _idle;
  bool _running = false;
  bool _cancelRequested = false;
  bool _disposed = false;
  int _sequence = 0;

  List<TransferJob> get jobs => List.unmodifiable(_jobs);
  bool get running => _running;
  bool get canCancel => _jobs.any((job) =>
      job.status == TransferStatus.queued ||
      job.status == TransferStatus.running);

  int get total => _jobs.length;
  int get finished => _jobs.where((job) => _terminal(job.status)).length;
  double? get progress => total == 0 ? null : finished / total;

  Future<void> enqueue(
    List<String> sources,
    String destination, {
    required bool move,
    FileConflictPolicy conflictPolicy = FileConflictPolicy.fail,
  }) async {
    if (_disposed || sources.isEmpty) return;
    _cancelRequested = false;
    for (final source in sources) {
      _jobs.add(TransferJob(
        id: 'transfer-${DateTime.now().microsecondsSinceEpoch}-${_sequence++}',
        source: source,
        destination: destination,
        move: move,
        conflictPolicy: conflictPolicy,
      ));
    }
    _notify();
    final idle = _idle;
    if (idle != null) {
      await idle.future;
      return;
    }
    final completer = Completer<void>();
    _idle = completer;
    _running = true;
    try {
      await _drain();
    } finally {
      _running = false;
      if (identical(_idle, completer)) _idle = null;
      completer.complete();
      _notify();
    }
  }

  void cancelPending() {
    _cancelRequested = true;
    for (var i = 0; i < _jobs.length; i++) {
      if (_jobs[i].status == TransferStatus.queued) {
        _jobs[i] = _jobs[i].copyWith(status: TransferStatus.cancelled);
      }
    }
    _notify();
  }

  void cancelJob(String id) {
    var changed = false;
    for (var i = 0; i < _jobs.length; i++) {
      if (_jobs[i].id == id && _jobs[i].status == TransferStatus.queued) {
        _jobs[i] = _jobs[i].copyWith(status: TransferStatus.cancelled);
        changed = true;
      }
    }
    if (changed) _notify();
  }

  void clearFinished() {
    _jobs.removeWhere((job) => _terminal(job.status));
    _notify();
  }

  Future<void> _drain() async {
    while (!_disposed) {
      final index =
          _jobs.indexWhere((job) => job.status == TransferStatus.queued);
      if (index < 0 || _cancelRequested) return;
      final job = _jobs[index];
      _jobs[index] = job.copyWith(status: TransferStatus.running);
      _notify();
      FileSnapshotSet? snapshot;
      try {
        final affected = <String>[
          if (job.move) job.source,
          FileOperations.destinationFor(job.source, job.destination),
        ];
        snapshot = await FileSnapshotSet.capture(affected);
        final result = await _executor(
          job.source,
          job.destination,
          move: job.move,
          conflictPolicy: job.conflictPolicy,
        );
        if (_disposed) return;
        final status = result.targets.isEmpty
            ? TransferStatus.skipped
            : TransferStatus.completed;
        _jobs[index] = job.copyWith(status: status, targets: result.targets);
        if (result.targets.isNotEmpty && _undo != null) {
          try {
            await _undo.recordSnapshots(
              label: '${job.move ? '移动' : '复制'} ${job.source.split('/').last}',
              before: snapshot,
              affectedPaths: {...affected, ...result.targets}.toList(),
            );
            snapshot = null;
          } catch (error) {
            _jobs[index] = _jobs[index].copyWith(
              undoError: '传输完成，但撤销记录失败：$error',
            );
          }
        }
      } catch (error) {
        String? restoreError;
        try {
          await snapshot?.restore();
        } catch (restoreFailure) {
          restoreError = '；部分结果回滚失败：$restoreFailure';
        }
        _jobs[index] = job.copyWith(
          status: TransferStatus.failed,
          error: restoreError == null ? '$error' : '$error$restoreError',
        );
      } finally {
        await snapshot?.dispose();
      }
      _notify();
      try {
        await _onChanged?.call();
      } catch (_) {}
    }
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    cancelPending();
    super.dispose();
  }

  static bool _terminal(TransferStatus status) =>
      status == TransferStatus.completed ||
      status == TransferStatus.skipped ||
      status == TransferStatus.failed ||
      status == TransferStatus.cancelled;

  static Future<FileOperationResult> _defaultExecutor(
    String source,
    String destination, {
    required bool move,
    required FileConflictPolicy conflictPolicy,
  }) =>
      move
          ? FileOperations.move(source, destination,
              conflictPolicy: conflictPolicy)
          : FileOperations.copy(source, destination,
              conflictPolicy: conflictPolicy);
}
