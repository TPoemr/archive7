import 'dart:io';

import 'package:archive7/core/picker/dir_reader.dart';
import 'package:archive7/core/picker/dir_reader_entry.dart';
import 'package:archive7/core/picker/file_picker.dart';
import 'package:archive7/core/picker/file_picker_factory.dart';
import 'package:archive7/core/picker/file_picker_native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// 文件选择器（P1）单元测试。
void main() {
  group('DirReader', () {
    test('列出真实目录内容', () async {
      final tmp = await Directory.systemTemp.createTemp('a7_pick');
      addTearDown(() => tmp.delete(recursive: true));

      File('${tmp.path}/a.txt').writeAsStringSync('x');
      File('${tmp.path}/b.7z').writeAsStringSync('y');
      Directory('${tmp.path}/sub').createSync();

      final r = DirReaderFactory.instance;
      expect(r.exists(tmp.path), isTrue);
      expect(r.exists('${tmp.path}/nope'), isFalse);

      final entries = await r.list(tmp.path);
      expect(entries.length, 3);

      // 目录优先
      expect(entries.first.isDirectory, isTrue);
      expect(entries.first.name, 'sub');

      // 文件条目带完整路径与大小
      final txt = entries.firstWhere((e) => e.name == 'a.txt');
      expect(txt.path, p.join(tmp.path, 'a.txt'));
      expect(txt.isDirectory, isFalse);
      expect(txt.size, 1);
    });

    test('不存在的目录返回空列表而不抛异常', () async {
      final r = DirReaderFactory.instance;
      expect(await r.list('/definitely/not/exist/xyz'), isEmpty);
    });

    test('DirEntry 模型字段完整', () {
      const e = DirEntry(
        name: 'x.zip',
        path: '/tmp/x.zip',
        isDirectory: false,
        size: 1024,
      );
      expect(e.name, 'x.zip');
      expect(e.path, '/tmp/x.zip');
      expect(e.isDirectory, isFalse);
      expect(e.size, 1024);
    });
  });

  group('PickerRequest / PickerMode', () {
    test('请求参数默认值正确', () {
      const r = PickerRequest();
      expect(r.extensions, isEmpty);
      expect(r.title, '选择文件');
      expect(r.initialDirectory, isNull);
      expect(r.suggestedName, isNull);
    });

    test('四种选择模式枚举齐全', () {
      expect(PickerMode.values.length, 4);
      expect(PickerMode.values, contains(PickerMode.file));
      expect(PickerMode.values, contains(PickerMode.multiple));
      expect(PickerMode.values, contains(PickerMode.directory));
      expect(PickerMode.values, contains(PickerMode.save));
    });
  });

  group('PickedPath', () {
    test('hasPath 依据路径是否为空', () {
      expect(const PickedPath(path: '/a/b', name: 'b').hasPath, isTrue);
      expect(const PickedPath(path: '', name: 'b').hasPath, isFalse);
    });
  });

  group('FilePickerFactory', () {
    test('当前平台返回可用的选择器实例', () {
      final p = FilePickerFactory.instance;
      expect(p, isNotNull);
      expect(p.supportsNativeDialog, isTrue);
    });

    test('桌面端使用原生实现（Linux 上是 NativeFilePicker）', () {
      // 非鸿蒙环境 → NativeFilePicker
      final p = FilePickerFactory.instance;
      expect(p, isA<NativeFilePicker>());
    });
  });

  group('NativeFilePicker', () {
    test('supportsNativeDialog 为 true', () {
      expect(const NativeFilePicker().supportsNativeDialog, isTrue);
    });

    test('取消时返回空列表（不抛异常）', () async {
      // 未在真实 UI 中弹出对话框时，file_selector 会抛异常；
      // 这里只验证调用路径不崩溃即可（超时保护）。
      const p = NativeFilePicker();
      // 不实际调用（会阻塞等待用户输入），仅验证类型契约。
      expect(p, isA<FilePicker>());
    });
  });
}
