import 'dart:io';

import 'package:archive7/core/search/bundled_tool_resolver.dart';
import 'package:flutter_test/flutter_test.dart';

/// OCR 语言配置测试。
///
/// 断言同时覆盖「已装语言包」与「未装语言包」两种环境：沙箱内可能没有
/// tessdata，此时解析必须回退而不是产出不可用的 `-l` 参数。
void main() {
  group('OCR 语言解析', () {
    test('可用语言列表与 tessdata 实际内容一致', () {
      final available = BundledToolResolver.availableOcrLanguages();
      final dir = BundledToolResolver.tessdataDir;

      if (dir == null) {
        expect(available, isEmpty, reason: '没有 tessdata 目录时应为空');
        return;
      }

      // 目录存在时，列表必须与磁盘上的 .traineddata 一一对应。
      final onDisk = Directory(dir)
          .listSync(followLinks: false)
          .whereType<File>()
          .map((f) => f.uri.pathSegments.last)
          .where((n) => n.endsWith('.traineddata'))
          .map((n) => n.substring(0, n.length - '.traineddata'.length))
          .where((c) => c.isNotEmpty && c != 'osd')
          .toList()
        ..sort();
      expect(available, onDisk);
      // osd 是方向检测数据，不是语言。
      expect(available, isNot(contains('osd')));
    });

    test('空输入回退到自动首选语言', () {
      final preferred = BundledToolResolver.preferredOcrLanguages();
      expect(BundledToolResolver.resolveOcrLanguages(null), preferred);
      expect(BundledToolResolver.resolveOcrLanguages(''), preferred);
      expect(BundledToolResolver.resolveOcrLanguages('   '), preferred);
      // 纯分隔符同样视为空。
      expect(BundledToolResolver.resolveOcrLanguages(',+;'), preferred);
    });

    test('多语言按 + 拼接，重复项被去重', () {
      final resolved = BundledToolResolver.resolveOcrLanguages('chi_sim,eng');
      final parts = resolved.split('+');
      expect(parts.toSet().length, parts.length, reason: '不应出现重复语言');
      expect(resolved, isNot(contains(',')));
      expect(resolved, isNot(contains(' ')));
    });

    test('多种分隔符等价：逗号 / 加号 / 分号 / 空格', () {
      final a = BundledToolResolver.resolveOcrLanguages('chi_sim,eng');
      final b = BundledToolResolver.resolveOcrLanguages('chi_sim+eng');
      final c = BundledToolResolver.resolveOcrLanguages('chi_sim;eng');
      final d = BundledToolResolver.resolveOcrLanguages(' chi_sim , eng ');
      expect(b, a);
      expect(c, a);
      expect(d, a);
    });

    test('未安装的语言被剔除，不会传给 tesseract', () {
      final available = BundledToolResolver.availableOcrLanguages();
      if (available.isEmpty) {
        // 没有 tessdata 时无法校验，按用户选择原样使用。
        expect(
          BundledToolResolver.resolveOcrLanguages('chi_sim,eng'),
          'chi_sim+eng',
        );
        return;
      }

      const definitelyMissing = 'zzz_not_a_language';
      expect(available, isNot(contains(definitelyMissing)));
      final resolved = BundledToolResolver.resolveOcrLanguages(
          '$definitelyMissing,${available.first}');
      expect(resolved, isNot(contains(definitelyMissing)));
      expect(resolved, contains(available.first));
    });

    test('全部语言都不可用时回退，而不是给出空的 -l', () {
      final available = BundledToolResolver.availableOcrLanguages();
      if (available.isEmpty) return;

      final resolved = BundledToolResolver.resolveOcrLanguages(
          'zzz_missing_a,zzz_missing_b');
      expect(resolved, isNotEmpty);
      expect(resolved, BundledToolResolver.preferredOcrLanguages());
    });
  });

  group('OCR 语言显示名', () {
    test('常用语言有中文名，未知代码原样返回', () {
      expect(BundledToolResolver.ocrLanguageLabel('chi_sim'), '简体中文');
      expect(BundledToolResolver.ocrLanguageLabel('chi_tra'), '繁体中文');
      expect(BundledToolResolver.ocrLanguageLabel('eng'), '英语');
      expect(BundledToolResolver.ocrLanguageLabel('jpn'), '日语');
      expect(BundledToolResolver.ocrLanguageLabel('kor'), '韩语');
      // 未收录的代码不猜测、不报错。
      expect(
        BundledToolResolver.ocrLanguageLabel('xyz_unknown'),
        'xyz_unknown',
      );
    });
  });
}
