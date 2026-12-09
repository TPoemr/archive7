import 'dart:io';
import 'dart:typed_data';

import 'package:archive7/core/search/bundled_tool_resolver.dart';
import 'package:archive7/engine/archive_engine.dart';
import 'package:archive7/engine/process_archive_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// WIM PE/启动卷 与 ISO UDF/多会话/混合启动 专项验证。
///
/// 全部使用真实 wimlib-imagex / xorriso / genisoimage 构造夹具并走
/// 引擎真实编辑路径。真实 Windows PE 开机引导与 UDF 写入能力需要
/// Windows 真机/完整工具链；本套件验证 Linux 侧可验证的全部结构属性。
void main() {
  final engine = ProcessArchiveEngine();

  Future<Directory> tmpDir(String prefix) async {
    final d = await Directory.systemTemp.createTemp(prefix);
    addTearDown(() {
      if (d.existsSync()) d.deleteSync(recursive: true);
    });
    return d;
  }

  String toolArgument(String argument) {
    if (!Platform.isWindows) return argument;
    final normalized = argument.replaceAll('\\', '/');
    final stdio = RegExp(r'^stdio:([A-Za-z]:/)(.*)$').firstMatch(normalized);
    if (stdio != null) {
      return 'stdio:/cygdrive/${stdio.group(1)![0].toLowerCase()}/${stdio.group(2)}';
    }
    if (RegExp(r'^[A-Za-z]:/').hasMatch(normalized)) {
      return '/cygdrive/${normalized[0].toLowerCase()}/${normalized.substring(3)}';
    }
    return normalized;
  }

  Future<ProcessResult> run(String tool, List<String> args) {
    final name = p.basename(tool).toLowerCase();
    final toolName = name.startsWith('wimlib')
        ? 'wimlib-imagex'
        : name.startsWith('xorriso')
            ? 'xorriso'
            : null;
    return Process.run(
      tool,
      toolName == 'xorriso' ? args.map(toolArgument).toList() : args,
      environment: BundledToolResolver.processEnvironment(tool: toolName),
    );
  }

  final bootIndex = RegExp(r'Boot Index:\s+(\d+)');
  final imageCount = RegExp(r'Image Count:\s+(\d+)');

  group('WIM PE/启动卷专项', () {
    test('boot index 在捕获/编辑/校验/应用全链路保留', () async {
      final tool = BundledToolResolver.execute('wimlib-imagex');
      if (tool == null) return;
      final tmp = await tmpDir('a7_wim_pe_');

      // 合成 PE 启动卷布局（真实 boot.wim 的关键目录结构）。
      final vol = Directory('${tmp.path}/pevol')..createSync();
      Directory('${vol.path}/Windows/Boot/DVD/PC').createSync(recursive: true);
      Directory('${vol.path}/Windows/System32').createSync(recursive: true);
      Directory('${vol.path}/Boot').createSync(recursive: true);
      Directory('${vol.path}/sources').createSync(recursive: true);
      final etfs = File('${vol.path}/Windows/Boot/DVD/PC/etfsboot.com')
        ..writeAsBytesSync(List.generate(2048, (i) => i % 256));
      final bcd = File('${vol.path}/Boot/BCD')
        ..writeAsBytesSync(List.generate(4096, (i) => (i * 7) % 256));
      File('${vol.path}/Windows/System32/winload.exe')
          .writeAsBytesSync(List.generate(1024, (i) => (i * 13) % 256));
      File('${vol.path}/sources/boot.wim.marker')
          .writeAsStringSync('boot volume marker');

      final archive = '${tmp.path}/pe.wim';
      final cap = await run(tool, [
        'capture',
        vol.path,
        archive,
        'ARCHIVE7 PE Boot',
        '--boot',
        '--check',
        '--compress=LZX',
      ]);
      expect(cap.exitCode, 0, reason: '${cap.stderr}');
      final info0 = await run(tool, ['info', archive]);
      expect(bootIndex.firstMatch('${info0.stdout}')?.group(1), '1');

      // 引擎真实编辑路径：添加文件后 boot index 必须保留。
      final added = File('${tmp.path}/patch.dll')
        ..writeAsBytesSync(List.generate(512, (i) => i % 251));
      final output = '${tmp.path}/pe-edited.wim';
      final edit = await engine.editArchive(ArchiveEditRequest(
        archivePath: archive,
        outputPath: output,
        addPaths: [added.path],
      ));
      expect(edit.success, isTrue, reason: edit.message);

      final info1 = await run(tool, ['info', output]);
      expect(bootIndex.firstMatch('${info1.stdout}')?.group(1), '1',
          reason: '编辑后 WIM 启动索引丢失');
      final verify = await run(tool, ['verify', output]);
      expect(verify.exitCode, 0, reason: '${verify.stderr}');
      final dir = await run(tool, ['dir', output, '1']);
      expect('${dir.stdout}', contains('patch.dll'));
      expect('${dir.stdout}', contains('etfsboot.com'));

      // 应用回磁盘，启动关键文件逐字节一致。
      final applied = '${tmp.path}/applied';
      final apply = await run(tool, ['apply', output, '1', applied]);
      expect(apply.exitCode, 0, reason: '${apply.stderr}');
      expect(
        File('$applied/Windows/Boot/DVD/PC/etfsboot.com').readAsBytesSync(),
        etfs.readAsBytesSync(),
      );
      expect(
        File('$applied/Boot/BCD').readAsBytesSync(),
        bcd.readAsBytesSync(),
      );
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('多镜像 WIM 的 boot index 指向第二镜像且编辑不串镜像', () async {
      final tool = BundledToolResolver.execute('wimlib-imagex');
      if (tool == null) return;
      final tmp = await tmpDir('a7_wim_multi_');
      final vol1 = Directory('${tmp.path}/vol1')..createSync();
      File('${vol1.path}/install.txt').writeAsStringSync('image one');
      final vol2 = Directory('${tmp.path}/vol2')..createSync();
      Directory('${vol2.path}/Windows/Boot').createSync(recursive: true);
      File('${vol2.path}/Windows/Boot/bootmgr')
          .writeAsBytesSync(List.generate(256, (i) => i));

      final archive = '${tmp.path}/multi.wim';
      final c1 = await run(tool, ['capture', vol1.path, archive, 'Install']);
      expect(c1.exitCode, 0, reason: '${c1.stderr}');
      final c2 = await run(
        tool,
        ['append', vol2.path, archive, 'PE Boot', '--boot', '--check'],
      );
      expect(c2.exitCode, 0, reason: '${c2.stderr}');
      final info0 = await run(tool, ['info', archive]);
      expect(bootIndex.firstMatch('${info0.stdout}')?.group(1), '2');

      final added = File('${tmp.path}/bootfix.dll')..writeAsStringSync('fix');
      final output = '${tmp.path}/multi-edited.wim';
      final edit = await engine.editArchive(ArchiveEditRequest(
        archivePath: archive,
        outputPath: output,
        addPaths: [added.path],
        imageIndex: 2,
      ));
      expect(edit.success, isTrue, reason: edit.message);

      final info1 = await run(tool, ['info', output]);
      expect(bootIndex.firstMatch('${info1.stdout}')?.group(1), '2');
      expect(imageCount.firstMatch('${info1.stdout}')?.group(1), '2');
      final dir2 = await run(tool, ['dir', output, '2']);
      expect('${dir2.stdout}', contains('bootfix.dll'));
      final dir1 = await run(tool, ['dir', output, '1']);
      expect('${dir1.stdout}', contains('install.txt'));
      expect('${dir1.stdout}', isNot(contains('bootfix.dll')));
    }, timeout: const Timeout(Duration(minutes: 3)));
  });

  group('ISO UDF/多会话/混合启动专项', () {
    /// 最小 El Torito 引导映像（带 0x55AA 签名），必须位于源树内。
    void bootImage(Directory src) {
      final bytes = Uint8List(2048);
      bytes[510] = 0x55;
      bytes[511] = 0xAA;
      File('${src.path}/boot.img').writeAsBytesSync(bytes);
    }

    Directory content(Directory tmp, String session) {
      final dir = Directory('${tmp.path}/$session')..createSync();
      File('${dir.path}/$session.txt').writeAsStringSync('payload $session');
      Directory('${dir.path}/sub').createSync();
      File('${dir.path}/sub/data.bin')
          .writeAsBytesSync(List.generate(4096, (i) => i % 256));
      return dir;
    }

    Future<String> listFiles(String tool, String iso) async {
      final r = await run(
          tool, ['-indev', iso, '-find', '/', '-exec', 'report_lba', '--']);
      return '${r.stdout}';
    }

    test('El Torito 引导信息与卷标在引擎编辑后保留', () async {
      final tool = BundledToolResolver.execute('xorriso');
      if (tool == null) return;
      final tmp = await tmpDir('a7_iso_eltorito_');
      final src = content(tmp, 's1');
      bootImage(src);
      final iso = '${tmp.path}/boot.iso';
      final mk = await run(tool, [
        '-as',
        'mkisofs',
        '-o',
        iso,
        '-V',
        'A7BOOT',
        '-b',
        'boot.img',
        '-no-emul-boot',
        '-boot-load-size',
        '4',
        '-boot-info-table',
        '-J',
        '-r',
        src.path,
      ]);
      expect(mk.exitCode, 0, reason: '${mk.stderr}');
      final rep0 =
          await run(tool, ['-indev', iso, '-report_el_torito', 'as_mkisofs']);
      expect('${rep0.stdout}', contains('-b'));

      final added = File('${tmp.path}/added.txt')..writeAsStringSync('added');
      final output = '${tmp.path}/boot-edited.iso';
      final edit = await engine.editArchive(ArchiveEditRequest(
        archivePath: iso,
        outputPath: output,
        addPaths: [added.path],
      ));
      expect(edit.success, isTrue, reason: edit.message);

      final rep1 = await run(
          tool, ['-indev', output, '-report_el_torito', 'as_mkisofs']);
      expect('${rep1.stdout}', contains('-b'), reason: '编辑后 El Torito 引导目录丢失');
      final toc = await run(tool, ['-indev', output, '-toc']);
      expect('${toc.stdout}', contains('A7BOOT'), reason: '卷标丢失');
      final listing = await listFiles(tool, output);
      expect(listing, contains('added.txt'));
      expect(listing, contains('s1.txt'));
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('UDF 桥接盘可识别；引擎编辑保数据（UDF 写入受工具链限制）', () async {
      if (!Platform.isLinux) return;
      final tool = BundledToolResolver.execute('xorriso');
      if (tool == null) return;
      // 随包 xorriso 的 libisofs 未启用 UDF 写入（-udf 不支持），
      // 用系统 genisoimage 构造 UDF/ISO9660 桥接夹具。
      final gen = await Process.run('which', ['genisoimage']);
      if (gen.exitCode != 0) return;
      final tmp = await tmpDir('a7_iso_udf_');
      final src = content(tmp, 'udfsrc');
      final iso = '${tmp.path}/udf.iso';
      final mk = await Process.run(
        'genisoimage',
        ['-udf', '-o', iso, src.path],
        environment: BundledToolResolver.processEnvironment(tool: 'xorriso'),
      );
      expect(mk.exitCode, 0, reason: '${mk.stderr}');
      final type0 =
          await Process.run('blkid', ['-o', 'value', '-s', 'TYPE', iso]);
      expect('${type0.stdout}'.trim(), 'udf', reason: '夹具必须是 UDF');

      final added = File('${tmp.path}/udf-added.txt')..writeAsStringSync('u');
      final output = '${tmp.path}/udf-edited.iso';
      final edit = await engine.editArchive(ArchiveEditRequest(
        archivePath: iso,
        outputPath: output,
        addPaths: [added.path],
      ));
      expect(edit.success, isTrue, reason: edit.message);
      final listing = (await listFiles(tool, output)).toLowerCase();
      expect(listing, contains('udf-added.txt'));
      expect(listing, contains('udfsrc.txt'), reason: '编辑后 UDF 盘数据丢失');
      // 记录编辑后的文件系统类型：xorriso 重写只产出 ISO9660，
      // UDF 命名空间会丢失 —— 这是已验证的工具链限制。
      final type1 =
          await Process.run('blkid', ['-o', 'value', '-s', 'TYPE', output]);
      final before = '${type0.stdout}'.trim();
      final after = '${type1.stdout}'.trim();
      // ignore: avoid_print
      print('UDF-FINDING: before=$before after=$after');
      expect(['udf', 'iso9660'], contains(after));
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('多会话：两会话数据完整；引擎编辑后数据不丢', () async {
      final tool = BundledToolResolver.execute('xorriso');
      if (tool == null) return;
      final tmp = await tmpDir('a7_iso_multisession_');
      final s1 = content(tmp, 'session1');
      final iso = '${tmp.path}/ms.iso';
      // 原生 xorriso 写入使文件成为可追加介质，才能产生真实多会话。
      final mk =
          await run(tool, ['-outdev', iso, '-map', s1.path, '/', '-commit']);
      expect(mk.exitCode, 0, reason: '${mk.stderr}');
      final s2 = content(tmp, 'session2');
      final append = await run(
          tool, ['-dev', iso, '-map', s2.path, '/session2', '-commit']);
      expect(append.exitCode, 0, reason: '${append.stderr}');
      final toc0 = await run(tool, ['-indev', iso, '-toc']);
      expect('${toc0.stdout}', contains('2 sessions'), reason: '应存在两个会话');
      final list0 = await listFiles(tool, iso);
      expect(list0, contains('session1.txt'));
      expect(list0, contains('session2/session2.txt'));

      final added = File('${tmp.path}/ms-added.txt')..writeAsStringSync('m');
      final output = '${tmp.path}/ms-edited.iso';
      final edit = await engine.editArchive(ArchiveEditRequest(
        archivePath: iso,
        outputPath: output,
        addPaths: [added.path],
      ));
      expect(edit.success, isTrue, reason: edit.message);
      final list1 = await listFiles(tool, output);
      expect(list1, contains('session1.txt'), reason: '编辑后会话 1 数据丢失');
      expect(list1, contains('session2/session2.txt'), reason: '编辑后会话 2 数据丢失');
      expect(list1, contains('ms-added.txt'));
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('isohybrid 系统区（MBR）在引擎编辑后保留', () async {
      final tool = BundledToolResolver.execute('xorriso');
      if (tool == null) return;
      final tmp = await tmpDir('a7_iso_hybrid_');
      final src = content(tmp, 'hyb');
      bootImage(src);

      // 432 字节 MBR 模板：分区表 + 0x55AA 签名。
      // 真实发行版使用 syslinux isohdpfx.bin 的引导代码；此处验证
      // xorriso 写入/引擎保留系统区的结构能力（引导代码需真机验证）。
      final sector = Uint8List(512);
      sector[446] = 0x80; // 分区项 1：启动标志
      sector[450] = 0x17; // isohybrid 惯用分区类型
      sector[510] = 0x55;
      sector[511] = 0xAA;
      final template = File('${tmp.path}/mbr.tpl')
        ..writeAsBytesSync(sector.sublist(0, 432));

      final iso = '${tmp.path}/hybrid.iso';
      final mk = await run(tool, [
        '-as',
        'mkisofs',
        '-o',
        iso,
        '-isohybrid-mbr',
        template.path,
        '-b',
        'boot.img',
        '-no-emul-boot',
        '-boot-load-size',
        '4',
        '-J',
        '-r',
        src.path,
      ]);
      expect(mk.exitCode, 0, reason: '${mk.stderr}');

      Uint8List sector0(String path) {
        final f = File(path).openSync();
        try {
          return f.readSync(512);
        } finally {
          f.closeSync();
        }
      }

      final s0 = sector0(iso);
      expect(s0[510], 0x55, reason: 'isohybrid MBR 签名缺失');
      expect(s0[511], 0xAA);
      final rep0 =
          await run(tool, ['-indev', iso, '-report_system_area', 'plain']);
      expect('${rep0.stdout}'.toUpperCase(), contains('MBR'));

      final added = File('${tmp.path}/hyb-added.txt')..writeAsStringSync('h');
      final output = '${tmp.path}/hybrid-edited.iso';
      final edit = await engine.editArchive(ArchiveEditRequest(
        archivePath: iso,
        outputPath: output,
        addPaths: [added.path],
      ));
      expect(edit.success, isTrue, reason: edit.message);

      final s1 = sector0(output);
      expect(s1[510], 0x55, reason: '编辑后 isohybrid MBR 签名丢失');
      expect(s1[511], 0xAA);
      // 分区项 1 必须重建为可引导的 isohybrid 分区（类型 0x17）。
      expect(s1[446], 0x80, reason: '编辑后 MBR 分区启动标志丢失');
      expect(s1[450], 0x17, reason: '编辑后 isohybrid 分区类型丢失');
      final rep1 =
          await run(tool, ['-indev', output, '-report_system_area', 'plain']);
      expect('${rep1.stdout}'.toUpperCase(), contains('MBR'),
          reason: '编辑后系统区丢失');
    }, timeout: const Timeout(Duration(minutes: 3)));
  });
}
