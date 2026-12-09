import 'package:archive7/core/state/app_state.dart';
import 'package:archive7/core/state/preferences_service.dart';
import 'package:archive7/core/state/catalog.dart';
import 'package:archive7/ui/wizard/wizard_blocks.dart';
import 'package:archive7/ui/wizard/wizard_spec.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('压缩预设', () {
    test('预设携带真实参数且摘要可读', () {
      final p = A7Catalog.presets.firstWhere((e) => e.name == '机密文档');
      expect(p.encryptContent, isTrue);
      expect(p.encryptNames, isTrue);
      expect(p.summary, contains('AES-256'));
      expect(p.summary, contains('L9'));
    });

    test('applyPreset 写入默认参数并持久化', () {
      final prefs = PreferencesService.memory();
      final st = AppState(prefs: prefs);
      addTearDown(st.dispose);

      final p = A7Catalog.presets.firstWhere((e) => e.name == '视频分发');
      st.applyPreset(p);

      expect(st.defaultFormat, p.fmt);
      expect(st.defaultLevel, p.lvl);
      expect(prefs.getString(PreferencesService.kDefaultFormat), p.fmt);
      expect(prefs.getString(PreferencesService.kDefaultLevel), '${p.lvl}');
    });

    test('默认参数在重启后恢复', () {
      final prefs = PreferencesService.memory();
      final st1 = AppState(prefs: prefs);
      st1.applyPreset(A7Catalog.presets.firstWhere((e) => e.name == '源码归档'));
      st1.dispose();

      final st2 = AppState(prefs: prefs);
      addTearDown(st2.dispose);
      st2.restoreFromPrefs();
      expect(st2.defaultFormat, '7z');
      expect(st2.defaultLevel, 6);
    });
  });

  group('智能命名', () {
    test('基于源文件名与日期生成', () {
      final v = WizardValues();
      v.setPaths('f', ['/home/user/reports/季度总结.docx']);
      final name = A7WizardBlocks.suggestArchiveName(v);
      expect(name.startsWith('季度总结_'), isTrue);
      expect(name.endsWith('.docx'), isFalse);
      // 形如 季度总结_20261119
      expect(RegExp(r'^季度总结_\d{8}$').hasMatch(name), isTrue);
    });

    test('无源文件时回退到通用名', () {
      final name = A7WizardBlocks.suggestArchiveName(WizardValues());
      expect(name.startsWith('归档_'), isTrue);
      expect(RegExp(r'^归档_\d{8}$').hasMatch(name), isTrue);
    });

    test('Windows 反斜杠路径也能正确取名', () {
      final v = WizardValues();
      v.setPaths('f', [r'C:\Users\me\photos\旅行照片.jpg']);
      final name = A7WizardBlocks.suggestArchiveName(v);
      expect(name.startsWith('旅行照片_'), isTrue);
    });
  });
}
