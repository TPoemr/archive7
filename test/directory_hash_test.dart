import 'dart:io';

import 'package:archive7/core/files/directory_hash_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('目录树哈希稳定、递归且不受根目录名称影响', () async {
    final a = await Directory.systemTemp.createTemp('a7_hash_a_');
    final b = await Directory.systemTemp.createTemp('a7_hash_b_');
    addTearDown(() {
      for (final dir in [a, b]) {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      }
    });
    for (final root in [a, b]) {
      final nested = Directory('${root.path}/nested')..createSync();
      File('${root.path}/a.txt').writeAsStringSync('alpha');
      File('${nested.path}/b.bin').writeAsBytesSync([1, 2, 3, 4]);
      Directory('${root.path}/empty').createSync();
    }

    final first = await DirectoryHashService.hashDirectory(a.path);
    final second = await DirectoryHashService.hashDirectory(b.path);
    expect(first.hashes['SHA-256'], second.hashes['SHA-256']);
    expect(first.hashes['MD5'], second.hashes['MD5']);
    expect(first.hashes['SHA-1'], second.hashes['SHA-1']);
    expect(first.hashes['CRC32'], hasLength(8));
    expect(first.files, 2);
    expect(first.folders, 2);
    expect(first.bytes, 9);

    File('${a.path}/a.txt').writeAsStringSync('changed');
    final changed = await DirectoryHashService.hashDirectory(a.path);
    expect(changed.hashes['SHA-256'], isNot(first.hashes['SHA-256']));
  });

  test('可选权限和修改时间会进入目录树哈希', () async {
    final root = await Directory.systemTemp.createTemp('a7_hash_meta_');
    addTearDown(() {
      if (root.existsSync()) root.deleteSync(recursive: true);
    });
    final file = File('${root.path}/a.txt')..writeAsStringSync('x');
    final base = await DirectoryHashService.hashDirectory(root.path);
    final withModified = await DirectoryHashService.hashDirectory(
      root.path,
      options: const DirectoryHashOptions(includeModified: true),
    );
    expect(withModified.hashes['SHA-256'], isNot(base.hashes['SHA-256']));

    if (!Platform.isWindows) {
      await Process.run('chmod', ['600', file.path]);
      final withMode = await DirectoryHashService.hashDirectory(
        root.path,
        options: const DirectoryHashOptions(includePermissions: true),
      );
      expect(withMode.hashes['SHA-256'], isNot(base.hashes['SHA-256']));
    }
  });
}
