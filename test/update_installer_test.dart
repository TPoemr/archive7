import 'dart:io';

import 'package:archive7/core/search/bundled_tool_resolver.dart';
import 'package:archive7/core/update/update_installer.dart';
import 'package:flutter_test/flutter_test.dart';

/// 应用内安装替换与回滚的真实目录测试。
///
/// 用临时目录 + bsdtar 造真实归档，验证：
/// 1. 合法 bundle 安装后目录切换成功，并保留旧版本备份；
/// 2. 备份可回滚；
/// 3. 结构非法的包会被拒绝，且不破坏当前安装。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;
  final bsdtar = BundledToolResolver.execute('bsdtar');

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('a7_installer_test_');
  });

  tearDown(() async {
    if (tmp.existsSync()) await tmp.delete(recursive: true);
  });

  Future<Directory> makeSource(String marker) async {
    final src =
        Directory('${tmp.path}/src-${DateTime.now().microsecondsSinceEpoch}')
          ..createSync(recursive: true);
    File('${src.path}/archive7').writeAsStringSync(marker);
    File('${src.path}/lib/libapp.so').createSync(recursive: true);
    File('${src.path}/data/flutter_assets/AssetManifest.json')
      ..createSync(recursive: true)
      ..writeAsStringSync('{}');
    return src;
  }

  Future<Directory> makeInstalled(String marker) async {
    final root = Directory('${tmp.path}/installed')
      ..createSync(recursive: true);
    File('${root.path}/archive7').writeAsStringSync(marker);
    File('${root.path}/lib/libapp.so').createSync(recursive: true);
    File('${root.path}/data/flutter_assets/AssetManifest.json')
      ..createSync(recursive: true)
      ..writeAsStringSync('{}');
    return root;
  }

  Future<String?> makeArchive(Directory source) async {
    if (bsdtar == null) return null;
    final archive =
        '${tmp.path}/update-${DateTime.now().microsecondsSinceEpoch}.tar.gz';
    final r = await Process.run(bsdtar, [
      '-aczf',
      archive,
      '-C',
      source.path,
      '.',
    ]);
    expect(r.exitCode, 0, reason: r.stderr.toString());
    return archive;
  }

  test('真实 bundle 安装成功后旧版本进入备份目录', () async {
    final root = await makeInstalled('OLD');
    final src = await makeSource('NEW');
    final archive = await makeArchive(src);
    if (archive == null) {
      markTestSkipped('bsdtar is unavailable');
      return;
    }
    final installer = UpdateInstaller(installRoot: root.path);

    final result = await installer.installTarGz(
      archive,
      versionLabel: '8.0.0',
    );

    expect(result.ok, isTrue, reason: result.message);
    expect(result.needsRestart, isTrue);
    expect(File('${root.path}/archive7').readAsStringSync(), 'NEW');
    expect(result.backupPath, contains('.a7-backup-8.0.0-'));
    expect(
      File('${result.backupPath}/archive7').readAsStringSync(),
      'OLD',
    );
  }, skip: !Platform.isLinux);

  test('安装后的备份可以回滚到旧版本', () async {
    final root = await makeInstalled('OLD');
    final src = await makeSource('NEW');
    final archive = await makeArchive(src);
    if (archive == null) {
      markTestSkipped('bsdtar is unavailable');
      return;
    }
    final installer = UpdateInstaller(installRoot: root.path);
    final installed = await installer.installTarGz(archive);
    expect(installed.ok, isTrue, reason: installed.message);

    final rolled = await installer.rollback(installed.backupPath);
    expect(rolled.ok, isTrue, reason: rolled.message);
    expect(File('${root.path}/archive7').readAsStringSync(), 'OLD');
    expect(rolled.needsRestart, isTrue);
  }, skip: !Platform.isLinux);

  test('非法 bundle 被拒绝且不影响当前安装', () async {
    final root = await makeInstalled('KEEP');
    final bad = Directory('${tmp.path}/bad')..createSync(recursive: true);
    File('${bad.path}/archive7').writeAsStringSync('BROKEN');
    final archive = await makeArchive(bad);
    if (archive == null) {
      markTestSkipped('bsdtar is unavailable');
      return;
    }

    final result =
        await UpdateInstaller(installRoot: root.path).installTarGz(archive);

    expect(result.ok, isFalse);
    expect(result.message, contains('缺少'));
    expect(File('${root.path}/archive7').readAsStringSync(), 'KEEP');
  }, skip: !Platform.isLinux);

  test('不存在的备份目录明确拒绝回滚', () async {
    final result = await UpdateInstaller(installRoot: '${tmp.path}/none')
        .rollback('${tmp.path}/missing-backup');
    expect(result.ok, isFalse);
    expect(result.message, contains('备份目录不存在'));
  });
}
