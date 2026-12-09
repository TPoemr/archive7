import 'package:archive7/core/usb/wim_edition.dart';
import 'package:archive7/core/usb/windows_experience.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('WUE 区域 / 键盘 / OOBE 语言', () {
    test('从 LANG 推导 Windows locale 五项', () {
      final info =
          WindowsExperienceOptions.detectWindowsLocale({'LANG': 'zh_CN.UTF-8'});
      expect(info.inputLocale, '0804:00000804');
      expect(info.systemLocale, 'zh-CN');
      expect(info.userLocale, 'zh-CN');
      expect(info.uiLanguage, 'zh-CN');
      expect(info.uiLanguageFallback, 'zh-CN');
    });

    test('勾选后写入 International-Core 段', () {
      const locale = WindowsLocaleInfo(
        inputLocale: '0804:00000804',
        systemLocale: 'zh-CN',
        userLocale: 'zh-CN',
        uiLanguage: 'zh-CN',
        uiLanguageFallback: 'zh-CN',
      );
      final xml = WindowsExperienceOptions(
        copyLocale: true,
        inputLocale: locale.inputLocale,
        systemLocale: locale.systemLocale,
        userLocale: locale.userLocale,
        uiLanguage: locale.uiLanguage,
        uiLanguageFallback: locale.uiLanguageFallback,
      ).toXml();
      expect(xml, contains('Microsoft-Windows-International-Core'));
      expect(xml, contains('<InputLocale>0804:00000804</InputLocale>'));
      expect(xml, contains('<SystemLocale>zh-CN</SystemLocale>'));
      expect(xml, contains('<UILanguageFallback>zh-CN</UILanguageFallback>'));
    });

    test('未勾选时不生成 International-Core 段', () {
      const options = WindowsExperienceOptions(bypassRequirements: true);
      final xml = options.toXml();
      expect(xml, isNot(contains('Microsoft-Windows-International-Core')));
      expect(xml, contains('BypassTPMCheck'));
    });
  });

  group('WIM edition 解析', () {
    const sample = '''
<WIM>
  <IMAGE INDEX="1">
    <NAME>Windows 11 Home</NAME>
    <DISPLAYNAME>Windows 11 家庭版</DISPLAYNAME>
  </IMAGE>
  <IMAGE INDEX="2">
    <NAME>Windows 11 Pro</NAME>
    <DESCRIPTION>专业版</DESCRIPTION>
  </IMAGE>
  <IMAGE INDEX="0"><NAME>无效索引</NAME></IMAGE>
</WIM>
''';

    test('解析 INDEX / NAME / DISPLAYNAME，并按索引排序', () {
      final editions = parseWimEditions(sample);
      expect(editions.length, 2);
      expect(editions[0].index, 1);
      expect(editions[0].label, 'Windows 11 家庭版');
      expect(editions[1].index, 2);
      expect(editions[1].label, '专业版');
    });

    test('无有效 IMAGE 时返回空列表', () {
      expect(parseWimEditions('<WIM><IMAGE INDEX="x"/></WIM>'), isEmpty);
    });
  });
}
