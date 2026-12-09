/// SBAT 最低安全版本表。
///
/// 数据取自 rhboot/shim 的 `SbatLevel_Variable.txt`，并由 Rufus 的
/// `https://rufus.ie/sbat_level.txt` 合并了 Microsoft SVN 的最低版本。
/// 这里内置同一份快照用于离线预检；它不是固件 Secure Boot 的替代品。
library;

/// 单个产品的最低允许 SBAT 版本。
class SbatMinimum {
  const SbatMinimum({required this.product, required this.version});

  final String product;
  final int version;
}

class SbatLevels {
  const SbatLevels._(this.minimums);

  final List<SbatMinimum> minimums;

  /// 与 Rufus 4.16 `src/db.h:db_sbat_level_txt` 一致的离线快照。
  static const String bundledText = '''
# From https://github.com/rhboot/shim/blob/main/SbatLevel_Variable.txt
sbat,1,2025051000
shim,4
grub,5
grub.proxmox,2
# BOOTMGRSECURITYVERSIONNUMBER 由 Microsoft DBXUpdateSVN.bin 推导
BOOTMGRSECURITYVERSIONNUMBER,0xB0000
''';

  static final SbatLevels bundled = parse(bundledText);

  /// 解析 `sbat_level.txt`：忽略 `#` 注释与空行，版本支持十进制与 `0x` 十六进制。
  static SbatLevels parse(String text) {
    final out = <SbatMinimum>[];
    for (final line in text.split(RegExp(r'\r?\n'))) {
      final trimmed = line.trim();
      if (trimmed.isEmpty || trimmed.startsWith('#')) continue;
      final parts = trimmed.split(',');
      if (parts.length < 2) continue;
      final product = parts.first.trim();
      final version = _parseVersion(parts[1]);
      if (product.isEmpty || version == null) continue;
      out.add(SbatMinimum(product: product, version: version));
    }
    return SbatLevels._(List.unmodifiable(out));
  }
}

int? _parseVersion(String raw) {
  final text = raw.trim();
  if (text.isEmpty) return null;
  if (text.toLowerCase().startsWith('0x')) {
    return int.tryParse(text.substring(2), radix: 16);
  }
  return int.tryParse(text);
}
