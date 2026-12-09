import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../../engine/archive_service.dart';

enum PasswordRecoveryMode { dictionary, bruteForce, mask }

enum PasswordRecoveryState {
  idle,
  running,
  paused,
  found,
  exhausted,
  cancelled,
  error,
}

class PasswordRecoveryProgress {
  final String currentPassword;
  final int attempts;
  final double percent;
  final double attemptsPerSecond;

  const PasswordRecoveryProgress({
    required this.currentPassword,
    required this.attempts,
    required this.percent,
    required this.attemptsPerSecond,
  });
}

/// 真实密码恢复控制器。
///
/// 每个候选密码都通过与正式解压完全相同的 7-Zip 完整性测试验证，
/// 找到后才报告命中；暂停期间不会继续启动密码尝试进程。
class PasswordRecoveryController extends ChangeNotifier {
  PasswordRecoveryController({
    required this.service,
    required this.archivePath,
  });

  final ArchiveService service;
  final String archivePath;

  PasswordRecoveryState state = PasswordRecoveryState.idle;
  String? foundPassword;
  String? error;
  PasswordRecoveryProgress? progress;
  int attempts = 0;
  DateTime? startedAt;

  bool _pauseRequested = false;
  bool _cancelRequested = false;
  Completer<void>? _resumeSignal;
  Iterable<String>? _candidates;
  double _total = 0;
  String? _activeTaskId;
  int _taskSequence = 0;

  Future<void> start({
    required PasswordRecoveryMode mode,
    String dictionaryPath = '',
    int minLength = 4,
    int maxLength = 12,
    String charset = '',
    String mask = '',
    int maxAttempts = 0,
  }) async {
    if (state == PasswordRecoveryState.running) return;
    _pauseRequested = false;
    _cancelRequested = false;
    foundPassword = null;
    error = null;
    attempts = 0;
    startedAt = DateTime.now();
    state = PasswordRecoveryState.running;
    notifyListeners();

    try {
      if (archivePath.isEmpty || !await File(archivePath).exists()) {
        throw const FormatException('请选择一个存在的归档文件');
      }
      final noPassword = await service.test(
        archivePath,
        taskId: 'password-probe-${DateTime.now().microsecondsSinceEpoch}',
      );
      if (noPassword.success) {
        throw const FormatException('该归档不需要密码，无需执行恢复');
      }
      _candidates = await _buildCandidates(
        mode: mode,
        dictionaryPath: dictionaryPath,
        minLength: minLength,
        maxLength: maxLength,
        charset: charset,
        mask: mask,
      );
      if (_cancelRequested) {
        state = PasswordRecoveryState.cancelled;
        notifyListeners();
        return;
      }
      for (final candidate in _candidates!) {
        await _waitWhilePaused();
        if (_cancelRequested) break;
        if (maxAttempts > 0 && attempts >= maxAttempts) break;
        attempts++;
        final taskId =
            'password-recovery-${DateTime.now().microsecondsSinceEpoch}-${_taskSequence++}';
        _activeTaskId = taskId;
        final result = await service.verifyPassword(
          archivePath,
          candidate,
          taskId: taskId,
        );
        _activeTaskId = null;
        _report(candidate);
        if (_cancelRequested) break;
        await _waitWhilePaused();
        if (_cancelRequested) break;
        if (result) {
          foundPassword = candidate;
          state = PasswordRecoveryState.found;
          notifyListeners();
          return;
        }
      }
      state = _cancelRequested
          ? PasswordRecoveryState.cancelled
          : PasswordRecoveryState.exhausted;
    } catch (e) {
      error = '$e';
      state = PasswordRecoveryState.error;
    }
    notifyListeners();
  }

  Future<void> pause() async {
    if (state != PasswordRecoveryState.running) return;
    _pauseRequested = true;
    state = PasswordRecoveryState.paused;
    notifyListeners();
    final taskId = _activeTaskId;
    if (taskId != null) {
      await _controlUntilReady(taskId, pause: true);
    }
  }

  Future<void> resume() async {
    if (state != PasswordRecoveryState.paused) return;
    _pauseRequested = false;
    state = PasswordRecoveryState.running;
    _resumeSignal?.complete();
    _resumeSignal = null;
    notifyListeners();
    final taskId = _activeTaskId;
    if (taskId != null) {
      await _controlUntilReady(taskId, pause: false);
    }
  }

  Future<void> cancel() async {
    if (state != PasswordRecoveryState.running &&
        state != PasswordRecoveryState.paused) {
      return;
    }
    _cancelRequested = true;
    _resumeSignal?.complete();
    _resumeSignal = null;
    final taskId = _activeTaskId;
    if (taskId != null) {
      await service.cancelTask(taskId);
    }
    if (state != PasswordRecoveryState.cancelled) {
      state = PasswordRecoveryState.cancelled;
      notifyListeners();
    }
  }

