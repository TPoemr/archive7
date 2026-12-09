
import 'package:archive7/engine/speed_governor.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('满速/暂停/改限速的占空比边界', () {
    final g = SpeedGovernor(initialLimit: 100);
    expect(g.nextDuty(), 1);
    g.setLimit(0);
    expect(g.nextDuty(), 0);
    g.setLimit(30);
    expect(g.nextDuty(), closeTo(0.3, 0.001));
  });

  test('容量变化后闭环修正占空比并逼近目标速率', () {
    const targetBps = 50 * 1024 * 1024;
    final g = SpeedGovernor(initialLimit: 50);
    var now = DateTime(2026, 1, 1);
    var bytes = 0;
    var capacity = 100 * 1024 * 1024;
    // 先建立满速估计
    for (var i = 0; i < 8; i++) {
      final duty = g.nextDuty();
      final rate = capacity * duty;
      bytes += (rate * 0.25).round();
      now = now.add(const Duration(milliseconds: 250));
      g.observe(bytes, now);
    }
    expect(g.fullSpeedBps, greaterThan(0));
    final initialDuty = g.duty;

    // 环境变慢：真实容量降到 80MB/s，目标仍为 50MB/s。
    capacity = 80 * 1024 * 1024;
    for (var i = 0; i < 120; i++) {
      final duty = g.nextDuty();
      final rate = capacity * duty;
      bytes += (rate * 0.25).round();
      now = now.add(const Duration(milliseconds: 250));
      g.observe(bytes, now);
    }
    expect(g.duty, greaterThan(initialDuty), reason: '变慢后应提高占空比补偿');
    expect(g.measuredBps, closeTo(targetBps, targetBps * 0.08));
    expect(g.duty, inInclusiveRange(0.05, 1.0));
  });

  test('目标上调时闭环降低占空比', () {
    final g = SpeedGovernor(initialLimit: 20);
    var now = DateTime(2026, 1, 1);
    var bytes = 0;
    const capacity = 100 * 1024 * 1024;
    for (var i = 0; i < 80; i++) {
      final rate = capacity * g.nextDuty();
      bytes += (rate * 0.25).round();
      now = now.add(const Duration(milliseconds: 250));
      g.observe(bytes, now);
    }
    expect(g.measuredBps, closeTo(20 * 1024 * 1024, 20 * 1024 * 1024 * 0.1));
    g.setLimit(40);
    for (var i = 0; i < 120; i++) {
      final rate = capacity * g.nextDuty();
      bytes += (rate * 0.25).round();
      now = now.add(const Duration(milliseconds: 250));
      g.observe(bytes, now);
    }
    expect(g.measuredBps, closeTo(40 * 1024 * 1024, 40 * 1024 * 1024 * 0.08));
  });

}
