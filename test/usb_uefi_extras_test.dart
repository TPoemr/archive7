import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'support/env_capabilities.dart';

/// helper 的 UEFI 4.16 两个新子命令：AMI 连续写入与 CA 2023 引导器提取。
void main() {
  late Directory mount;
  final helper = '${Directory.current.path}/tool/a7-flash-helper';

  setUp(() {
    mount = Directory('/tmp/a7usb.${DateTime.now().microsecondsSinceEpoch}')
      ..createSync(recursive: true);
  });

  tearDown(() {
    if (mount.existsSync()) mount.deleteSync(recursive: true);
  });

  Future<ProcessResult> runHelper(List<String> args) => Process.run(
        'bash',
        [helper, ...args],
        environment: {
          ...Platform.environment,
          'A7_HELPER_TEST': '1',
          'LC_ALL': 'C',
        },
      );

  test('ami-prealloc 保留关键引导文件内容', () async {
    final efi = File('${mount.path}/efi/boot/bootx64.efi')
      ..createSync(recursive: true)
      ..writeAsStringSync('BOOTX64');
    final wim = File('${mount.path}/sources/boot.wim')
      ..createSync(recursive: true)
      ..writeAsStringSync('WIMDATA');

    final result = await runHelper(['ami-prealloc', mount.path]);
    expect(result.exitCode, 0, reason: '${result.stderr}');
    expect('${result.stdout}', contains('AMI_PREALLOC count=2'));
    expect(efi.readAsStringSync(), 'BOOTX64');
    expect(wim.readAsStringSync(), 'WIMDATA');
  }, skip: Cap.isRoot ? null : 'helper 需要 root');

  test('win-ca2023 从 EFI_EX/Fonts_EX 提取并去掉 _EX 后缀', () async {
    Directory('${mount.path}/sources').createSync(recursive: true);
    File('${mount.path}/sources/boot.wim').writeAsStringSync('WIM');
    final fakeWimlib = File('${mount.path}/fake-wimlib.sh')
      ..writeAsStringSync('''
#!/bin/sh
[ "\$1" = extract ] || exit 9
DEST=""
for a in "\$@"; do
  case "\$a" in --dest-dir=*) DEST=\${a#--dest-dir=} ;; esac
done
mkdir -p "\$DEST/Windows/Boot/EFI_EX" "\$DEST/Windows/Boot/Fonts_EX"
printf CA2023 > "\$DEST/Windows/Boot/EFI_EX/bootx64_ex.efi"
printf FONT > "\$DEST/Windows/Boot/Fonts_EX/test_ex.ttf"
''');
    Process.runSync('chmod', ['+x', fakeWimlib.path]);

    final result = await runHelper(
      ['win-ca2023', mount.path, fakeWimlib.path],
    );
    expect(result.exitCode, 0, reason: '${result.stderr}');
    expect('${result.stdout}', contains('CA2023_DONE count=2'));
    expect(
      File('${mount.path}/efi/boot/bootx64.efi').readAsStringSync(),
      'CA2023',
    );
    expect(
      File('${mount.path}/efi/microsoft/boot/fonts/test.ttf')
          .readAsStringSync(),
      'FONT',
    );
  }, skip: Cap.isRoot ? null : 'helper 需要 root');
}
