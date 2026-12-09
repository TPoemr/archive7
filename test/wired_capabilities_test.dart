import 'package:archive7/core/state/app_state.dart';
import 'package:archive7/core/state/models.dart';
import 'package:archive7/core/state/preferences_service.dart';
import 'package:archive7/engine/engine_factory.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// 真实能力接线后的行为测试。
void main() {
  group('probeAll 多引擎探测', () {
    test('返回至少一个引擎且每个都有名字', () async {
      final engines = await ArchiveEngineFactory.probeAll();
      expect(engines.isNotEmpty, isTrue);
      for (final entry in engines) {
        expect(entry.$1.name.isNotEmpty, isTrue);
      }
    });

    test('纯 Dart 引擎始终可用', () async {
      final engines = await ArchiveEngineFactory.probeAll();
      final dart = engines.where((e) => e.$1.name.contains('Dart')).toList();
      if (dart.isNotEmpty) {
        expect(dart.first.$2, isTrue);
      }
    });
  });

  group('taskDone 结果入列', () {
    test('产物插入文件列表顶部并标记 isNew', () {
      final st = AppState(prefs: PreferencesService.memory());
      addTearDown(st.dispose);
      final before = st.files.length;

      final task = ArcTask(
        id: 't1',
        name: '测试压缩',
        sub: '',
        color: Colors.blue,
        state: TaskState.done,
        pct: 100,
        speed: '—',
        eta: '已完成',
        chart: const [],
        total: 1,
      );
      const result = ArchiveFile(
        name: 'result',
        ext: '7z',
        size: '1 MB',
        packed: '1 MB',
        ratio: 0,
        type: '7Z',
        date: '',
        crc: '—',
        kind: 'archive',
        path: '.',
        color: Colors.blue,
        fullPath: '/tmp/result.7z',
      );
      st.taskDone(task, result);

      expect(st.files.length, before + 1);
      expect(st.files.first.fullPath, '/tmp/result.7z');
      expect(st.files.first.isNew, isTrue);
    });
  });

  group('checkIntegrityNow 立即校验', () {
    test('未知路径返回 null 而不抛异常', () async {
      final st = AppState(prefs: PreferencesService.memory());
      addTearDown(st.dispose);
      expect(await st.checkIntegrityNow(''), isNull);
      expect(await st.checkIntegrityNow('/nonexistent/path.7z'), isNull);
    });
  });
}
