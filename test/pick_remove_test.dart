import 'package:archive7/core/theme/app_theme.dart';
import 'package:archive7/core/theme/theme_extension.dart';
import 'package:archive7/ui/wizard/wizard_field.dart';
import 'package:archive7/ui/wizard/wizard_spec.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('向导已选文件可逐条移除与清空', (tester) async {
    final v = WizardValues();
    v.setPaths('f', ['/tmp/a.txt', '/tmp/b.txt', '/tmp/c.txt']);
    v.setValue('f', '/tmp/a.txt');

    await tester.pumpWidget(MaterialApp(
      theme: A7ThemeBuilder.build(A7Theme.dark, isDark: true),
      home: StatefulBuilder(
        builder: (ctx, setState) => Scaffold(
          body: SingleChildScrollView(
            child: Builder(
              builder: (ctx) => A7Field(
                context: ctx,
                values: v,
                onChanged: () => setState(() {}),
              ).pick('f', '目标文件', multi: true),
            ),
          ),
        ),
      ),
    ));
    await tester.pump();

    expect(find.text('已选 3 项'), findsWidgets);
    expect(find.byTooltip('移除该文件'), findsNWidgets(3));

    // 移除中间一项：其余保留，顺序不变。
    await tester.tap(find.byTooltip('移除该文件').at(1));
    await tester.pump();
    expect(v.paths('f'), ['/tmp/a.txt', '/tmp/c.txt']);
    expect(v.get('f'), '/tmp/a.txt');
    expect(find.byTooltip('移除该文件'), findsNWidgets(2));

    // 清空：路径与首值都归零。
    await tester.tap(find.text('清空'));
    await tester.pump();
    expect(v.paths('f'), isEmpty);
    expect(v.get('f'), '');
    expect(find.byTooltip('移除该文件'), findsNothing);
  });
}