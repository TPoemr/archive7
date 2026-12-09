import 'dart:async';
import 'dart:io';

import '../usb/smart_check.dart';
import '../usb/usb_device.dart';

/// 设备诊断报告（对标并超越 Rufus 的设备信息按钮）。
///
/// Rufus 只提供实时日志窗口与 HDD/Flash 判别（smart.c）；这里把
/// 设备身份、分区布局、SMART 健康、内核日志、USB 拓扑整合成一份
/// 可一键导出的纯文本报告，便于用户贴到 issue 里求助。
class DeviceReport {
  static Future<String> build(
    UsbDisk disk, {
    SmartReport? smart,
    String? flashLog,
  }) async {
    final buf = StringBuffer()
      ..writeln('ARCHIVE 7 · USB 设备诊断报告')
      ..writeln('生成时间: ${DateTime.now().toIso8601String()}')
      ..writeln('═' * 60)
      ..writeln()
      ..writeln('【设备】')
      ..writeln('节点:      ${disk.device}')
      ..writeln('型号:      ${disk.model ?? '(未知)'}')
      ..writeln('厂商:      ${disk.vendor ?? '(未知)'}')
      ..writeln('序列号:    ${disk.serial ?? '(未知)'}')
      ..writeln('容量:      ${disk.sizeBytes} 字节')
      ..writeln('传输:      ${disk.transport ?? '(未知)'}')
      ..writeln('可移动:    ${disk.removable}')
      ..writeln('系统盘:    ${disk.systemDisk}')
      ..writeln('挂载点:    ${disk.mountedPoints.join(', ')}')
      ..writeln('无响应:    ${disk.wedged}')
      ..writeln();

    // SMART
    buf.writeln('【SMART 健康预检】');
    if (smart == null) {
      buf.writeln('未执行（在设备选择页点击「SMART 检测」）');
    } else {
      buf
        ..writeln('结论: ${smart.summary}')
        ..writeln('可用: ${smart.available} / 支持: ${smart.supported} / 健康: ${smart.healthy}')
        ..writeln('温度: ${smart.temperatureC ?? '-'}°C')
        ..writeln('通电时间: ${smart.powerOnHours ?? '-'} 小时')
        ..writeln('重映射扇区: ${smart.reallocatedSectors ?? '-'}')
        ..writeln('原始数据:')
        ..writeln(smart.rawText.isEmpty ? '(无)' : smart.rawText);
    }
    buf.writeln();

    // lsblk 分区布局
    buf.writeln('【分区布局】');
    buf.writeln(await _run('lsblk', [
          '-o',
          'NAME,PATH,SIZE,FSTYPE,LABEL,MOUNTPOINT,MODEL',
          disk.device,
        ]));

    // USB 拓扑（sysfs 真实层级）
    buf.writeln('【USB 拓扑】');
    buf.writeln(await _usbTopology(disk.device));

    // 内核近期日志（dmesg 可能需权限，失败则注明）
    buf.writeln('【内核日志（最近设备相关）】');
    buf.writeln(await _kernelLog(disk.device));

    // 写入日志（如有）
    if (flashLog != null && flashLog.isNotEmpty) {
      buf..writeln('【本次写入日志】')..writeln(flashLog)..writeln();
    }

    buf
      ..writeln('═' * 60)
      ..writeln('报告不含密码、令牌等敏感信息，可安全分享。');
    return buf.toString();
  }

  static Future<String> _run(String bin, List<String> args) async {
    try {
      final r = await Process.run(bin, args).timeout(const Duration(seconds: 5));
      final out = '${r.stdout}${r.stderr}'.trim();
      return out.isEmpty ? '(无输出)' : out;
    } on TimeoutException {
      return '(命令超时)';
    } on ProcessException catch (e) {
      return '(${e.message})';
    }
  }

  static Future<String> _usbTopology(String device) async {
    final name = device.split('/').last;
    final devLink = '/sys/block/$name/device';
    final resolved = await _run('readlink', ['-f', devLink]);
    if (resolved.contains('(无') || resolved.contains('(')) return '(非 USB 设备或 sysfs 不可用)';
    final bus = await _run('bash', [
      '-c',
      'for p in $resolved/../../../../ /$resolved/../../../; do '
          '[ -r "\${p}uevent" ] && grep -E "^(ID_VENDOR|ID_MODEL|PRODUCT|DEVNAME)=" "\${p}uevent" && break; done',
    ]);
    return 'sysfs 路径: $resolved\n$bus';
  }

  static Future<String> _kernelLog(String device) async {
    final name = device.split('/').last;
    return _run('bash', [
      '-c',
      'dmesg --time-format=iso 2>/dev/null | grep -iE "$name|usb" | tail -20',
    ]);
  }
}
