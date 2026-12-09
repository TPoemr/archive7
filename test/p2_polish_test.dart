import 'dart:async';
import 'dart:io';

import 'package:archive7/core/state/app_state.dart';
import 'package:archive7/core/state/models.dart';
import 'package:archive7/core/state/preferences_service.dart';
import 'package:archive7/engine/archive_service.dart';
import 'package:archive7/engine/process_archive_engine.dart';
import 'package:archive7/ui/wizard/wizard_spec.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// 第三批「P1/P2 精修」验证：
/// - 压缩产物 size / packed / ratio 三列自洽
/// - 查询失败与空结果可区分
/// - 勾选默认值真的生效
/// - 偏好设置写入持久化存储
void main() {
  group('向导勾选默认值', () {
    test('未访问时按声明默认值返回', () {
      final v = WizardValues();
      expect(v.checkOr('opt', 0, true), isTrue);
      expect(v.checkOr('opt', 1, false), isFalse);
    });

    test('checksWithDefaults 首次访问即写入默认值', () {
      final v = WizardValues();
      final list = v.checksWithDefaults('opt', [true, true, false]);
      expect(list, [true, true, false]);
      // 写入后可直接读到
      expect(v.checkOr('opt', 0, false), isTrue);
      expect(v.checkOr('opt', 2, true), isFalse);
    });

    test('用户修改后覆盖默认值', () {
      final v = WizardValues();
      v.checksWithDefaults('opt', [true, true]);
      v.setCheck('opt', 1, false);
      expect(v.checkOr('opt', 1, true), isFalse);
    });
  });

  group('偏好设置真实落盘', () {
    test('setDefaultLevel 夹取范围并持久化', () {
      final prefs = PreferencesService.memory();
      final st = AppState(prefs: prefs);

      st.setDefaultLevel(9);
      expect(st.defaultLevel, 9);
      expect(prefs.getString(PreferencesService.kDefaultLevel), '9');

      st.setDefaultLevel(42);
      expect(st.defaultLevel, 9, reason: '应夹取到 9');
      st.setDefaultLevel(0);
      expect(st.defaultLevel, 1, reason: '应夹取到 1');
    });

    test('setDark 写入主题偏好', () {
      final prefs = PreferencesService.memory();
      final st = AppState(prefs: prefs);

      st.setDark(false);
      expect(st.isDark, isFalse);
      expect(prefs.getBool(PreferencesService.kIsDark), isFalse);

      st.setDark(true);
      expect(st.isDark, isTrue);
      expect(prefs.getBool(PreferencesService.kIsDark), isTrue);
    });
  });

  group('查询失败可见', () {
    test('读取不存在的归档会返回错误而不是空结果', () async {
      final engine = ProcessArchiveEngine();
      if (!await engine.isAvailable()) return;

      final svc = ArchiveService(engine: engine);
      final r = await svc.listInsideChecked('/tmp/a7_definitely_missing.zip');
      expect(r.failed, isTrue, reason: '空结果与失败必须可区分');
      expect(r.error, isNotEmpty);
      expect(r.data, isEmpty);
    });

    test('扫描不存在的目录会返回错误', () async {
      final engine = ProcessArchiveEngine();
      if (!await engine.isAvailable()) return;

      final svc = ArchiveService(engine: engine);
      final r = await svc.scanDirectoryChecked('/tmp/a7_no_such_dir_xyz');
      expect(r.failed, isTrue);
      expect(r.error, contains('目录不存在'));
    });

    test('AppState 把扫描失败记录到 scanError', () async {
      final engine = ProcessArchiveEngine();
      if (!await engine.isAvailable()) return;

      final st = AppState(service: ArchiveService(engine: engine));
      await st.scanRealDirectory('/tmp/a7_no_such_dir_xyz');
      expect(st.scanError, isNotNull);
      expect(st.files, isEmpty);

      // 换成存在的目录后错误被清除
      final tmp = await Directory.systemTemp.createTemp('a7_scan_');
      try {
        await st.scanRealDirectory(tmp.path);
        expect(st.scanError, isNull);
      } finally {
        tmp.deleteSync(recursive: true);
      }
    });
  });

  group('压缩产物结果建模', () {
    test('size 是原始大小、packed 是归档大小、ratio 为节省百分比', () async {
      final engine = ProcessArchiveEngine();
      if (!await engine.isAvailable()) return;

      final tmp = await Directory.systemTemp.createTemp('a7_model_');
      try {
        // 高度可压缩内容，保证 packed < size
        final src = File('${tmp.path}/payload.txt')
          ..writeAsStringSync('ARCHIVE7 ' * 20000);
        final srcBytes = await src.length();
        final outPath = '${tmp.path}/result.7z';

        final st = AppState(service: ArchiveService(engine: engine));
        final task = st.addTask(
          name: 'result.7z',
          sub: '正在压缩',
          color: const Color(0xFF5B6CFF),
          op: 'compress',
          source: src.path,
          output: outPath,
          format: '7z',
          level: 5,
          sources: [src.path],
          inputBytes: srcBytes,
        );

        final done = Completer<void>();
        st.runTask(task, onDone: (_) => done.complete());
        await done.future.timeout(const Duration(seconds: 60));

        expect(task.state, TaskState.done, reason: task.why);

        final f = st.files.firstWhere((e) => e.fullPath == outPath);
        expect(f.sizeBytes, srcBytes, reason: '原始大小应等于输入字节数');
        expect(f.packedBytes, greaterThan(0));
        expect(f.packedBytes, lessThan(f.sizeBytes), reason: '可压缩内容应更小');
        expect(f.size, isNot(f.packed), reason: '三列不能都显示同一个值');
        expect(f.ratio, greaterThan(0));
        expect(f.ratio, lessThanOrEqualTo(100));
      } finally {
        tmp.deleteSync(recursive: true);
      }
    });

    test('解压任务不写伪压缩率', () async {
      final engine = ProcessArchiveEngine();
      if (!await engine.isAvailable()) return;

      final tmp = await Directory.systemTemp.createTemp('a7_model2_');
      try {
        final srcDir = Directory('${tmp.path}/src')..createSync();
        File('${srcDir.path}/a.txt').writeAsStringSync('hello');
        final arc = '${tmp.path}/a.7z';
        await engine.create(
          inputs: [srcDir.path],
          outputPath: arc,
          format: '7z',
          level: 1,
        );

        final st = AppState(service: ArchiveService(engine: engine));
        final task = st.addTask(
          name: 'a.7z',
          sub: '正在解压',
          color: const Color(0xFF5B6CFF),
          op: 'extract',
          source: arc,
          output: '${tmp.path}/out',
        );

        final done = Completer<void>();
        st.runTask(task, onDone: (_) => done.complete());
        await done.future.timeout(const Duration(seconds: 60));

        expect(task.state, TaskState.done, reason: task.why);
        expect(task.resultRatio, isNull, reason: '解压没有压缩率的概念');
        expect(task.resultBytes, isNull);
        // 解压产物是目录，不应作为归档条目进入文件列表
        expect(
          st.files.any((f) => f.fullPath == '${tmp.path}/out'),
          isFalse,
        );
      } finally {
        tmp.deleteSync(recursive: true);
      }
    });
  });

  group('最近文件', () {
    test('打开文件会记录并按最近优先返回', () {
      final st = AppState(prefs: PreferencesService.memory());
      st.openLightbox('a.txt', path: '/tmp/a7_a.txt');
      st.openLightbox('b.txt', path: '/tmp/a7_b.txt');

      expect(st.recentFiles.first, '/tmp/a7_b.txt');
      final entries = st.recentFileEntries;
      expect(entries, isNotEmpty);
      expect(entries.first.name, 'a7_b');
      expect(entries.first.ext, 'txt');
      // 未扫描到元数据时如实显示占位，而不是编造大小
      expect(entries.first.size, '—');
    });

    test('重复打开同一文件不会产生重复记录', () {
      final st = AppState(prefs: PreferencesService.memory());
      st.openLightbox('a.txt', path: '/tmp/a7_a.txt');
      st.openLightbox('a.txt', path: '/tmp/a7_a.txt');
      expect(
        st.recentFiles.where((p) => p == '/tmp/a7_a.txt').length,
        1,
      );
    });
  });
}
