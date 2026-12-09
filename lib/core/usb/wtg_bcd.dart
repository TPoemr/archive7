/// Windows To Go / VHD 的纯逻辑部件（无 IO 依赖，可单测）。
///
/// BCD（启动配置数据）是 Windows 注册表 hive，其中设备引用是
/// 二进制描述符。这里只负责把 GPT 分区 GUID / MBR 磁盘签名转成
/// BCD 设备元素的字节串——真正的写入由 helper + hivex 完成。
class WtgBcd {
  /// GPT 分区描述符：Type=0x02（Partition）+ GUID 16 字节。
  ///
  /// BCD 里的 GUID 用 mixed-endian（前 3 段小端、后 2 段大端），
  /// 与 GPT 磁盘上的存储格式一致，与字符串表示相反。
  static String gptPartitionDeviceHex(String guid) {
    final g = guid.trim().replaceAll('{', '').replaceAll('}', '').toLowerCase();
    final parts = g.split('-');
    if (parts.length != 5 ||
        parts[0].length != 8 ||
        parts[1].length != 4 ||
        parts[2].length != 4 ||
        parts[3].length != 4 ||
        parts[4].length != 12) {
      throw ArgumentError('非法 GPT 分区 GUID: $guid');
    }
    String revBytes(String s) {
      final out = StringBuffer();
      for (var i = s.length - 2; i >= 0; i -= 2) {
        out.write(s.substring(i, i + 2));
      }
      return out.toString();
    }
    return '02000000'
        '${revBytes(parts[0])}'
        '${revBytes(parts[1])}'
        '${revBytes(parts[2])}'
        '${parts[3]}'
        '${parts[4]}';
  }

  /// MBR 磁盘描述符：Type=0x03 + 磁盘签名(4) + 分区起始扇区(8 LE)。
  static String mbrPartitionDeviceHex(int diskSignature, int startSector) {
    final sig = (diskSignature & 0xffffffff).toRadixString(16).padLeft(8, '0');
    // 字节序反转（签名按小端写入）
    final sigLe = StringBuffer();
    for (var i = 6; i >= 0; i -= 2) {
      sigLe.write(sig.substring(i, i + 2));
    }
    final start = StringBuffer();
    var v = startSector;
    for (var i = 0; i < 8; i++) {
      final b = (v & 0xff).toRadixString(16).padLeft(2, '0');
      start.write(b);
      v >>= 8;
    }
    return '03000000$sigLe$start';
  }

  /// VHD 文件描述符：Type=0x04 + 父设备(引导分区) + UTF-16LE 路径。
  ///
  /// Native Boot VHD 的 OS loader device 指向盘上的 .vhdx 文件；
  /// 父设备即承载该文件的 FAT32 引导分区。
  static String vhdFileDeviceHex(String parentDeviceHex, String vhdPath) {
    final path = vhdPath.replaceAll('/', r'\');
    final sb = StringBuffer('04000000$parentDeviceHex');
    for (final unit in path.codeUnits) {
      // UTF-16LE：低字节在前、高字节在后（路径为 ASCII 时高字节 0）。
      sb.write((unit & 0xff).toRadixString(16).padLeft(2, '0'));
      sb.write(((unit >> 8) & 0xff).toRadixString(16).padLeft(2, '0'));
    }
    sb.write('0000'); // NUL 终止
    return sb.toString();
  }
}
