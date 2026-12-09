/// Live Linux ISO 的发行版风味：决定持久化参数、分区标签与配置文件路径。
///
/// 只覆盖能从 ISO 目录结构和 GRUB 参数确定性识别的家族；其余走 dd 诚实降级。
library;

enum LivePersistenceKind { casperRw, persistenceWithConf }

class LiveIsoFlavor {
  const LiveIsoFlavor({
    required this.id,
    required this.label,
    required this.markerPaths,
    required this.configPaths,
    required this.anchors,
    required this.param,
    required this.kind,
    required this.volumeLabel,
    this.confName,
    this.confContent,
  });

  final String id;
  final String label;
  final List<String> markerPaths;
  final List<String> configPaths;
  final List<String> anchors;
  final String param;
  final LivePersistenceKind kind;
  final String volumeLabel;
  final String? confName;
  final String? confContent;
}

const ubuntuLiveFlavor = LiveIsoFlavor(
  id: 'ubuntu',
  label: 'Ubuntu / Linux Mint Live',
  markerPaths: ['casper/vmlinuz', 'casper/initrd', 'casper/initrd.lz'],
  configPaths: ['boot/grub/grub.cfg', 'boot/grub/loopback.cfg'],
  anchors: ['boot=casper', 'file=/cdrom/preseed', '/casper/vmlinuz'],
  param: 'persistent',
  kind: LivePersistenceKind.casperRw,
  volumeLabel: 'casper-rw',
);

const debianLiveFlavor = LiveIsoFlavor(
  id: 'debian',
  label: 'Debian Live',
  markerPaths: ['live/vmlinuz', 'live/initrd.img', 'live/vmlinuz-'],
  configPaths: ['boot/grub/grub.cfg', 'boot/grub/loopback.cfg'],
  anchors: ['boot=live'],
  param: 'persistence',
  kind: LivePersistenceKind.persistenceWithConf,
  volumeLabel: 'persistence',
  confName: 'persistence.conf',
  confContent: '/ union\n',
);

const kLiveIsoFlavors = [ubuntuLiveFlavor, debianLiveFlavor];

/// 按 7zz 清单条目识别 Live 风味。只看路径，不读 grub.cfg 内容——
/// 内容锚点由 [injectPersistence] 在解包后验证并注入。
LiveIsoFlavor? detectLiveFlavor(
  Iterable<(String, int)> entries, {
  bool supportsUefi = true,
}) {
  if (!supportsUefi) return null;
  final paths = entries
      .map((e) => e.$1.toLowerCase().replaceAll('\\', '/'))
      .toList();
  for (final flavor in kLiveIsoFlavors) {
    final hasMarker = paths.any((p) =>
        flavor.markerPaths.any((m) => p == m || (m.endsWith('-') && p.startsWith(m))));
    final hasConfig =
        paths.any((p) => flavor.configPaths.any((c) => p.endsWith(c)));
    if (hasMarker && hasConfig) return flavor;
  }
  return null;
}

/// 在 grub 配置里为已识别的锚点追加持久化参数；幂等。
String injectPersistence(String config, LiveIsoFlavor flavor) {
  final kernelLine = RegExp(r'^\s*(linux|linuxefi|kernel|\$linux)\b');
  final already = RegExp(r'\b' + flavor.param + r'\b');
  final lines = config.split(RegExp(r'\r?\n'));
  for (var i = 0; i < lines.length; i++) {
    if (!kernelLine.hasMatch(lines[i])) continue;
    if (!flavor.anchors.any(lines[i].contains)) continue;
    if (already.hasMatch(lines[i])) continue;
    lines[i] = '${lines[i]} ${flavor.param}';
  }
  return lines.join('\n');
}
