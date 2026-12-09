import 'package:archive7/core/files/volume_service.dart';
import 'package:archive7/core/theme/app_theme.dart';
import 'package:archive7/core/theme/theme_extension.dart';
import 'package:archive7/ui/views/location_picker_dialog.dart';
import 'package:archive7/ui/widgets/file_picker_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('位置选择器列出已挂载磁盘并可直接打开', (tester) async {
    final opened = <String>[];
    await tester.pumpWidget(MaterialApp(
      theme: A7ThemeBuilder.build(A7Theme.dark, isDark: true),
      home: Scaffold(
        body: LocationPickerDialog(
          onOpen: opened.add,
          volumeLoader: () async => const [
            VolumeInfo(
              device: '/dev/sdb1',
              mountPoint: '/mnt/a7usb',
              fsType: 'vfat',
              label: 'A7USB',
              removable: true,
            ),
          ],
          archiveMountLoader: () => const [],
        ),
      ),
    ));
    await tester.pumpAndSettle();

    expect(find.text('本地磁盘'), findsOneWidget);
    expect(find.text('已挂载磁盘'), findsOneWidget);
    expect(find.textContaining('A7USB（可移动）'), findsOneWidget);
    expect(find.textContaining('/mnt/a7usb'), findsOneWidget);

    await tester.tap(find.widgetWithText(FilledButton, '打开'));
    await tester.pumpAndSettle();
    expect(opened, ['/mnt/a7usb']);
  });

  testWidgets('没有已挂载卷时给出明确提示', (tester) async {
    await tester.pumpWidget(MaterialApp(
      theme: A7ThemeBuilder.build(A7Theme.dark, isDark: true),
      home: Scaffold(
        body: LocationPickerDialog(
          onOpen: (_) {},
          volumeLoader: () async => const [
            VolumeInfo(device: '/dev/sdc1', fsType: 'ext4'),
          ],
          archiveMountLoader: () => const [],
        ),
      ),
    ));
    await tester.pumpAndSettle();

    expect(find.textContaining('当前没有已挂载的磁盘'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, '打开'), findsNothing);
  });
  testWidgets('应用内文件选择器也提供本地磁盘入口', (tester) async {
    await tester.pumpWidget(MaterialApp(
      theme: A7ThemeBuilder.build(A7Theme.dark, isDark: true),
      home: const Scaffold(
        body: A7FilePickerDialog(
          title: '选择系统镜像（ISO）',
          extensions: ['iso', 'img'],
          initialDirectory: '/tmp',
        ),
      ),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('本地磁盘'), findsOneWidget);
    expect(find.text('选择系统镜像（ISO）'), findsOneWidget);
  });
}
