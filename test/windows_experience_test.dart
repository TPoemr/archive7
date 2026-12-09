// Windows 体验定制 unattend.xml 生成测试（对标 Rufus src/wue.c 模板）。
import 'package:archive7/core/usb/windows_experience.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('Windows 体验定制', () {
    test('无选项 → 不生成 XML（不注入 boot.wim）', () {
      expect(const WindowsExperienceOptions().toXml(), isEmpty);
      expect(const WindowsExperienceOptions().hasAny, isFalse);
    });

    test('五项全开 → 包含 Rufus 同款字段', () {
      const w = WindowsExperienceOptions(
        bypassRequirements: true,
        bypassOnlineAccount: true,
        disableDataCollection: true,
        setLocalAccount: true,
        copyRegional: true,
        username: 'ZY',
        timeZone: 'China Standard Time',
      );
      final xml = w.toXml();
      expect(xml, contains('<?xml version="1.0" encoding="utf-8"?>'));
      expect(xml, contains('BypassTPMCheck'));
      expect(xml, contains('BypassSecureBootCheck'));
      expect(xml, contains('BypassRAMCheck'));
      expect(xml, contains('HKLM\\SYSTEM\\Setup\\LabConfig'));
      expect(xml, contains('BypassNRO'));
      expect(xml, contains('<ProtectYourPC>3</ProtectYourPC>'));
      expect(xml, contains('<Name>ZY</Name>'));
      expect(xml, contains('UABhAHMAcwB3AG8AcgBkAA==')); // 空密码初始化
      expect(xml, contains('<TimeZone>China Standard Time</TimeZone>'));
      expect(w.hasAny, isTrue);
    });

    test('Rufus 4.15/4.16 QoL 全开 → 12 项以上且写入对应策略', () {
      const w = WindowsExperienceOptions(
        removeOneDrive: true,
        removeOutlook: true,
        removeTeams: true,
        disableCopilot: true,
        disableFastStartup: true,
        disableConsumerFeatures: true,
        disableStartAds: true,
        disableNewsFeeds: true,
        hideEdgeFirstRun: true,
        restoreClassicContextMenu: true,
        moreStartPins: true,
        collapseSearchBox: true,
      );
      final xml = w.toXml();
      expect(w.selectedLabels.length, greaterThanOrEqualTo(12));
      for (final key in [
        'DisableFileSyncNGSC',
        'Remove-AppxProvisionedPackage',
        'ConfigureChatAutoInstall',
        'HiberbootEnabled',
        'TurnOffWindowsCopilot',
        'DisableWindowsConsumerFeatures',
        'SystemPaneSuggestionsEnabled',
        'AllowNewsAndInterests',
        'HideFirstRunExperience',
        '86ca1aa0-34aa-4e8b-a509-50c905bae2a2',
        'Start_Layout',
        'VisiblePlaces',
        'SearchboxTaskbarMode',
      ]) {
        expect(xml, contains(key), reason: '缺少 $key');
      }
      expect(xml, contains('<FirstLogonCommands>'));
    });

    test('CA 2023 与 AMI 兼容写入不写 unattend，但进入确认清单', () {
      const w = WindowsExperienceOptions(
        useCa2023Bootloaders: true,
        amiNtfsContinuousWrite: true,
      );
      expect(w.hasAny, isFalse);
      expect(w.toXml(), isEmpty);
      expect(w.selectedLabels, contains('CA 2023 引导器'));
      expect(w.selectedLabels, contains('AMI NTFS 连续写入'));
    });

    test('账户名清理：黑名单与非法字符', () {
      expect(WindowsExperienceOptions.sanitizeUsername('Administrator'), '');
      expect(WindowsExperienceOptions.sanitizeUsername(' admin '), 'admin');
      expect(WindowsExperienceOptions.sanitizeUsername('a b<c'), 'a_b_c');
    });

    test('非法字符先清理再写入 XML（Rufus filter_chars 同款）', () {
      const w = WindowsExperienceOptions(
        setLocalAccount: true,
        username: 'A&B',
      );
      expect(w.toXml(), contains('<Name>A_B</Name>'));
    });

    test('部分选项 → 只生成对应段落', () {
      const w = WindowsExperienceOptions(
        disableDataCollection: true,
        timeZone: 'UTC',
      );
      final xml = w.toXml();
      expect(xml, contains('ProtectYourPC'));
      expect(xml, isNot(contains('LabConfig')));
      expect(xml, isNot(contains('LocalAccount')));
    });
  });
}
