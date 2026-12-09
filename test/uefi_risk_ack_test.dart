import 'package:archive7/core/security/pe_image_inspector.dart';
import 'package:archive7/core/security/uefi_media_validator.dart';
import 'package:archive7/ui/views/usb_flash_wizard.dart';
import 'package:flutter_test/flutter_test.dart';

UefiValidationReport _report({
  List<UefiFileFinding> files = const [],
  List<String> errors = const [],
}) {
  return UefiValidationReport(
    target: 'test.iso',
    dbxSource: 'test',
    checkedAt: DateTime(2026),
    files: files,
    errors: errors,
  );
}

UefiFileFinding _finding({required bool revoked}) => UefiFileFinding(
      relativePath: 'EFI/BOOT/bootx64.efi',
      authenticodeHash: 'AA',
      flatHash: 'BB',
      architecture: 'x64',
      sbat: null,
      reasons: revoked ? const ['Authenticode 命中撤销项'] : const [],
    );

void main() {
  group('UEFI 风险确认门槛', () {
    test('没有扫描结果时不阻断', () {
      expect(needsUefiRiskAcknowledgement(null, false), isFalse);
      expect(hasUefiRisk(null), isFalse);
    });

    test('扫描到撤销项时阻断，勾选后解锁', () {
      final report = _report(files: [_finding(revoked: true)]);
      expect(needsUefiRiskAcknowledgement(report, false), isTrue);
      expect(needsUefiRiskAcknowledgement(report, true), isFalse);
    });

    test('扫描错误同样需要确认，但「未发现 EFI 文件」不算风险', () {
      final real = _report(errors: const ['DBX 快照解析失败']);
      final benign = _report(errors: const ['ISO 中未发现 EFI 引导文件']);
      final mixed = _report(errors: [
        'ISO 中未发现 EFI 引导文件',
        'DBX 快照解析失败',
      ]);
      expect(needsUefiRiskAcknowledgement(real, false), isTrue);
      expect(needsUefiRiskAcknowledgement(benign, false), isFalse);
      expect(needsUefiRiskAcknowledgement(mixed, false), isTrue);
      expect(needsUefiRiskAcknowledgement(real, true), isFalse);
    });

    test('勾选后红色风险提示仍保持可见', () {
      final report = _report(files: [_finding(revoked: true)]);
      expect(hasUefiRisk(report), isTrue);
      expect(hasUefiRisk(report) && !needsUefiRiskAcknowledgement(report, true),
          isTrue);
    });

    test('干净报告不阻断', () {
      final report = _report(files: [_finding(revoked: false)]);
      expect(report.isClean, isTrue);
      expect(needsUefiRiskAcknowledgement(report, false), isFalse);
    });
  });

  group('WTG/VHD 真机验收门槛', () {
    test('普通模式不需要额外确认', () {
      expect(needsWtgAcceptance(false, false), isFalse);
    });

    test('便携 Windows 必须确认已准备真机验收', () {
      expect(needsWtgAcceptance(true, false), isTrue);
      expect(needsWtgAcceptance(true, true), isFalse);
    });
  });
}
