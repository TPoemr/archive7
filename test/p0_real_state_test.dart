import 'package:archive7/core/router.dart';
import 'package:archive7/core/state/app_state.dart';
import 'package:archive7/core/state/models.dart';
import 'package:archive7/core/state/preferences_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('空状态：不再用种子数据冒充', () {
    test('新实例的文件/任务/建议都为空', () {
      final st = AppState(prefs: PreferencesService.memory());
      addTearDown(st.dispose);
      expect(st.files, isEmpty);
      expect(st.tasks, isEmpty);
      expect(st.suggestions, isEmpty);
      expect(st.notices, isEmpty);
    });

    test('stats 在空列表下不崩溃且为 0', () {
      final st = AppState(prefs: PreferencesService.memory());
      addTearDown(st.dispose);
      final s = st.stats;
      expect(s['files'], '0');
      expect(s['ratio'], '0%');
    });
  });

  group('同步：统一状态且默认未连接', () {
    test('桌面支持真实后端但默认未配置', () {
      final st = AppState(prefs: PreferencesService.memory());
      addTearDown(st.dispose);
      expect(st.syncSupported, isTrue);
      expect(st.syncCenter.configured, isFalse);
      expect(st.syncCenter.devices, isEmpty);
      expect(st.syncCenter.folders, isEmpty);
      expect(st.syncCenter.transfers, isEmpty);
      expect(st.syncCenter.conflicts, isEmpty);
    });

    test('syncNow 打开同步中心且不伪造同步时间', () {
      final st = AppState(prefs: PreferencesService.memory());
      addTearDown(st.dispose);
      st.syncNow();
      expect(st.currentView, ViewKey.sync);
      expect(st.syncCenter.lastSyncedAt, isNull);
      expect(st.notices.first.title, '同步中心');
      expect(st.notices.first.view, 'sync');
    });
  });

  group('建议：不可执行项不伪造台账', () {
    test('无可执行路径的建议不写入回收记录', () async {
      final st = AppState(prefs: PreferencesService.memory());
      addTearDown(st.dispose);

      // 手动注入一条无路径（不可执行）的建议
      final before = st.reclaimLog.length;
      st.debugSetSuggestions([
        Suggestion(
          title: '示例建议',
          desc: '无真实路径',
          icon: 'zap',
          tone: 'amber',
          gain: '340 MB',
          gainMb: 340,
          kind: 'demo',
        ),
      ]);
      await st.applySuggestion(0);

      expect(st.reclaimLog.length, before, reason: '不可执行建议不应写台账');
      expect(st.suggestions.first.applied, isFalse);
    });
  });

  group('聚焦文件：检查器跟随选中项', () {
    test('focusFile 与 focusedArchiveFile 联动', () {
      final st = AppState(prefs: PreferencesService.memory());
      addTearDown(st.dispose);
      st.setFiles([
        const ArchiveFile(
          name: 'a',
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
          fullPath: '/tmp/a.7z',
        ),
        const ArchiveFile(
          name: 'b',
          ext: 'zip',
          size: '2 MB',
          packed: '1 MB',
          ratio: 50,
          type: 'ZIP',
          date: '',
          crc: '—',
          kind: 'archive',
          path: '.',
          color: Colors.green,
          fullPath: '/tmp/b.zip',
        ),
      ]);

      st.focusFile(1);
      expect(st.focusedArchiveFile?.fullPath, '/tmp/b.zip');
      st.focusFile(null);
      expect(st.focusedArchiveFile, isNull);
      st.focusFile(99); // 越界
      expect(st.focusedArchiveFile, isNull);
    });
  });

  test('任务完成可更新只读目录扫描结果且不产生重复路径', () {
    final st = AppState(prefs: PreferencesService.memory());
    addTearDown(st.dispose);
    const old = ArchiveFile(
      name: 'old',
      ext: 'txt',
      size: '1 B',
      packed: '—',
      ratio: 0,
      type: 'TXT',
      date: '',
      crc: '—',
      kind: 'code',
      path: '/tmp',
      color: Colors.blue,
      fullPath: '/tmp/old.txt',
    );
    st.setFiles(List.unmodifiable([old]));
    final task = st.addTask(
      name: 'new.zip',
      sub: '正在压缩',
      color: Colors.blue,
      op: 'compress',
      source: '/tmp/input.txt',
      output: '/tmp/new.zip',
      format: 'zip',
    );
    const result = ArchiveFile(
      name: 'new',
      ext: 'zip',
      size: '2 B',
      packed: '2 B',
      ratio: 0,
      type: 'ZIP',
      date: '',
      crc: '—',
      kind: 'archive',
      path: '/tmp',
      color: Colors.green,
      fullPath: '/tmp/new.zip',
    );
    st.taskDone(task, result);
    expect(st.files.first.fullPath, '/tmp/new.zip');
    expect(st.files.last.fullPath, '/tmp/old.txt');
    st.taskDone(task, result);
    expect(
      st.files.where((f) => f.fullPath == '/tmp/new.zip'),
      hasLength(1),
    );
  });
}
