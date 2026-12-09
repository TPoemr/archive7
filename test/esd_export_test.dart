import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'support/env_capabilities.dart';

Future<void> _writeExecutable(String path, String body) async {
  await File(path).writeAsString(body);
  await Process.run('chmod', ['755', path]);
}

Future<ProcessResult> _runHelper(
  List<String> args, {
  required String helper,
}) =>
    Process.run(helper, args,
        environment: <String, String>{
          'PATH': Platform.environment['PATH'] ?? '/usr/bin:/bin',
          'LANG': 'C',
          'A7_FLASH_TEST': '1',
          'A7_HELPER_TEST': '1',
        },
        stdoutEncoding: utf8,
        stderrEncoding: utf8);

void main() {
  group('FAT32 下 install.esd 导出后拆分', () {
    late Directory tmp;
    late String helper;
    late String iso;
    late String mp;
    late String work;
    late String sevenZip;
    late String wimlib;

    setUp(() async {
      tmp = await Directory('/tmp').createTemp('a7usb.esd_');
      mp = '${tmp.path}/mp';
      work = '${tmp.path}/work';
      await Directory(mp).create(recursive: true);
      await Directory(work).create(recursive: true);
      iso = '${tmp.path}/windows.iso';
      await File(iso).writeAsString('fake iso');
      helper = '${Directory.current.path}/tool/a7-flash-helper';

      sevenZip = '${tmp.path}/fake7z.sh';
      await _writeExecutable(sevenZip, r'''
#!/usr/bin/env bash
cmd="$1"
case "$cmd" in
  l)
    printf 'Path = sources/install.esd\nSize = 4294967296\n'
    ;;
  x)
    mp=""; want_esd=0
    for a in "$@"; do
      case "$a" in
        -o*) mp="${a#-o}" ;;
        'sources/install.esd') want_esd=1 ;;
      esac
    done
    mkdir -p "$mp/sources"
    printf 'payload' > "$mp/efi-marker"
    if [ "$want_esd" -eq 1 ]; then
      truncate -s 4000000000 "$mp/sources/install.esd"
    fi
    ;;
esac
exit 0
''');
      wimlib = '${tmp.path}/fakewimlib.sh';
    });

    tearDown(() async {
      if (tmp.existsSync()) await tmp.delete(recursive: true);
    });

    test('未加密 ESD 导出 WIM 后生成 install.swm', () async {
      await _writeExecutable(wimlib, r'''
#!/usr/bin/env bash
cmd="$1"
case "$cmd" in
  export)
    cp /etc/hostname "$4"
    exit 0
    ;;
  split)
    mkdir -p "$(dirname "$3")"
    cp /etc/hostname "$3"
    exit 0
    ;;
esac
exit 1
''');
      final r = await _runHelper([
        'win-copy', iso, mp, sevenZip, wimlib, work, 'fat32', '1'
      ], helper: helper);
      expect(r.exitCode, 0, reason: '${r.stdout}\n${r.stderr}');
      expect('${r.stdout}', contains('ESD_EXPORT_START'));
      expect('${r.stdout}', contains('ESD_EXPORT_DONE rc=0'));
      expect(File('$mp/sources/install.swm').existsSync(), isTrue);
      expect(File('$mp/sources/install.esd').existsSync(), isFalse);
    });

    test('加密 ESD 导出失败时不留下半成品', () async {
      await _writeExecutable(wimlib, r'''
#!/usr/bin/env bash
if [ "$1" = "export" ]; then
  echo "The WIM file (or parts of it) is encrypted" >&2
  exit 1
fi
exit 1
''');
      final r = await _runHelper([
        'win-copy', iso, mp, sevenZip, wimlib, work, 'fat32', '1'
      ], helper: helper);
      expect(r.exitCode, isNot(0));
      expect('${r.stdout}', contains('ESD_EXPORT_DONE rc=1'));
      expect(File('$mp/sources/install.swm').existsSync(), isFalse);
      expect(File('$mp/sources/install.esd').existsSync(), isFalse);
    });
  }, skip: Cap.isRoot ? null : 'helper 需要 root');
}
