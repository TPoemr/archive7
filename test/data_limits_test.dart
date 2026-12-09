import 'dart:async';
import 'dart:io';

import 'package:archive7/core/files/file_compare_service.dart';
import 'package:archive7/core/files/file_undo_history.dart';
import 'package:archive7/core/search/archive_content_search.dart';
import 'package:archive7/core/search/archive_search_query.dart';
import 'package:archive7/core/search/archive_text_index.dart';
import 'package:archive7/core/state/app_paths.dart';
import 'package:archive7/core/state/app_state.dart';
import 'package:archive7/core/state/preferences_service.dart';
import 'package:archive7/engine/archive_service.dart';
import 'package:archive7/engine/process_archive_engine.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final engine = ProcessArchiveEngine();

  test('六项上限 override 跨会话恢复', () async {
    final tmp = await Directory.systemTemp.createTemp('a7_limits_pref_');
    final prev = AppPaths.overrideDataDir;
    AppPaths.overrideDataDir = tmp.path;
    addTearDown(() {
      AppPaths.overrideDataDir = prev;
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });
    final st = AppState(prefs: PreferencesService.open());
    addTearDown(st.dispose);
    st.setTaskHistoryCap(200);
    st.setUndoMaxEntries(50);
    st.setCompareMaxKb(256);
    st.setCompareMaxRows(2048);
    st.setSearchMaxFileMb(256);
    st.setOcrMaxPages(50);
    await Future<void>.delayed(const Duration(milliseconds: 180));
    final r = AppState(prefs: PreferencesService.open());
    addTearDown(r.dispose);
    r.restoreFromPrefs();
    expect(r.taskHistoryCap, 200);
    expect(r.undoMaxEntries, 50);
    expect(r.compareMaxKb, 256);
    expect(r.compareMaxRows, 2048);
    expect(r.searchMaxFileMb, 256);
    expect(r.ocrMaxPages, 50);
    // 钳制边界
    r.setTaskHistoryCap(9999);
    expect(r.taskHistoryCap, 500);
    r.setOcrMaxPages(0);
    expect(r.ocrMaxPages, 1);
  });

  test('任务历史按 override 上限裁剪', () async {
    if (!await engine.isAvailable()) return;
    final tmp = await Directory.systemTemp.createTemp('a7_hist_cap_');
    final prev = AppPaths.overrideDataDir;
    AppPaths.overrideDataDir = tmp.path;
    addTearDown(() {
      AppPaths.overrideDataDir = prev;
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });
    final src = File('${tmp.path}/s.txt')..writeAsStringSync('x');
    final arc = '${tmp.path}/h.7z';
    final created = await engine.create(
      inputs: [src.path],
      outputPath: arc,
      format: '7z',
      level: 1,
    );
    expect(created.success, isTrue);
    final st = AppState(prefs: PreferencesService.open());
    addTearDown(st.dispose);
    st.setTaskHistoryCap(10);
    final dones = <Future<void>>[];
    for (var i = 0; i < 14; i++) {
      final t = st.addTask(
        name: 'h$i.7z',
        sub: 't',
        color: Colors.blue,
        op: 'test',
        source: arc,
      );
      final c = Completer<void>();
      dones.add(c.future);
      st.runTask(t, onDone: (_) => c.complete());
    }
    await Future.wait(dones).timeout(const Duration(seconds: 30));
    expect(st.taskHistory.length, 10);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('索引台账统计与单条/全部清理', () async {
    final tmp = await Directory.systemTemp.createTemp('a7_idx_mgmt_');
    addTearDown(() {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });
    final idx = ArchiveTextIndex(root: '${tmp.path}/idx');
    final f = File('${tmp.path}/a.7z')..writeAsStringSync('x');
    final st = await f.stat();
    await idx.save('/a.7z', st, {'k': 'v'});
    await idx.save('/b.7z', st, {'k': 'v', 'k2': 'v2'});
    var stats = await idx.stats();
    expect(stats, hasLength(2));
    expect(stats.first.bytes, greaterThan(0));
    expect(stats.first.entryCount, greaterThan(0));
    await idx.clear('/a.7z');
    stats = await idx.stats();
    expect(stats, hasLength(1));
    expect(stats.single.archivePath, '/b.7z');
    await idx.clearAll();
    expect(await idx.stats(), isEmpty);
  });

  test('撤销历史 clearAll 删除磁盘快照与台账', () async {
    final tmp = await Directory.systemTemp.createTemp('a7_undo_clear_');
    final prev = AppPaths.overrideDataDir;
    AppPaths.overrideDataDir = tmp.path;
    addTearDown(() {
      AppPaths.overrideDataDir = prev;
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });
    final dir = Directory('${AppPaths.ensureDataDir()}/file-undo')
      ..createSync(recursive: true);
    File('${dir.path}/history.json').writeAsStringSync('[]');
    File('${dir.path}/snap.bin').writeAsStringSync('snapshot');
    final h = FileUndoHistory();
    addTearDown(h.dispose);
    await h.clearAll();
    expect(dir.existsSync(), isFalse);
    expect(h.canUndo, isFalse);
  });

  test('二进制比较读取上限 override 生效', () async {
    final tmp = await Directory.systemTemp.createTemp('a7_cmp_cap_');
    addTearDown(() {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });
    final a = File('${tmp.path}/a.bin');
    final b = File('${tmp.path}/b.bin');
    final head = List<int>.filled(128 * 1024, 0);
    a.writeAsBytesSync([...head, 2]);
    b.writeAsBytesSync([...head, 3]);
    const svc = FileCompareService();
    final small = await svc.compare(a.path, b.path, maxBytes: 64 * 1024);
    expect(small.binaryDiff, isEmpty, reason: '差异在 64KB 之外应被截断忽略');
    final big = await svc.compare(a.path, b.path, maxBytes: 256 * 1024);
    expect(big.binaryDiff, isNotEmpty);
  });

  test('搜索单文件上限 override 生效', () async {
    if (!await engine.isAvailable()) return;
    final tmp = await Directory.systemTemp.createTemp('a7_search_cap_');
    addTearDown(() {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });
    final src = File('${tmp.path}/s.txt')
      ..writeAsStringSync('CAP-SECRET-TOKEN payload');
    final arc = '${tmp.path}/s.7z';
    final created = await engine.create(
      inputs: [src.path],
      outputPath: arc,
      format: '7z',
      level: 1,
    );
    expect(created.success, isTrue);
    final capped = ArchiveContentSearchService(
      ArchiveService(engine: engine),
      maxFileBytes: 1,
      textIndex: ArchiveTextIndex(root: '${tmp.path}/idx1'),
    );
    final r1 = await capped.search(
      archivePaths: [arc],
      query: const ArchiveSearchQuery(keyword: 'CAP-SECRET-TOKEN'),
    );
    expect(r1.hits, isEmpty);
    final full = ArchiveContentSearchService(
      ArchiveService(engine: engine),
      textIndex: ArchiveTextIndex(root: '${tmp.path}/idx2'),
    );
    final r2 = await full.search(
      archivePaths: [arc],
      query: const ArchiveSearchQuery(keyword: 'CAP-SECRET-TOKEN'),
    );
    expect(r2.hits, isNotEmpty);
  }, timeout: const Timeout(Duration(minutes: 2)));
}
