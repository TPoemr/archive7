// 依赖真实文件系统能力（ACL / xattr / FUSE / 特权 / 时间戳设置）。
// 受限容器与部分 CI runner 不支持这些能力，因此单独打标，
// 由 dart_test.yaml 与 CI 分开运行，不阻断主门禁。
@Tags(['environment'])
library;

import 'dart:io';

import 'package:archive7/core/state/app_state.dart';
import 'package:archive7/core/state/preferences_service.dart';
import 'package:archive7/core/trash/recycle_scanner.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'support/env_capabilities.dart';

void main() {
  Future<Directory> tmpDir(String prefix) async {
    final d = await Directory.systemTemp.createTemp(prefix);
    addTearDown(() => _deleteDirectory(d));
    return d;
  }

  test('同大小同头部但尾部不同的文件不得被判重复', () async {
    final tmp = await tmpDir('a7_reclaim_falsedup_');
    final head = List<int>.filled(65536, 7);
    final a = File('${tmp.path}/a.bin')
      ..writeAsBytesSync([...head, ...List<int>.filled(131072, 1)]);
    final b = File('${tmp.path}/b.bin')
      ..writeAsBytesSync([...head, ...List<int>.filled(131072, 2)]);
    expect(a.lengthSync(), b.lengthSync());

    final suggestions = await RecycleScanner.scan(tmp.path);
    final dup = suggestions.where((s) => s.kind == 'duplicate');
    expect(dup, isEmpty, reason: '64KB 指纹相同但内容不同，绝不能建议删除');
  });

  test('真重复成组且保留原件、回收缓存副本', () async {
    final tmp = await tmpDir('a7_reclaim_truedup_');
    final keepDir = Directory('${tmp.path}/docs')..createSync();
    final cacheDir = Directory('${tmp.path}/cache')..createSync();
    final bytes = List<int>.generate(262144, (i) => i % 251);
    File('${keepDir.path}/doc.bin').writeAsBytesSync(bytes);
    File('${cacheDir.path}/doc.bin').writeAsBytesSync(bytes);

    final suggestions = await RecycleScanner.scan(tmp.path);
    final dup = suggestions.where((s) => s.kind == 'duplicate').toList();
    expect(dup, hasLength(1));
    expect(dup.single.paths, [p.normalize(p.join(cacheDir.path, 'doc.bin'))]);
    expect(dup.single.desc, contains('SHA-256'));
    expect(dup.single.isActionable, isTrue);
  });

  test('陈旧大文件仅提示：不可执行且一键回收不动它', () async {
    final tmp = await tmpDir('a7_reclaim_stale_');
    final old = File('${tmp.path}/old_photo.bin')
      ..writeAsBytesSync(List<int>.filled(12 * 1024 * 1024, 3));
    await old.setLastModified(DateTime(2020));

    final suggestions = await RecycleScanner.scan(tmp.path);
    final stale = suggestions.where((s) => s.kind == 'stale').toList();
    expect(stale, hasLength(1));
    expect(stale.single.paths, contains(p.normalize(old.path)));
    expect(stale.single.isActionable, isFalse, reason: '旧≠无用，不得一键回收');

    final st = AppState(prefs: PreferencesService.memory());
    addTearDown(st.dispose);
    await st.scanRealDirectory(tmp.path);
    await st.refreshSuggestions();
    await st.reclaimAll();
    expect(old.existsSync(), isTrue, reason: '陈旧文件必须原样保留');
  }, skip: Cap.reasonIfNoMtime);

  test('临时文件建议可执行（.bak 等中间产物）', () async {
    final tmp = await tmpDir('a7_reclaim_temp_');
    final bak = File('${tmp.path}/notes.bak')..writeAsStringSync('backup');
    final suggestions = await RecycleScanner.scan(tmp.path);
    final temp = suggestions.where((s) => s.kind == 'temp').toList();
    expect(temp, hasLength(1));
    expect(temp.single.paths, [p.normalize(bak.path)]);
    expect(temp.single.isActionable, isTrue);
  });
}

Future<void> _deleteDirectory(Directory directory) async {
  for (var attempt = 0;; attempt++) {
    try {
      if (await directory.exists()) await directory.delete(recursive: true);
      return;
    } on FileSystemException catch (error) {
      if (!Platform.isWindows ||
          error.osError?.errorCode != 32 ||
          attempt >= 39) {
        rethrow;
      }
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
  }
}