  Future<void> _waitWhilePaused() async {
    while (_pauseRequested && !_cancelRequested) {
      _resumeSignal ??= Completer<void>();
      await _resumeSignal!.future;
    }
  }

  /// 7-Zip 子进程在候选生成后才启动；短暂重试可把暂停/继续作用到
  /// 当前正在验证的那一次尝试，而不是等它跑完。
  Future<void> _controlUntilReady(String taskId, {required bool pause}) async {
    for (var i = 0; i < 12; i++) {
      final ok = pause
          ? await service.pauseTask(taskId)
          : await service.resumeTask(taskId);
      if (ok) return;
      if (_cancelRequested) return;
      await Future<void>.delayed(const Duration(milliseconds: 40));
    }
  }

  void _report(String candidate) {
    final elapsed = DateTime.now().difference(startedAt!).inMilliseconds;
    final rate = elapsed <= 0 ? 0.0 : attempts * 1000 / elapsed;
    final pct = _total <= 0 ? 0.0 : (attempts / _total * 100).clamp(0, 100);
    progress = PasswordRecoveryProgress(
      currentPassword: candidate,
      attempts: attempts,
      percent: pct.toDouble(),
      attemptsPerSecond: rate,
    );
    notifyListeners();
  }

  Future<Iterable<String>> _buildCandidates({
    required PasswordRecoveryMode mode,
    required String dictionaryPath,
    required int minLength,
    required int maxLength,
    required String charset,
    required String mask,
  }) async {
    switch (mode) {
      case PasswordRecoveryMode.dictionary:
        final file = File(dictionaryPath);
        if (!await file.exists()) {
          throw const FormatException('字典文件不存在');
        }
        final lines = await file
            .openRead()
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .where((line) => line.isNotEmpty)
            .toList();
        _total = lines.length.toDouble();
        return lines;

      case PasswordRecoveryMode.bruteForce:
        if (charset.isEmpty) {
          throw const FormatException('请至少选择一种暴力破解字符集');
        }
        final min = minLength.clamp(1, 32);
        final max = maxLength.clamp(min, 32);
        var total = BigInt.zero;
        for (var n = min; n <= max; n++) {
          total += BigInt.from(charset.runes.length).pow(n);
        }
        _total = total.toDouble();
        return _fixedLengthCandidates(
          charset.runes.map(String.fromCharCode).toList(),
          min,
          max,
        );

      case PasswordRecoveryMode.mask:
        final positions = _parseMask(mask);
        if (positions.isEmpty) {
          throw const FormatException('掩码不能为空');
        }
        var total = BigInt.one;
        for (final p in positions) {
          total *= BigInt.from(p.length);
        }
        _total = total.toDouble();
        return _maskCandidates(positions);
    }
  }

  static Iterable<String> _fixedLengthCandidates(
    List<String> alphabet,
    int minLength,
    int maxLength,
  ) sync* {
    for (var length = minLength; length <= maxLength; length++) {
      final indexes = List<int>.filled(length, 0);
      while (true) {
        yield indexes.map((i) => alphabet[i]).join();
        var pos = length - 1;
        while (pos >= 0) {
          indexes[pos]++;
          if (indexes[pos] < alphabet.length) break;
          indexes[pos] = 0;
          pos--;
        }
        if (pos < 0) break;
      }
    }
  }

  static List<List<String>> _parseMask(String mask) {
    const classes = {
      '?l': 'abcdefghijklmnopqrstuvwxyz',
      '?u': 'ABCDEFGHIJKLMNOPQRSTUVWXYZ',
      '?d': '0123456789',
      '?h': '0123456789abcdef',
      '?H': '0123456789ABCDEF',
      '?s': r'!@#$%^&*()-_=+[]{};:,.?/',
      '??': '?',
    };
    final out = <List<String>>[];
    var i = 0;
    while (i < mask.length) {
      if (mask[i] == '?' && i + 1 < mask.length) {
        final token = mask.substring(i, i + 2);
        final chars = classes[token];
        if (chars == null) throw FormatException('未知掩码：$token');
        out.add(chars.split(''));
        i += 2;
      } else {
        final rune = mask.runes.elementAt(i);
        out.add([String.fromCharCode(rune)]);
        i++;
      }
    }
    return out;
  }

  static Iterable<String> _maskCandidates(List<List<String>> positions) sync* {
    final indexes = List<int>.filled(positions.length, 0);
    while (true) {
      yield [
        for (var i = 0; i < positions.length; i++) positions[i][indexes[i]],
      ].join();
      var pos = positions.length - 1;
      while (pos >= 0) {
        indexes[pos]++;
        if (indexes[pos] < positions[pos].length) break;
        indexes[pos] = 0;
        pos--;
      }
      if (pos < 0) break;
    }
  }
}
