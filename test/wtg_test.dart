// Windows To Go / VHD 的 BCD 设备描述符构造测试。
//
// 这是整条链路里唯一可在无 Windows 环境下验证的部分：GUID 的
// mixed-endian 转换有确定答案，写错必然引导失败。
import 'package:archive7/core/usb/wtg_bcd.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('BCD GPT 分区描述符', () {
    test('Type=0x02 + GUID mixed-endian', () {
      // 用 ESP 标准类型 GUID 做基准（微软公开常量）
      final hex = WtgBcd.gptPartitionDeviceHex('C12A7328-F81F-11D2-BA4B-00A0C93EC93B');
      expect(hex.substring(0, 8), '02000000', reason: 'Type=Partition');
      // GUID 前三段反转字节序，后两段保持
      // C1 2A 73 28 → 小端 28 73 2a c1
      expect(hex.substring(8), '28732ac1' '1ff8' 'd211' 'ba4b' '00a0c93ec93b');
      expect(hex.length, 8 + 32, reason: '4 字节 Type + 16 字节 GUID');
    });

    test('大小写与花括号不敏感', () {
      const a = 'c12a7328-f81f-11d2-ba4b-00a0c93ec93b';
      expect(WtgBcd.gptPartitionDeviceHex('{${a.toUpperCase()}}'),
          WtgBcd.gptPartitionDeviceHex(a));
    });

    test('非法 GUID 抛错（防止把坏值写进 BCD）', () {
      expect(() => WtgBcd.gptPartitionDeviceHex('not-a-guid'), throwsArgumentError);
      expect(() => WtgBcd.gptPartitionDeviceHex('c12a7328-f81f-11d2'), throwsArgumentError);
    });
  });

  group('BCD MBR 磁盘描述符', () {
    test('Type=0x03 + 签名小端 + 起始扇区 8 字节小端', () {
      final hex = WtgBcd.mbrPartitionDeviceHex(0x1a2b3c4d, 2048);
      expect(hex.substring(0, 8), '03000000');
      expect(hex.substring(8, 16), '4d3c2b1a', reason: '磁盘签名小端');
      expect(hex.substring(16), '0008000000000000', reason: '2048 小端 8 字节');
    });

    test('扇区号编码为 8 字节', () {
      final hex = WtgBcd.mbrPartitionDeviceHex(0, 1);
      expect(hex.length, 8 + 8 + 16, reason: 'Type + 签名 + 8 字节扇区');
      expect(hex.endsWith('0100000000000000'), isTrue);
    });
  });

  group('BCD VHD 文件描述符', () {
    test('Type=0x04 + 父设备 + UTF-16LE 路径', () {
      const parent = '02000000112233445566778899aabbccddeeff00';
      final hex = WtgBcd.vhdFileDeviceHex(parent, r'\Windows.vhdx');
      expect(hex.startsWith('04000000$parent'), isTrue);
      // '\' = 0x5C -> LE '5c00'；'W' = 0x57 -> '5700'
      expect(hex.substring(8 + parent.length), startsWith('5c0057006900'));
      expect(hex.endsWith('0000'), isTrue, reason: 'UTF-16 NUL 终止');
    });

    test('正斜杠自动转反斜杠', () {
      const parent = '0200000000000000000000000000000000000000';
      expect(WtgBcd.vhdFileDeviceHex(parent, '/Win.vhdx'),
          WtgBcd.vhdFileDeviceHex(parent, r'\Win.vhdx'));
    });
  });
}
