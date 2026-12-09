import 'dart:async';
import 'dart:io';

import 'package:archive7/core/state/app_state.dart';
import 'package:archive7/core/state/models.dart';
import 'package:archive7/engine/archive_engine.dart';
import 'package:archive7/engine/process_archive_engine.dart';
import 'package:archive7/ui/wizard/wizard_host.dart';
import 'package:archive7/ui/wizard/wizard_specs.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// 第二批「执行断链」修复的验证：
/// - 批量解压真正逐个执行并输出到同名子目录
/// - 失败不再被包装成 100% 完成
/// - 向导步骤结构（确认 → 进度 → 结果）与降级页标记正确
void main() {
  final engine = ProcessArchiveEngine();

  group('归档基名推导', () {
    test('普通扩展名', () {
      expect(archiveStemOf('/tmp/photo.zip'), 'photo');
      expect(archiveStemOf('backup.7z'), 'backup');
    });

    test('复合扩展名', () {
      expect(archiveStemOf('/a/b/photo.tar.gz'), 'photo');
      expect(archiveStemOf('data.tar.bz2'), 'data');
    });

    test('分卷后缀', () {
      expect(archiveStemOf('backup.7z.001'), 'backup');
      expect(archiveStemOf('movie.part1'), 'movie');
    });

    test('无扩展名时保留原名', () {
      expect(archiveStemOf('/tmp/plainfile'), 'plainfile');
      // 末尾带分隔符时没有可用基名，回退到安全默认值
      expect(archiveStemOf('/tmp/'), 'extracted');
    });
  });

  group('向导结构', () {
    test('批量解压：确认步在进度步之前，且失败也走真实结果页', () {
      final spec = A7WizardSpecs.forTool('批量解压');
      expect(spec, isNotNull);
      final confirmIdx = spec!.steps.indexWhere((s) => s.confirm);
      final progressIdx = spec.steps.indexWhere((s) => s.progress);
      final resultIdx = spec.steps.indexWhere((s) => s.result);
      expect(confirmIdx, greaterThanOrEqualTo(0), reason: '缺少确认步 → 任务永不启动');
      expect(progressIdx, greaterThan(confirmIdx));
      expect(resultIdx, greaterThan(progressIdx));
    });

    test('分享优化已接入自建服务器上传，结果步不再标记为 unavailable', () {
      final spec = A7WizardSpecs.forTool('分享优化');
      expect(spec, isNotNull, reason: '分享优化缺失');
      final result = spec!.steps.firstWhere((s) => s.result);
      expect(result.unavailable, isFalse, reason: 'P3 已接入真实上传，结果步应可正常完成');
      expect(result.unavailableWhen, isNull, reason: '不应再有「按条件降级为完成」的分支');
      expect(result.title, contains('上传'));
    });

    test('密码恢复已接入真实执行，不再标记为不可用', () {
      final spec = A7WizardSpecs.forTool('密码恢复')!;
      final result = spec.steps.firstWhere((s) => s.result);
      expect(result.unavailable, isFalse);
    });

    test('正常向导的结果步不是降级态', () {
      for (final name in ['新建压缩包', '解压缩包', '批量解压']) {
        final spec = A7WizardSpecs.forTool(name)!;
        final result = spec.steps.firstWhere((s) => s.result);
        expect(result.unavailable, isFalse);
      }
    });
  });

  test('Windows 压缩输出位于源文件同级目录', () {
    const source = r'C:\Users\59951\.codebuddy';
    final output = A7WizardHost.resolveArchivePath(
      sources: [source],
      out: '',
      archiveName: '.codebuddy_20261128',
      format: '7z',
    );
    expect(p.equals(output, r'C:\Users\59951\.codebuddy_20261128.7z'), isTrue);
  });

  group('批量解压真实执行', () {
    late Directory tmp;

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('a7_batch_');
    });

    tearDown(() async {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });

    test('两个归档各自解压到同名子目录', () async {
      if (!await engine.isAvailable()) return;

      // 准备两个内容不同的归档
      final archives = <String>[];
      for (final label in ['one', 'two']) {
        final srcDir = Directory('${tmp.path}/src_$label')..createSync();
        File('${srcDir.path}/$label.txt').writeAsStringSync('内容 $label');
        final arc = '${tmp.path}/$label.7z';
        final r = await engine.create(
          inputs: [srcDir.path],
          outputPath: arc,
          format: '7z',
          level: 1,
        );
        expect(r.success, isTrue, reason: '准备归档失败：${r.message}');
        archives.add(arc);
      }

      final outRoot = '${tmp.path}/out';
      final st = AppState();
      final task = st.addTask(
        name: '批量解压 2 个归档',
        sub: '正在解压',
        color: const Color(0xFF5B6CFF),
        op: 'extractBatch',
        source: archives.first,
        output: outRoot,
        sources: archives,
        createSubFolder: true,
        total: archives.length,
      );

      expect(task.hasRealTarget, isTrue);
      final done = Completer<void>();
      st.runTask(task, onDone: (_) => done.complete());
      await done.future.timeout(const Duration(seconds: 90));

      expect(task.state, TaskState.done, reason: task.why);
      // 每个归档一个子目录，文件名来自归档基名
      // 7-Zip 会在归档内保留源目录层级，因此实际落点是
      // <子目录>/<源目录名>/<文件>
      expect(File('$outRoot/one/src_one/one.txt').existsSync(), isTrue);
      expect(File('$outRoot/two/src_two/two.txt').existsSync(), isTrue);
      // 且两个归档确实各自独立，没有混在一起
      expect(Directory('$outRoot/one').existsSync(), isTrue);
      expect(Directory('$outRoot/two').existsSync(), isTrue);
    });

    test('不创建子目录时解到根目录', () async {
      if (!await engine.isAvailable()) return;

      final srcDir = Directory('${tmp.path}/flat_src')..createSync();
      File('${srcDir.path}/flat.txt').writeAsStringSync('flat');
      final arc = '${tmp.path}/flat.7z';
      await engine.create(
        inputs: [srcDir.path],
        outputPath: arc,
        format: '7z',
        level: 1,
      );

      final outRoot = '${tmp.path}/flat_out';
      final st = AppState();
      final task = st.addTask(
        name: '批量解压 1 个归档',
        sub: '正在解压',
        color: const Color(0xFF5B6CFF),
        op: 'extractBatch',
        source: arc,
        output: outRoot,
        sources: [arc],
        createSubFolder: false,
      );

      final done = Completer<void>();
      st.runTask(task, onDone: (_) => done.complete());
      await done.future.timeout(const Duration(seconds: 90));

      expect(task.state, TaskState.done, reason: task.why);
      expect(File('$outRoot/flat_src/flat.txt').existsSync(), isTrue);
      expect(Directory('$outRoot/flat').existsSync(), isFalse);
    });

    test('按内容类型分类并保留归档名与内部相对路径', () async {
      if (!await engine.isAvailable()) return;

      final srcDir = Directory('${tmp.path}/mixed_src')..createSync();
      File('${srcDir.path}/photo.jpg').writeAsBytesSync(List.filled(8, 1));
      File('${srcDir.path}/movie.mp4').writeAsBytesSync(List.filled(8, 2));
      File('${srcDir.path}/notes.txt').writeAsStringSync('notes');
      final arc = '${tmp.path}/mixed.7z';
      await engine.create(
        inputs: [srcDir.path],
        outputPath: arc,
        format: '7z',
        level: 1,
      );

      final outRoot = '${tmp.path}/classified';
      final st = AppState();
      final task = st.addTask(
        name: '批量分类解压',
        sub: '正在解压',
        color: const Color(0xFF5B6CFF),
        op: 'extractBatch',
        source: arc,
        output: outRoot,
        sources: [arc],
        batchClassify: true,
      );
      final done = Completer<void>();
      st.runTask(task, onDone: (_) => done.complete());
      await done.future.timeout(const Duration(seconds: 90));

      expect(task.state, TaskState.done, reason: task.why);
      expect(
        File('$outRoot/图片/mixed/mixed_src/photo.jpg').existsSync(),
        isTrue,
      );
      expect(
        File('$outRoot/视频/mixed/mixed_src/movie.mp4').existsSync(),
        isTrue,
      );
      expect(
        File('$outRoot/文档/mixed/mixed_src/notes.txt').existsSync(),
        isTrue,
      );
      expect(task.resultNote, contains('分类'));
    });

    test('「跳过已存在」：输出目录已有内容时不再重复解压', () async {
      if (!await engine.isAvailable()) return;

      final srcDir = Directory('${tmp.path}/skip_src')..createSync();
      File('${srcDir.path}/s.txt').writeAsStringSync('skip');
      final arc = '${tmp.path}/skip.7z';
      await engine.create(
        inputs: [srcDir.path],
        outputPath: arc,
        format: '7z',
        level: 1,
      );

      final outRoot = '${tmp.path}/skip_out';
      final st = AppState();

      // 第一次：正常解压
      final t1 = st.addTask(
        name: '批量解压',
        sub: '正在解压',
        color: const Color(0xFF5B6CFF),
        op: 'extractBatch',
        source: arc,
        output: outRoot,
        sources: [arc],
        createSubFolder: true,
        skipExisting: false,
      );
      final d1 = Completer<void>();
      st.runTask(t1, onDone: (_) => d1.complete());
      await d1.future.timeout(const Duration(seconds: 90));
      expect(t1.state, TaskState.done, reason: t1.why);
      expect(File('$outRoot/skip/skip_src/s.txt').existsSync(), isTrue);

      // 在输出目录里放一个标记文件
      final marker = File('$outRoot/skip/marker.txt')
        ..writeAsStringSync('keep me');

      // 第二次：开启跳过 → 不应重复解压（标记文件仍在）
      final t2 = st.addTask(
        name: '批量解压',
        sub: '正在解压',
        color: const Color(0xFF5B6CFF),
        op: 'extractBatch',
        source: arc,
        output: outRoot,
        sources: [arc],
        createSubFolder: true,
        skipExisting: true,
      );
      final d2 = Completer<void>();
      st.runTask(t2, onDone: (_) => d2.complete());
      await d2.future.timeout(const Duration(seconds: 90));

      expect(t2.state, TaskState.done, reason: t2.why);
      expect(t2.resultNote, contains('跳过'));
      expect(marker.existsSync(), isTrue, reason: '跳过后不应覆盖已有内容');
    });

    test('部分失败时如实标记失败且不伪装 100%', () async {
      if (!await engine.isAvailable()) return;

      final srcDir = Directory('${tmp.path}/ok_src')..createSync();
      File('${srcDir.path}/ok.txt').writeAsStringSync('ok');
      final good = '${tmp.path}/good.7z';
      await engine.create(
        inputs: [srcDir.path],
        outputPath: good,
        format: '7z',
        level: 1,
      );

      final bad = '${tmp.path}/missing.7z'; // 不存在，必然失败
      final st = AppState();
      final task = st.addTask(
        name: '批量解压 2 个归档',
        sub: '正在解压',
        color: const Color(0xFF5B6CFF),
        op: 'extractBatch',
        source: good,
        output: '${tmp.path}/mixed_out',
        sources: [good, bad],
      );

      final done = Completer<void>();
      st.runTask(task, onDone: (_) => done.complete());
      await done.future.timeout(const Duration(seconds: 90));

      // 有一个失败 → 整体不是 done，且进度不应被推到 100%
      expect(task.state, isNot(TaskState.done));
      expect(task.pct, lessThan(100));
      expect(task.doneN, '未完成');
      // 成功的那个仍然解出来了
      expect(File('${tmp.path}/mixed_out/good/ok_src/ok.txt').existsSync(),
          isTrue);
    });
  });
}
