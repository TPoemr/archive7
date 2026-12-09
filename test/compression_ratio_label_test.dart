import 'package:archive7/core/state/models.dart';
import 'package:archive7/engine/archive_engine.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('负节省率显示为体积增加而不是负压缩率', () {
    const entry = ArchiveEntry(
      path: 'small.txt',
      name: 'small.txt',
      size: 100,
      packedSize: 1245,
    );
    expect(entry.ratio, -1145);
    expect(formatVolumeChange(entry.ratio), '体积增加 1145%');
    expect(formatVolumeChange(entry.ratio, short: true), '增加 1145%');
  });

  test('正节省率与无变化文案语义明确', () {
    expect(formatVolumeChange(42), '体积减少 42%');
    expect(formatVolumeChange(42, short: true), '节省 42%');
    expect(formatVolumeChange(0), '体积不变');
  });
}
