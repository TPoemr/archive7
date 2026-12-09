// 诊断能力测试：实时日志（对标 Rufus 日志窗口）+ SMART 解析 + 设备报告。
import 'package:archive7/core/diagnostics/device_report.dart';
import 'package:archive7/core/usb/flash_log.dart';
import 'package:archive7/core/usb/smart_check.dart';
import 'package:archive7/core/usb/usb_device.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('实时写入日志', () {
    test('追加 / 截断 / 纯文本与 JSONL 导出', () {
      final log = FlashLog();
      log.info('开始写入');
      log.add('stderr', 'dd: 12345 bytes copied');
      log.add('stdout', 'CHECK "quoted" \\ path');
      expect(log.entries.length, 3);
      expect(log.toText(), contains('[app] 开始写入'));
      expect(log.toText(), contains('[stderr] dd:'));
      final jsonl = log.toJsonl();
      expect(jsonl, contains('\\"quoted\\"'));
      expect(jsonl, contains('\\\\ path'));
      log.clear();
      expect(log.isEmpty, isTrue);
    });
  });

  group('SMART 预检', () {
    test('smartctl 缺失时诚实降级', () async {
      final r = await SmartChecker.check('/dev/sdb', smartctlPath: '/nonexistent/smartctl');
      expect(r.available, isFalse);
      expect(r.error, isNotEmpty);
      expect(r.summary, contains('未安装'));
    });

    test('summary 区分不支持 / 健康 / 异常', () {
      const unsupported = SmartReport(device: '/dev/sdb', available: true);
      expect(unsupported.summary, contains('不支持'));
      const healthy = SmartReport(device: '/dev/sdb', available: true,
          supported: true, healthy: true, temperatureC: '32');
      expect(healthy.summary, contains('SMART 通过'));
      expect(healthy.hasWarning, isFalse);
      const bad = SmartReport(device: '/dev/sdb', available: true,
          supported: true, healthy: false);
      expect(bad.hasWarning, isTrue);
    });
  });

  group('设备诊断报告', () {
    test('包含设备身份 / SMART / 分区 / 拓扑段落', () async {
      const disk = UsbDisk(
        device: '/dev/sdb',
        model: 'TestUSB',
        sizeBytes: 1024,
        removable: true,
      );
      final text = await DeviceReport.build(
        disk,
        smart: const SmartReport(device: '/dev/sdb', available: true,
            supported: true, healthy: true, powerOnHours: '12'),
        flashLog: '[app] test line',
      );
      expect(text, contains('ARCHIVE 7 · USB 设备诊断报告'));
      expect(text, contains('TestUSB'));
      expect(text, contains('【SMART 健康预检】'));
      expect(text, contains('SMART 通过'));
      expect(text, contains('【分区布局】'));
      expect(text, contains('【USB 拓扑】'));
      expect(text, contains('【本次写入日志】'));
    });
  });
}
