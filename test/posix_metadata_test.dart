// 依赖真实文件系统能力（ACL / xattr / FUSE / 特权 / 时间戳设置）。
// 受限容器与部分 CI runner 不支持这些能力，因此单独打标，
// 由 dart_test.yaml 与 CI 分开运行，不阻断主门禁。
@Tags(['environment'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:archive7/core/files/posix_metadata.dart';
import 'package:archive7/engine/archive_engine.dart';
import 'package:archive7/engine/process_archive_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'support/env_capabilities.dart';

void main() {
  final engine = ProcessArchiveEngine();

  Future<Directory> tmpDir(String prefix) async {
    final d = await Directory.systemTemp.createTemp(prefix);
    addTearDown(() {
      if (d.existsSync()) d.deleteSync(recursive: true);
    });
    return d;
  }

  group('POSIX 元数据清单（真实工具）', () {
    test('7z 往返保留 ACL/xattr/硬链接/符号链接/权限/时间', () async {
      if (!await engine.isAvailable()) return;
      if (Platform.isWindows) return;
      final src = await tmpDir('a7_meta_src_');
      final out = await tmpDir('a7_meta_out_');

      final root = Directory('${src.path}/proj')..createSync();
      final file = File('${root.path}/data.txt')
        ..writeAsStringSync('posix metadata payload');
      File('${root.path}/hard.txt').createSync();
      // 硬链接：同 inode
      await Process.run('ln', ['-f', file.path, '${root.path}/hard.txt']);
      Link('${root.path}/link.txt').createSync('data.txt');
      final sub = Directory('${root.path}/sub')..createSync();
      File('${sub.path}/inner.bin').writeAsBytesSync([1, 2, 3]);

      await Process.run('chmod', ['640', file.path]);
      await Process.run('chmod', ['750', sub.path]);
      final acl = await Process.run('setfacl', ['-m', 'u:nobody:r', file.path]);
      expect(acl.exitCode, 0, reason: 'setfacl 不可用则跳过本测试前提');
      final xa = await Process.run(
        'setfattr',
        ['-n', 'user.a7test', '-v', 'hello-meta', file.path],
      );
      expect(xa.exitCode, 0);
      // 固定 mtime 便于断言
      await Process.run('touch', ['-d', '@1700000000', file.path]);

      final archive = '${src.path}/meta.7z';
      final created = await engine.create(
        inputs: [root.path],
        outputPath: archive,
        format: '7z',
        level: 1,
        preservePosixMeta: true,
      );
      expect(created.success, isTrue, reason: created.message);

      final entries = await engine.listInside(archive);
      expect(
        entries.any((e) => e.path.contains('.a7-meta/metadata.json')),
        isTrue,
        reason: '归档内必须包含元数据清单',
      );

      final extracted = await engine.extract(
        archivePath: archive,
        outputDir: out.path,
        createSubFolder: false,
        overwrite: OverwritePolicy.overwriteAll,
      );
      expect(extracted.success, isTrue, reason: extracted.message);
      expect(extracted.message, contains('POSIX 元数据已恢复'));
      expect(
        Directory('${out.path}/.a7-meta').existsSync(),
        isFalse,
        reason: '恢复后清单应从产物中移除',
      );

      final got = File('${out.path}/proj/data.txt');
      expect(got.readAsStringSync(), 'posix metadata payload');
      // 权限
      final st = await Process.run('stat', ['-c', '%a', got.path]);
      expect('${st.stdout}'.trim(), '640');
      // mtime
      final mt = await Process.run('stat', ['-c', '%Y', got.path]);
      expect('${mt.stdout}'.trim(), '1700000000');
      // ACL
      final gotAcl = await Process.run('getfacl', ['-c', got.path]);
      expect('${gotAcl.stdout}', contains('user:nobody:r--'));
      // xattr
      final gotXa =
          await Process.run('getfattr', ['-n', 'user.a7test', got.path]);
      expect('${gotXa.stdout}', contains('hello-meta'));
      // 硬链接：同 inode 且 nlink=2
      final ino1 = await Process.run('stat', ['-c', '%i', got.path]);
      final ino2 =
          await Process.run('stat', ['-c', '%i', '${out.path}/proj/hard.txt']);
      expect('${ino1.stdout}'.trim(), '${ino2.stdout}'.trim());
      // 符号链接
      final link = Link('${out.path}/proj/link.txt');
      expect(link.existsSync(), isTrue);
      expect(link.targetSync(), 'data.txt');
      // 目录权限
      final dst =
          await Process.run('stat', ['-c', '%a', '${out.path}/proj/sub']);
      expect('${dst.stdout}'.trim(), '750');
    },
        skip: Cap.reasonIfNoAcl ?? Cap.reasonIfNoMtime,
        timeout: const Timeout(Duration(minutes: 2)));

    test('ZIP 往返保留 ACL 与 xattr', () async {
      if (!await engine.isAvailable()) return;
      if (Platform.isWindows) return;
      final src = await tmpDir('a7_meta_zsrc_');
      final out = await tmpDir('a7_meta_zout_');
      final file = File('${src.path}/z.txt')..writeAsStringSync('zip meta');
      await Process.run('setfacl', ['-m', 'u:nobody:r', file.path]);
      await Process.run('setfattr', ['-n', 'user.z', '-v', 'zv', file.path]);

      final archive = '${src.path}/meta.zip';
      final created = await engine.create(
        inputs: [file.path],
        outputPath: archive,
        format: 'zip',
        level: 1,
        preservePosixMeta: true,
      );
      expect(created.success, isTrue, reason: created.message);
      final extracted = await engine.extract(
        archivePath: archive,
        outputDir: out.path,
        createSubFolder: false,
        overwrite: OverwritePolicy.overwriteAll,
      );
      expect(extracted.success, isTrue, reason: extracted.message);
      final gotAcl = await Process.run('getfacl', ['-c', '${out.path}/z.txt']);
      expect('${gotAcl.stdout}', contains('user:nobody:r--'));
      final gotXa =
          await Process.run('getfattr', ['-n', 'user.z', '${out.path}/z.txt']);
      expect('${gotXa.stdout}', contains('zv'));
    }, skip: Cap.reasonIfNoAcl, timeout: const Timeout(Duration(minutes: 2)));

    test('Windows 下请求 POSIX 元数据只警告不失败', () async {
      if (!await engine.isAvailable()) return;
      final src = await tmpDir('a7_meta_win_');
      final file = File('${src.path}/p.txt')..writeAsStringSync('plain');
      final archive = '${src.path}/plain.7z';
      final created = await engine.create(
        inputs: [file.path],
        outputPath: archive,
        format: '7z',
        level: 1,
        preservePosixMeta: true,
      );
      expect(created.success, isTrue, reason: created.message);
      expect(created.message, contains('仅支持 Linux/macOS'));
      expect(File(archive).existsSync(), isTrue);
    }, skip: !Platform.isWindows);

    test('默认不写入清单（保持普通归档兼容）', () async {
      if (!await engine.isAvailable()) return;
      final src = await tmpDir('a7_meta_plain_');
      final file = File('${src.path}/p.txt')..writeAsStringSync('plain');
      final archive = '${src.path}/plain.7z';
      final created = await engine.create(
        inputs: [file.path],
        outputPath: archive,
        format: '7z',
        level: 1,
      );
      expect(created.success, isTrue);
      final entries = await engine.listInside(archive);
      expect(entries.any((e) => e.path.contains('.a7-meta')), isFalse);
    });
  });

  group('元数据恢复诊断', () {
    test('特权失败逐条诊断并给出建议', () async {
      if (Platform.isWindows) return;
      final dir = await tmpDir('a7_meta_diag_');
      File('${dir.path}/f.txt').writeAsStringSync('diag');
      final meta = Directory('${dir.path}/.a7-meta')..createSync();
      File('${meta.path}/metadata.json').writeAsStringSync(jsonEncode({
        'schema': 1,
        'entries': [
          {
            'path': 'f.txt',
            'type': 'file',
            'mode': '644',
            'uid': 0,
            'gid': 0,
            'atime': 1700000000,
            'mtime': 1700000000,
            'xattrs': {'security.a7': '0sAA=='},
          },
        ],
      }));

      final report = await PosixMetadataService.restoreIfPresent(dir.path);
      expect(report, isNotNull);
      // 非 root 下 chown 0:0 与 security.* xattr 必然失败 → 明确诊断
      expect(report!.hasIssues, isTrue);
      final owner = report.issues.where((i) => i.stage == 'owner');
      final xattr = report.issues.where((i) => i.stage == 'xattr');
      expect(owner, isNotEmpty);
      expect(owner.first.advice, contains('root'));
      expect(xattr, isNotEmpty);
      expect(xattr.first.advice, contains('CAP_SYS_ADMIN'));
      expect(report.summary(), contains('失败'));
      // 清单恢复后移除
      expect(meta.existsSync(), isFalse);
    }, skip: Cap.reasonIfRootPrivileged);

    test('清单路径穿越被拒绝', () async {
      if (Platform.isWindows) return;
      final dir = await tmpDir('a7_meta_evil_');
      final meta = Directory('${dir.path}/.a7-meta')..createSync();
      File('${meta.path}/metadata.json').writeAsStringSync(jsonEncode({
        'schema': 1,
        'entries': [
          {
            'path': '../evil.txt',
            'type': 'file',
            'mode': '777',
            'uid': 1000,
            'gid': 1000,
            'atime': 0,
            'mtime': 0,
          },
        ],
      }));
      final report = await PosixMetadataService.restoreIfPresent(dir.path);
      expect(report, isNotNull);
      expect(report!.issues.any((i) => i.detail.contains('越界')), isTrue);
      expect(File('${dir.parent.path}/evil.txt').existsSync(), isFalse);
    });

    test('无清单的普通目录不做任何操作', () async {
      final dir = await tmpDir('a7_meta_none_');
      File('${dir.path}/a.txt').writeAsStringSync('x');
      expect(await PosixMetadataService.restoreIfPresent(dir.path), isNull);
    });
  });
}
