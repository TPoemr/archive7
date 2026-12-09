import 'dart:io';
import 'package:archive7/core/vault/vault_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('probe list2', () async {
    const svc = VaultService();
    const target = '/tmp/a7_probe2.zip';
    final buf = StringBuffer();
    await svc.remove(target);
    await svc.save(target, 'pw1', note: 'note1');
    final list = await svc.list();
    buf.writeln('count=${list.length}');
    for (final e in list) {
      buf.writeln('  target=[${e.target}] pw=[${e.password}] note=[${e.note}]');
    }
    // 原始输出
    final r = await Process.run(
        'secret-tool', ['search', '--all', 'application', 'archive7-studio']);
    buf.writeln('--- raw ---');
    buf.writeln(r.stdout);
    await svc.remove(target);
    File('/tmp/vprobe.txt').writeAsStringSync(buf.toString());
  }, skip: !Platform.isLinux);
}
