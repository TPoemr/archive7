import 'dart:async';
import 'dart:io';

/// 设备 SMART 健康快照。
///
/// 说明：Rufus 的 smart.c 只用 SMART 判断「HDD vs Flash」（防止对 U 盘
/// 误用 HDD 优化），并不做健康预检。我们借 smartctl 做真正的预检——
/// 这是超出 Rufus 的部分。U 盘经由 USB→ATA 桥时 SMART 常有假阴性，
/// 因此「不支持」不等于「不健康」，UI 必须诚实区分。
class SmartReport {
  final String device;
  final bool available; // smartctl 是否存在且执行成功
  final bool supported; // 设备声称支持 SMART
  final bool healthy; // SMART overall-health 通过
  final String? temperatureC;
  final String? powerOnHours;
  final String? reallocatedSectors;
  final String rawText;
  final String? error;

  const SmartReport({
    required this.device,
    this.available = false,
    this.supported = false,
    this.healthy = false,
    this.temperatureC,
    this.powerOnHours,
    this.reallocatedSectors,
    this.rawText = '',
    this.error,
  });

  bool get hasWarning => available && supported && !healthy;

  String get summary {
    if (!available) return '未安装 smartmontools（SMART 预检不可用）';
    if (rawText.contains('Unknown USB bridge') ||
        rawText.contains('Please specify device type')) {
      return 'USB 桥芯片不暴露 SMART（U 盘常见，需用坏块检测判断健康）';
    }
    if (!supported) return '设备不支持 SMART（U 盘常见，不代表不健康）';
    if (healthy) {
      final t = temperatureC == null ? '' : ' · $temperatureC°C';
      return 'SMART 通过$t';
    }
    return 'SMART 报告异常：建议换盘或先做坏块检测';
  }

  Map<String, Object?> toJson() => {
        'device': device,
        'available': available,
        'supported': supported,
        'healthy': healthy,
        'temperatureC': temperatureC,
        'powerOnHours': powerOnHours,
        'reallocatedSectors': reallocatedSectors,
        'error': error,
      };
}

/// 通过 smartctl 读取设备健康状态。
class SmartChecker {
  static String? resolveSmartctl() {
    final path = Platform.isLinux ? '/usr/bin/smartctl' : '';
    if (path.isNotEmpty && File(path).existsSync()) return path;
    final env = Platform.environment['PATH']?.split(_pathSeparator) ?? const [];
    for (final dir in env) {
      final candidate = '$dir/smartctl';
      if (File(candidate).existsSync()) return candidate;
    }
    return null;
  }

  static const String _pathSeparator = ':';

  /// 探查设备 SMART。只读操作，绝不修改设备状态。
  /// 超时 8 秒——僵死盘不应让 UI 卡住。
  static Future<SmartReport> check(String device,
      {String? smartctlPath}) async {
    final bin = smartctlPath ?? resolveSmartctl();
    if (bin == null) {
      return SmartReport(device: device, error: 'smartctl 不存在');
    }
    try {
      // 多数 U 盘是 USB→ATA 桥，smartctl 默认识别失败 → 先用 -d sat 重试。
      // 这是 Rufus smart.c 用 ATA pass-through 解决的同一问题。
      var result = await Process.run(bin, ['-H', '-A', '-i', device],
              runInShell: false)
          .timeout(const Duration(seconds: 8));
      var text = '${result.stdout}\n${result.stderr}';
      if (text.contains('Unknown USB bridge') ||
          text.contains('Please specify device type')) {
        result = await Process.run(bin, ['-d', 'sat', '-H', '-A', '-i', device],
                runInShell: false)
            .timeout(const Duration(seconds: 8));
        text = '${result.stdout}\n${result.stderr}';
      }
      // smartctl 退出码 bit0=未通过检查, bit2=设备不支持等；我们只看文本。
      final supported = !text.contains('SMART support is: Unavailable') &&
          text.contains(RegExp(r'SMART support is: (Available|Enabled)'));
      final healthy = text.contains('SMART overall-health self-assessment test result: PASSED');
      final temp = _extract(text, RegExp(r'Temperature_Celsius.*?\s(\d+)\s+\('))
          ?? _extract(text, RegExp(r'Temperature:\s+(\d+)\s+degrees'));
      final hours = _extract(text, RegExp(r'Power_On_Hours.*?\s(\d+)\s+\('));
      final realloc = _extract(
          text, RegExp(r'Reallocated_Sector_Ct.*?\s(\d+)\s+\('));
      return SmartReport(
        device: device,
        available: true,
        supported: supported,
        healthy: healthy,
        temperatureC: temp,
        powerOnHours: hours,
        reallocatedSectors: realloc,
        rawText: text.trim(),
        error: text.trim().isEmpty ? 'smartctl 无输出' : null,
      );
    } on ProcessException catch (e) {
      return SmartReport(device: device, error: 'smartctl 执行失败: ${e.message}');
    } on TimeoutException {
      return SmartReport(device: device, error: 'SMART 查询超时（设备可能无响应）');
    }
  }

  static String? _extract(String text, RegExp re) =>
      re.firstMatch(text)?.group(1);
}
