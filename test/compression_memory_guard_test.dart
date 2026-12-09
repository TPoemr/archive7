import 'dart:io';

import 'package:archive7/core/state/app_paths.dart';
import 'package:archive7/core/state/app_state.dart';
import 'package:archive7/core/state/preferences_service.dart';
import 'package:archive7/engine/compression_memory_guard.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const gib = CompressionMemoryPlan.gib;

  group('压缩内存自动预算', () {
    test('13 GiB 机器会为桌面预留内存并限制线程', () {
      final plan = CompressionMemoryPlan.calculate(
        snapshot: const HostMemorySnapshot(
          totalBytes: 13 * gib,
          availableBytes: 7 * gib,
          source: 'test',
        ),
        processorCount: 16,
      );

      expect(plan.budgetBytes, lessThanOrEqualTo((4.6 * gib).round()));
      expect(plan.budgetBytes, greaterThanOrEqualTo(4 * gib));
      expect(plan.reserveBytes, greaterThanOrEqualTo(768 * 1024 * 1024));
      expect(plan.threads, lessThanOrEqualTo(6));
      expect(plan.canStart, isTrue);
    });

    test('手动上限不会越过当前可用内存的安全上限', () {
      final plan = CompressionMemoryPlan.calculate(
        snapshot: const HostMemorySnapshot(
          totalBytes: 8 * gib,
          availableBytes: 2 * gib,
          source: 'test',
        ),
        processorCount: 8,
        requestedLimitMb: 4096,
        automatic: false,
      );

      expect(plan.clamped, isTrue);
      expect(plan.budgetBytes, lessThan(4096 * CompressionMemoryPlan.mib));
      expect(plan.budgetBytes, lessThanOrEqualTo(plan.safeCeilingBytes));
      expect(plan.threads, greaterThanOrEqualTo(1));
      expect(plan.policyLabel, '手动上限');
    });

    test('内存接近耗尽时拒绝启动并保持 512 MiB 启动门槛', () {
      final plan = CompressionMemoryPlan.calculate(
        snapshot: const HostMemorySnapshot(
          totalBytes: 8 * gib,
          availableBytes: 400 * CompressionMemoryPlan.mib,
          source: 'test',
        ),
        processorCount: 8,
      );

      expect(plan.canStart, isFalse);
      expect(plan.budgetBytes, 256 * CompressionMemoryPlan.mib);
    });
  });

  group('7-Zip 内存开关', () {
    test('新版同时传 mmemuse 与 mmt，旧版不传 mmemuse', () {
      final plan = CompressionMemoryPlan.calculate(
        snapshot: const HostMemorySnapshot(
          totalBytes: 16 * gib,
          availableBytes: 10 * gib,
          source: 'test',
        ),
        processorCount: 16,
      );

      final modern = plan.switchArguments(supportsMemoryUse: true);
      final legacy = plan.switchArguments(supportsMemoryUse: false);
      expect(modern.any((a) => a.startsWith('-mmemuse=')), isTrue);
      expect(modern.any((a) => a.startsWith('-mmt=')), isTrue);
      expect(legacy.any((a) => a.startsWith('-mmemuse=')), isFalse);
      expect(legacy.any((a) => a.startsWith('-mmt=')), isTrue);
    });

    test('7z 显式字典上限兜底 mx=9 下失效的 mmemuse', () {
      final plan = CompressionMemoryPlan.calculate(
        snapshot: const HostMemorySnapshot(
          totalBytes: 16 * gib,
          availableBytes: 10 * gib,
          source: 'test',
        ),
        processorCount: 16,
      );

      final args = plan.switchArguments(supportsMemoryUse: true);
      final md = args.firstWhere((a) => a.startsWith('-md='));
      final capMb = int.parse(md.substring(4, md.length - 1));
      expect(capMb, greaterThanOrEqualTo(1));
      expect(capMb, lessThanOrEqualTo(64));
      expect(capMb & (capMb - 1), 0, reason: '字典必须是 2 的幂');
      // 实测峰值 RSS ≈ 11–12×字典；13 倍系数必须保证字典开销不超每线程预算。
      expect(
        capMb * 13 * plan.threads * CompressionMemoryPlan.mib,
        lessThanOrEqualTo(plan.budgetBytes),
      );

      final zipArgs = plan.switchArguments(
        supportsMemoryUse: true,
        format: 'zip',
      );
      expect(zipArgs.any((a) => a.startsWith('-md=')), isFalse);
    });

    test('极小预算下字典自动收缩且不低于 1 MiB', () {
      final plan = CompressionMemoryPlan.calculate(
        snapshot: const HostMemorySnapshot(
          totalBytes: 2 * gib,
          availableBytes: 700 * CompressionMemoryPlan.mib,
          source: 'test',
        ),
        processorCount: 4,
      );
      // 预算被压到 256 MiB：256/13=19 → 字典 16 MiB，实测峰值约 194 MiB。
      expect(plan.budgetBytes, 256 * CompressionMemoryPlan.mib);
      expect(plan.dictionaryCapMb, 16);
      final args = plan.switchArguments(supportsMemoryUse: false);
      expect(args.any((a) => a == '-md=16m'), isTrue);
    });

    test('版本能力按真实版本号判断', () {
      expect(
        SevenZipMemoryCapability.supportsMemoryUseFromVersion(
          '7-Zip (z) 25.01 (x64) : Copyright',
        ),
        isTrue,
      );
      expect(
        SevenZipMemoryCapability.supportsMemoryUseFromVersion(
          '7-Zip 25.01 (x64) : Copyright',
        ),
        isTrue,
      );
      expect(
        SevenZipMemoryCapability.supportsMemoryUseFromVersion(
          '7-Zip (a) 24.09 (x64) : Copyright',
        ),
        isFalse,
      );
      expect(
        SevenZipMemoryCapability.supportsMemoryUseFromVersion('p7zip 17.04'),
        isFalse,
      );
    });

    test('手动线程数被采纳并钳制到 CPU 数', () {
      const snapshot = HostMemorySnapshot(
        totalBytes: 16 * gib,
        availableBytes: 10 * gib,
        source: 'test',
      );
      final manual = CompressionMemoryPlan.calculate(
        snapshot: snapshot,
        processorCount: 16,
        requestedThreads: 2,
      );
      expect(manual.threads, 2);
      expect(manual.manualThreads, isTrue);
      expect(
        manual.switchArguments(supportsMemoryUse: true),
        contains('-mmt=2'),
      );

      final over = CompressionMemoryPlan.calculate(
        snapshot: snapshot,
        processorCount: 8,
        requestedThreads: 64,
      );
      expect(over.threads, 8);

      final zero = CompressionMemoryPlan.calculate(
        snapshot: snapshot,
        processorCount: 8,
        requestedThreads: 0,
      );
      expect(zero.threads, 1);

      final auto = CompressionMemoryPlan.calculate(
        snapshot: snapshot,
        processorCount: 16,
      );
      expect(auto.manualThreads, isFalse);
      expect(auto.detectedProcessors, 16);
    });

    test('手动高线程数下字典按每线程预算收缩，总开销不超预算', () {
      final plan = CompressionMemoryPlan.calculate(
        snapshot: const HostMemorySnapshot(
          totalBytes: 4 * gib,
          availableBytes: 900 * CompressionMemoryPlan.mib,
          source: 'test',
        ),
        processorCount: 16,
        requestedThreads: 8,
      );
      expect(plan.threads, 8);
      expect(
        plan.dictionaryCapMb * 13 * plan.threads * CompressionMemoryPlan.mib,
        lessThanOrEqualTo(plan.budgetBytes),
      );
      expect(plan.dictionaryCapMb, greaterThanOrEqualTo(1));
    });
  });

  test('压缩内存偏好可跨会话恢复', () async {
    final tmp = await Directory.systemTemp.createTemp('a7_memory_pref_');
    final previousDataDir = AppPaths.overrideDataDir;
    AppPaths.overrideDataDir = tmp.path;
    addTearDown(() {
      AppPaths.overrideDataDir = previousDataDir;
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });

    final prefs = PreferencesService.open();
    final state = AppState(prefs: prefs);
    addTearDown(state.dispose);
    state.setCompressionMemoryLimitMb(2048);
    await Future<void>.delayed(const Duration(milliseconds: 180));

    final restored = AppState(prefs: PreferencesService.open());
    addTearDown(restored.dispose);
    restored.restoreFromPrefs();
    expect(restored.compressionMemoryLimitMb, 2048);
  });

  test('压缩线程偏好可跨会话恢复且 0 表示自动', () async {
    final tmp = await Directory.systemTemp.createTemp('a7_threads_pref_');
    final previousDataDir = AppPaths.overrideDataDir;
    AppPaths.overrideDataDir = tmp.path;
    addTearDown(() {
      AppPaths.overrideDataDir = previousDataDir;
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });

    final prefs = PreferencesService.open();
    final state = AppState(prefs: prefs);
    addTearDown(state.dispose);
    expect(state.compressionThreads, 0);
    state.setCompressionThreads(4);
    await Future<void>.delayed(const Duration(milliseconds: 180));

    final restored = AppState(prefs: PreferencesService.open());
    addTearDown(restored.dispose);
    restored.restoreFromPrefs();
    expect(restored.compressionThreads, 4);

    restored.setCompressionThreads(0);
    await Future<void>.delayed(const Duration(milliseconds: 180));
    final again = AppState(prefs: PreferencesService.open());
    addTearDown(again.dispose);
    again.restoreFromPrefs();
    expect(again.compressionThreads, 0);
  });
}
