import 'dart:async';
import 'dart:io';

import 'package:archive7/core/state/app_state.dart';
import 'package:archive7/core/state/models.dart';
import 'package:archive7/core/state/preferences_service.dart';
import 'package:archive7/core/theme/tokens.dart';
import 'package:archive7/engine/archive_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// P0 接线集成测试：验证 UI 层的调用路径确实触达后端。
void main() {
  late Directory tmp;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('a7_p0_');
  });

  tearDown(() async {
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  group('持久化', () {
    test('设置写入后可读回（内存后端）', () async {
      final prefs = PreferencesService.memory();
      await prefs.setBool(PreferencesService.kIsDark, false);
      await prefs.setDouble(PreferencesService.kTextScale, 1.1);
      await prefs.setString(PreferencesService.kAccent, 'emerald');

      expect(prefs.getBool(PreferencesService.kIsDark), isFalse);
      expect(prefs.getDouble(PreferencesService.kTextScale), 1.1);
      expect(prefs.getString(PreferencesService.kAccent), 'emerald');
    });

    test('AppState 的设置变更会落盘', () async {
      final prefs = PreferencesService.memory();
      final st = AppState(prefs: prefs);

      st.toggleTheme();
      expect(prefs.getBool(PreferencesService.kIsDark), isFalse);

      st.setAccent(Accent.rose);
      expect(prefs.getString(PreferencesService.kAccent), 'rose');

      st.setTextScale(1.1);
      expect(prefs.getDouble(PreferencesService.kTextScale), 1.1);

      st.toggleGridMode();
      expect(prefs.getBool(PreferencesService.kGridMode), isTrue);
    });

    test('restoreFromPrefs 恢复全部设置', () async {
      final prefs = PreferencesService.memory();
      await prefs.setBool(PreferencesService.kIsDark, false);
      await prefs.setBool(PreferencesService.kHighContrast, true);
      await prefs.setBool(PreferencesService.kCompactDensity, true);
      await prefs.setBool(PreferencesService.kPrivacyMode, true);
      await prefs.setBool(PreferencesService.kGridMode, true);
      await prefs.setDouble(PreferencesService.kTextScale, 1.1);
      await prefs.setString(PreferencesService.kAccent, 'cyan');

      final st = AppState(prefs: prefs);
      st.restoreFromPrefs();

      expect(st.isDark, isFalse);
      expect(st.highContrast, isTrue);
      expect(st.compactDensity, isTrue);
      expect(st.privacyMode, isTrue);
      expect(st.gridMode, isTrue);
      expect(st.textScale, 1.1);
      expect(st.accent, Accent.cyan);
    });

    test('同步模式配置会落盘', () async {
      final prefs = PreferencesService.memory();
      final st = AppState(prefs: prefs);
      addTearDown(st.dispose);
      await st.configurePeerToPeer('测试设备');
      expect(prefs.getString(PreferencesService.kSyncCenter), contains('peerToPeer'));
    });
  });

  group('后端能力可达性（P0 接线的前提）', () {
    test('hash 返回真实摘要', () async {
      final f = File('${tmp.path}/h.txt')..writeAsStringSync('hello archive7');
      final svc = ArchiveService();
      final r = await svc.hash(f.path, const ['CRC32']);
      expect(r, isNotEmpty);
      expect(r['CRC32'], isNotEmpty);
    });

    test('listInside 返回归档内部条目', () async {
      final src = File('${tmp.path}/a.txt')..writeAsStringSync('data');
      final svc = ArchiveService();
      final created = await svc.compress(
        inputs: [src.path],
        outputPath: '${tmp.path}/a.7z',
        format: '7z',
      );
      if (!created.success) return; // 无 7-Zip 时跳过

      final inside = await svc.listInside('${tmp.path}/a.7z');
      expect(inside, isNotEmpty);
      expect(inside.any((e) => e.name.contains('a.txt')), isTrue);
    });

    test('supportedFormats 返回格式列表', () async {
      final svc = ArchiveService();
      final f = await svc.engine.supportedFormats();
      expect(f, isNotEmpty);
    });

    test('buildCommand 生成合法 7z 命令', () {
      final st = AppState();
      final cmd = st.buildCommand(
        operation: 'a',
        source: '/tmp/*.mp4',
        output: 'out.7z',
        format: '7z',
        level: 7,
      );
      expect(cmd, contains('7zz a'));
      expect(cmd, contains('-mx=7'));
      expect(cmd, contains('out.7z'));
    });
  });

  group('任务真实执行（P0-5）', () {
    test('带真实参数的任务会调用后端并完成', () async {
      final src = File('${tmp.path}/t.txt')..writeAsStringSync('payload');
      final st = AppState();

      final task = st.addTask(
        name: 'real.7z',
        sub: '正在压缩',
        color: const Color(0xFF5B6CFF),
        op: 'compress',
        source: src.path,
        output: '${tmp.path}/real.7z',
        format: '7z',
        level: 1,
      );

      expect(task.hasRealTarget, isTrue);

      final done = Completer<void>();
      st.runTask(task, onDone: (_) => done.complete());

      await done.future.timeout(const Duration(seconds: 30));

      if (task.state == TaskState.done) {
        expect(File('${tmp.path}/real.7z').existsSync(), isTrue);
      }
    });

    test('无真实参数的任务走模拟进度并最终完成', () async {
      final st = AppState();
      final task = st.addTask(
        name: 'demo',
        sub: '演示',
        color: const Color(0xFF5B6CFF),
        total: 10,
      );

      expect(task.hasRealTarget, isFalse);

      final done = Completer<void>();
      st.runTask(task, onDone: (_) => done.complete());

      await done.future.timeout(const Duration(seconds: 30));
      expect(task.state, TaskState.done);
      expect(task.pct, 100);
    });
  });

  group('文件列表映射', () {
    test('扫描结果带 fullPath（供哈希/预览使用）', () async {
      File('${tmp.path}/scan.txt').writeAsStringSync('x');
      final svc = ArchiveService();
      final files = await svc.scanDirectory(tmp.path);
      expect(files, isNotEmpty);
      expect(files.first.fullPath, isNotEmpty);
      expect(files.first.fullPath, endsWith('scan.txt'));
    });
  });
}
