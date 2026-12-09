import 'package:archive7/core/files/volume_service.dart';
import 'package:archive7/core/theme/app_theme.dart';
import 'package:archive7/core/theme/theme_extension.dart';
import 'package:archive7/ui/views/volume_manager_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('已挂载卷可在应用内直接打开', (tester) async {
    final opened = <String>[];
    await tester.pumpWidget(MaterialApp(
      theme: A7ThemeBuilder.build(A7Theme.dark, isDark: true),
      home: Scaffold(
        body: VolumeManagerDialog(
          loader: () async => const [
            VolumeInfo(
              device: '/dev/sdb1',
              mountPoint: '/mnt/a7test',
              fsType: 'vfat',
              label: 'A7TEST',
              removable: true,
            ),
          ],
          onOpenInApp: opened.add,
        ),
      ),
    ));
    await tester.pumpAndSettle();

    expect(find.byTooltip('在应用中打开：/mnt/a7test'), findsOneWidget);
    expect(find.byTooltip('在文件管理器中打开：/mnt/a7test'), findsOneWidget);

    await tester.tap(find.byTooltip('在应用中打开：/mnt/a7test'));
    await tester.pumpAndSettle();
    expect(opened, ['/mnt/a7test']);
  });

  testWidgets('未挂载卷不提供打开入口', (tester) async {
    await tester.pumpWidget(MaterialApp(
      theme: A7ThemeBuilder.build(A7Theme.dark, isDark: true),
      home: Scaffold(
        body: VolumeManagerDialog(
          loader: () async => const [
            VolumeInfo(device: '/dev/sdc1', fsType: 'ext4', removable: true),
          ],
        ),
      ),
    ));
    await tester.pumpAndSettle();

    expect(find.byTooltip('在应用中打开：/dev/sdc1'), findsNothing);
    expect(find.widgetWithText(FilledButton, '挂载'), findsOneWidget);
  });
}
