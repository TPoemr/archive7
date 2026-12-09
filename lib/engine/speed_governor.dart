import 'dart:math' as math;

/// 基于真实 processedBytes 的闭环限速器。
///
/// 目标仍是 0..100 的"满速百分比"，但不再把百分比直接当占空比：
/// 先测实际吞吐，再估计满速，按误差逐周期修正占空比，解决磁盘缓存、
/// 压缩比变化与 CPU 负载导致的开环偏差。
class SpeedGovernor {
  SpeedGovernor({int initialLimit = 100})
      : limit = initialLimit.clamp(0, 100),
        duty = initialLimit.clamp(0, 100) / 100;

  int limit;
  double duty;
  double measuredBps = 0;
  double fullSpeedBps = 0;

  int? _lastBytes;
  DateTime? _lastAt;

  void setLimit(int value) {
    final n = value.clamp(0, 100);
    if (n == limit) return;
    limit = n;
    duty = n / 100;
  }

  /// 反馈当前累计处理字节；同百分比但字节推进也会被调用。
  void observe(int bytes, DateTime at) {
    final last = _lastBytes;
    final lastAt = _lastAt;
    _lastBytes = bytes;
    _lastAt = at;
    if (last == null || lastAt == null || bytes <= last) return;
    final seconds = at.difference(lastAt).inMicroseconds / 1000000;
    if (seconds <= 0) return;
    final rate = (bytes - last) / seconds;
    const alpha = 0.35;
    measuredBps = measuredBps == 0 ? rate : measuredBps * (1 - alpha) + rate * alpha;
    if (limit >= 100 || duty > 0.95) {
      fullSpeedBps = math.max(fullSpeedBps, measuredBps);
    } else if (fullSpeedBps == 0) {
      // 初始被限速时也能从"实测/占空比"估计 unrestricted 容量。
      fullSpeedBps = math.max(measuredBps / math.max(0.05, duty), measuredBps);
    }
  }

  /// 下一周期占空比（0..1）。
  double nextDuty() {
    if (limit >= 100) return 1;
    if (limit <= 0) return 0;
    if (fullSpeedBps <= 0) return limit / 100;
    final target = fullSpeedBps * limit / 100;
    if (target <= 0) return limit / 100;
    final error = (target - measuredBps) / target;
    // 比例控制 + 平滑：单周期最多修正 15%，避免磁盘缓存抖动。
    final correction = (0.15 * error).clamp(-0.15, 0.15);
    duty = (duty + correction).clamp(0.05, 1.0);
    return duty;
  }
}