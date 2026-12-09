import 'package:archive7/core/bench/benchmark.dart';
import 'package:archive7/core/bench/benchmark_entry.dart';
import 'package:archive7/core/state/app_state.dart';
import 'package:archive7/core/state/models.dart';
import 'package:archive7/core/state/preferences_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

ArchiveFile _file(String name, {required int size, required int packed}) =>
    ArchiveFile(
      name: name,
      ext: '7z',
      size: '',
      packed: '',
      ratio: size > 0 ? ((size - packed) * 100 / size).round() : 0,
      type: '7Z',
      date: '',
      crc: '—',
      kind: 'archive',
      path: '.',
      color: Colors.blue,
      sizeBytes: size,
      packedBytes: packed,
      fullPath: '/tmp/$name.7z',
    );

void main() {
  group('真实统计派生', () {
    test('stats 基于真实文件字节数计算压缩率与节省量', () {
      final st = AppState(prefs: PreferencesService.memory());
      addTearDown(st.dispose);
      st.setFiles([
        _file('a', size: 1000, packed: 400),
        _file('b', size: 2000, packed: 1000),
      ]);

      final s = st.stats;
      expect(s['files'], '2');
      // ratio 语义为「压缩后体积占原始的比例」：1400/3000 ≈ 47%
      expect(s['ratio'], '47%');
      // 节省 1600 字节
      expect(s['saved'], AppState.fmtBytes(1600));
    });

    test('空列表时压缩率为 0 而非崩溃', () {
      final st = AppState(prefs: PreferencesService.memory());
      addTearDown(st.dispose);
      st.setFiles(const []);
      final s = st.stats;
      expect(s['files'], '0');
      expect(s['ratio'], '0%');
    });
  });

  group('基准测试工厂', () {
    test('当前平台支持真实基准测试（桌面测试环境）', () {
      // IO 测试环境下应可用；Web 会返回 false。
      expect(BenchmarkFactory.instance.supported, isTrue);
    });

    test('BenchmarkResult 的成功/失败判定', () {
      expect(const BenchmarkResult(compressMbps: 100).ok, isTrue);
      expect(BenchmarkResult.unsupported.ok, isFalse);
      expect(BenchmarkResult.unsupported.error, isNotNull);
    });
  });
}
