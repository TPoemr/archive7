import 'dart:convert';
import 'dart:typed_data';

import 'package:archive7/core/security/pe_image_inspector.dart';
import 'package:archive7/core/security/sbat_levels.dart';
import 'package:archive7/core/security/uefi_revocation.dart';
import 'package:flutter_test/flutter_test.dart';

DbxSnapshot _emptyDbx() => const DbxSnapshot(
      arch: 'x64',
      images: [],
      certificates: [],
      svns: [],
      source: 'test',
    );

SbatMinimum? _min(String product) {
  for (final entry in SbatLevels.bundled.minimums) {
    if (entry.product == product) return entry;
  }
  return null;
}

UefiFileFinding _inspect(String sbatText) => PeImageInspector.inspect(
      relativePath: 'EFI/BOOT/bootx64.efi',
      bytes: Uint8List.fromList(utf8.encode('$sbatText\x00')),
      dbx: _emptyDbx(),
    );

void main() {
  group('SBAT 最低版本表', () {
    test('内置快照包含 shim/grub/Windows SVN', () {
      expect(_min('shim')?.version, 4);
      expect(_min('grub')?.version, 5);
      expect(_min('grub.proxmox')?.version, 2);
      expect(_min('BOOTMGRSECURITYVERSIONNUMBER')?.version, 0xB0000);
    });

    test('注释与十六进制版本正确解析', () {
      final levels = SbatLevels.parse('# 注释\nsbat,1,2025051000\nshim,4\n'
          'BOOTMGRSECURITYVERSIONNUMBER,0xB0000\n');
      expect(levels.minimums.length, 3);
      expect(
        levels.minimums
            .firstWhere((e) => e.product == 'BOOTMGRSECURITYVERSIONNUMBER')
            .version,
        0xB0000,
      );
    });

    test('提取 .sbat 段全部产品而非只有第一行', () {
      final info = PeImageInspector.extractSbat(
        Uint8List.fromList(utf8.encode(
          'sbat,1,2025051000\nshim,3\ngrub,4\n\x00',
        )),
      );
      expect(info, isNotNull);
      expect(info!.version, '1');
      expect(info.entries['shim'], 3);
      expect(info.entries['grub'], 4);
    });
  });

  group('SBAT 撤销判定接入文件检查', () {
    test('旧版 shim 被判命中并给出原因', () {
      final finding = _inspect('sbat,1,2025051000\nshim,3\n');
      expect(finding.isRevoked, isTrue);
      expect(
        finding.reasons
            .any((r) => r.contains('SBAT 版本过低') && r.contains('shim')),
        isTrue,
      );
    });

    test('达到最低版本或未知产品不误判', () {
      final current = _inspect('sbat,1,2025051000\nshim,4\ngrub,5\n');
      final unknown = _inspect('sbat,1,2025051000\nvendor.custom,1\n');
      expect(current.reasons.where((r) => r.startsWith('SBAT')), isEmpty);
      expect(unknown.reasons.where((r) => r.startsWith('SBAT')), isEmpty);
    });

    test('Windows SVN 低于最低值时单独标注', () {
      final finding = _inspect('sbat,1,2025051000\n'
          'BOOTMGRSECURITYVERSIONNUMBER,0xA0000\n');
      expect(
        finding.reasons.any((r) => r.contains('Windows SVN')),
        isTrue,
      );
    });

    test('可注入自定义最低版本表用于前瞻测试', () {
      final levels = SbatLevels.parse('shim,9\n');
      final hit = PeImageInspector.checkSbatRevocation(
        PeImageInspector.extractSbat(
          Uint8List.fromList(utf8.encode('sbat,1\nshim,4\n\x00')),
        ),
        levels: levels,
      );
      expect(hit, contains('shim 4 < 最低 9'));
    });
  });
}
