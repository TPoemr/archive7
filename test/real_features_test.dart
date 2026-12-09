import 'dart:io';

import 'package:archive7/core/security/archive_security.dart';
import 'package:archive7/core/state/app_state.dart';
import 'package:archive7/core/state/preferences_service.dart';
import 'package:archive7/engine/archive_service.dart';
import 'package:archive7/engine/process_archive_engine.dart';
import 'package:archive7/ui/widgets/file_picker_dialog.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final engine = ProcessArchiveEngine();

  group('远程预设仓库', () {
    test('从 HTTP JSON 源加载并完整应用分卷和加密参数', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) {
        request.response.headers.contentType = ContentType.json;
        request.response.write('''
[
  {
    "name": "团队备份",
    "description": "测试远程预设",
    "format": "7z",
    "level": 8,
    "tags": ["远程", "分卷"],
    "volumeMb": 2048,
    "encryptContent": true,
    "encryptNames": true
  }
]
''');
        request.response.close();
      });
      addTearDown(() => server.close(force: true));

      final prefs = PreferencesService.memory();
      final st = AppState(prefs: prefs);
      addTearDown(st.dispose);
      final ok = await st.refreshPresetMarket(
        'http://${server.address.address}:${server.port}/presets.json',
      );
      expect(ok, isTrue, reason: st.presetMarketError);
      expect(st.remotePresets, hasLength(1));
      st.applyPreset(st.remotePresets.single);
      expect(st.defaultFormat, '7z');
      expect(st.defaultLevel, 8);
      expect(st.defaultVolumeMb, 2048);
      expect(st.defaultEncrypt, isTrue);
      expect(st.defaultEncryptNames, isTrue);
    });
  });

  group('真实试压缩估算', () {
    test('使用真实样本生成体积和耗时估算', () async {
      if (!await engine.isAvailable()) return;
      final tmp = await Directory.systemTemp.createTemp('a7_estimate_test_');
      addTearDown(() async {
        if (tmp.existsSync()) await tmp.delete(recursive: true);
      });
      final source = File('${tmp.path}/text.txt');
      await source.writeAsString('compressible payload ' * 2000000);

      final estimate = await engine.estimateCompression(
        inputs: [source.path],
        format: '7z',
        level: 5,
      );
      expect(estimate, isNotNull);
      expect(estimate!.sampledBytes, greaterThan(0));
      expect(estimate.totalInputBytes, greaterThan(estimate.sampledBytes));
      expect(estimate.estimatedArchiveBytes, greaterThan(0));
      expect(estimate.estimatedDuration.inMilliseconds, greaterThan(0));
    });
  });

  group('安全扫描与归档内预览', () {
    test('脚本签名会触发高风险并阻止默认继续', () async {
      if (!await engine.isAvailable()) return;
      final tmp = await Directory.systemTemp.createTemp('a7_security_');
      addTearDown(() async {
        if (tmp.existsSync()) await tmp.delete(recursive: true);
      });
      final script = File('${tmp.path}/install.sh')
        ..writeAsStringSync('#!/bin/sh\necho unsafe\n');
      final archive = '${tmp.path}/script.7z';
      expect(
        (await engine.create(
          inputs: [script.path],
          outputPath: archive,
          format: '7z',
        ))
            .success,
        isTrue,
      );

      final service = ArchiveService(engine: engine);
      final result = await const ArchiveSecurityScanner().scan(
        service,
        archive,
      );
      expect(result.encrypted, isFalse);
      expect(result.blocking, isTrue);
      expect(
        result.findings.any((f) =>
            f.label.contains('签名') && f.severity == SecuritySeverity.danger),
        isTrue,
      );

      final preview = await service.readInside(archive, 'install.sh');
      expect(String.fromCharCodes(preview), contains('#!/bin/sh'));
    });
  });

  group('归档内去重副本', () {
    test('删除重复条目后生成新的可校验归档，原归档不变', () async {
      if (!await engine.isAvailable()) return;
      final tmp = await Directory.systemTemp.createTemp('a7_dedup_test_');
      addTearDown(() async {
        if (tmp.existsSync()) await tmp.delete(recursive: true);
      });
      final src = Directory('${tmp.path}/src')..createSync();
      await File('${src.path}/a.txt').writeAsString('same');
      await File('${src.path}/b.txt').writeAsString('same');
      await File('${src.path}/unique.txt').writeAsString('unique');
      final archive = '${tmp.path}/source.7z';
      expect(
        (await engine.create(
          inputs: [src.path],
          outputPath: archive,
          format: '7z',
        ))
            .success,
        isTrue,
      );
      final before = await engine.listInside(archive);
      expect(before.any((e) => e.path.endsWith('b.txt')), isTrue);

      final out = '${tmp.path}/dedup.7z';
      final result = await engine.removeEntries(
        archivePath: archive,
        entryPaths: ['src/b.txt'],
        outputPath: out,
      );
      expect(result.success, isTrue, reason: result.message);
      expect(File(out).existsSync(), isTrue);
      final after = await engine.listInside(out);
      expect(after.any((e) => e.path.endsWith('a.txt')), isTrue);
      expect(after.any((e) => e.path.endsWith('b.txt')), isFalse);
      expect(
        (await engine.listInside(archive)).any((e) => e.path.endsWith('b.txt')),
        isTrue,
        reason: '原归档必须保持不变',
      );
    });
  });

  group('命令与文件选择器', () {
    test('列出/测试/解压生成各自正确的 7zz 命令', () {
      final list = engine.buildCommand(
        operation: 'l',
        source: '/tmp/a.7z',
        output: 'ignored.7z',
      );
      final test = engine.buildCommand(
        operation: 't',
        source: '/tmp/a.7z',
        output: 'ignored.7z',
      );
      final extract = engine.buildCommand(
        operation: 'x',
        source: '/tmp/a.7z',
        output: '/tmp/out',
      );
      expect(list, '7zz l "/tmp/a.7z"');
      expect(test, '7zz t "/tmp/a.7z"');
      expect(extract, contains('-o"/tmp/out"'));
      expect(extract, isNot(contains('ignored')));
    });

    test('文件选择器优先使用真实 HOME', () {
      final home = preferredFilePickerHome(
        {'HOME': '/home/alice', 'USERPROFILE': '/unused'},
        (path) => path == '/home/alice' || path == '/home',
      );
      expect(home, '/home/alice');
    });

    test('加密能力文案来自真实可创建格式', () async {
      if (!await engine.isAvailable()) return;
      final st = AppState(service: ArchiveService(engine: engine));
      addTearDown(st.dispose);
      await st.probeBackend();
      expect(st.canCreateEncryptedArchive, isTrue);
      expect(st.encryptionCapabilitySummary, contains('7z：AES-256'));
    });
  });
}
