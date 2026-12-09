import 'dart:io';

import 'package:archive7/core/picker/text_saver.dart';
import 'package:archive7/core/picker/text_saver_io.dart';
import 'package:archive7/core/state/app_state.dart';
import 'package:archive7/core/state/models.dart';
import 'package:archive7/core/state/preferences_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// 空回调接线后的行为测试。
void main() {
  group('完整性校验脉冲开关', () {
    test('setIntegrityPulse 切换状态并落盘', () {
      final st = AppState(prefs: PreferencesService.memory());
      addTearDown(st.dispose);

      expect(st.integrityPulse, isFalse);
      st.setIntegrityPulse(true);
      expect(st.integrityPulse, isTrue);
      expect(st.prefs.getBool(PreferencesService.kIntegrityPulse), isTrue);

      st.setIntegrityPulse(false);
      expect(st.integrityPulse, isFalse);
      expect(st.prefs.getBool(PreferencesService.kIntegrityPulse), isFalse);
    });
  });

  group('限速偏好滑块', () {
    test('setSpeedLimit 夹取范围并持久化', () {
      final st = AppState(prefs: PreferencesService.memory());
      addTearDown(st.dispose);

      expect(st.speedLimit, 100);

      st.setSpeedLimit(35);
      expect(st.speedLimit, 35);
      expect(st.prefs.getString(PreferencesService.kSpeedLimit), '35');

      st.setSpeedLimit(-5);
      expect(st.speedLimit, 10);

      st.setSpeedLimit(150);
      expect(st.speedLimit, 100);
    });

    test('限速偏好在重启后恢复', () {
      final prefs = PreferencesService.memory();
      final st1 = AppState(prefs: prefs);
      st1.setSpeedLimit(42);
      st1.dispose();

      final st2 = AppState(prefs: prefs);
      addTearDown(st2.dispose);
      st2.restoreFromPrefs();
      expect(st2.speedLimit, 42);
    });
  });

  group('检查器侧栏显隐', () {
    test('close / open / toggle 联动状态', () {
      final st = AppState(prefs: PreferencesService.memory());
      addTearDown(st.dispose);

      expect(st.inspectorOpen, isTrue);
      st.closeInspector();
      expect(st.inspectorOpen, isFalse);
      st.openInspector();
      expect(st.inspectorOpen, isTrue);
      st.toggleInspector();
      expect(st.inspectorOpen, isFalse);
    });

    test('无聚焦文件时自动折叠，选中文件后自动展开，手动关闭后保持', () {
      final st = AppState(prefs: PreferencesService.memory());
      addTearDown(st.dispose);

      expect(st.inspectorHasContent, isFalse);
      expect(st.inspectorEffectiveOpen, isFalse);

      const file = ArchiveFile(
        name: 'demo',
        ext: 'txt',
        size: '1 B',
        packed: '1 B',
        ratio: 100,
        type: '文件',
        date: '',
        crc: '—',
        kind: 'file',
        path: '/tmp',
        color: Color(0xFF60A5FA),
        fullPath: '/tmp/demo.txt',
      );
      st.setFiles([file]);
      st.closeInspector(); // 手动关闭：后续选中文件不应再自动弹出
      st.focusFile(0);
      expect(st.inspectorHasContent, isTrue);
      expect(st.inspectorEffectiveOpen, isFalse);

      st.openInspector();
      expect(st.inspectorEffectiveOpen, isTrue);
    });
  });

  group('批处理脚本写盘', () {
    test('IoTextSaver 真实写入并可读回', () async {
      final dir = await Directory.systemTemp.createTemp('a7_saver_');
      addTearDown(() => dir.delete(recursive: true));
      final path = '${dir.path}/commands.bat';

      final result = await const IoTextSaver().save(path, '7z a out.7z src');
      expect(result.ok, isTrue);
      expect(result.path, path);
      expect(await File(path).readAsString(), '7z a out.7z src');
    });

    test('IoTextSaver 失败路径返回失败结果而不抛异常', () async {
      final result = await const IoTextSaver().save('', 'x');
      expect(result.ok, isFalse);
      expect(result.message, contains('路径为空'));
    });

    test('结果构造器保持字段一致', () {
      const ok = SaveTextResult.success('/tmp/a.bat');
      expect(ok.ok, isTrue);
      expect(ok.path, '/tmp/a.bat');
      expect(ok.message, isEmpty);

      const fail = SaveTextResult.failure('boom');
      expect(fail.ok, isFalse);
      expect(fail.path, isEmpty);
      expect(fail.message, 'boom');
    });
  });
}
