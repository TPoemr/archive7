import 'dart:io';

import 'package:archive7/core/integrity/integrity_service.dart';
import 'package:archive7/engine/archive_service.dart';
import 'package:archive7/core/integration/cli_action.dart';
import 'package:archive7/core/integration/cli_ipc.dart';
import 'package:archive7/core/integration/system_integration.dart';
import 'package:archive7/core/state/app_state.dart';
import 'package:archive7/core/state/models.dart';
import 'package:archive7/core/state/preferences_service.dart';
import 'package:archive7/core/theme/motion.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// 7 个「纯装饰开关」落地后的行为测试。
void main() {
  late Directory integrationHome;
  setUp(() {
    integrationHome = Directory.systemTemp.createTempSync('a7_integration_');
    SystemIntegrationService.dataHomeOverride = integrationHome.path;
  });
  tearDown(() {
    SystemIntegrationService.dataHomeOverride = null;
    if (integrationHome.existsSync()) {
      integrationHome.deleteSync(recursive: true);
    }
  });

  group('开关持久化', () {
    test('7 个开关都能写入并读回', () {
      final prefs = PreferencesService.memory();

      prefs.setBool(PreferencesService.kKeyboardNav, false);
      prefs.setBool(PreferencesService.kReduceMotion, true);
      prefs.setBool(PreferencesService.kIntegrityPulse, true);
      prefs.setBool(PreferencesService.kDragPack, false);
      prefs.setBool(PreferencesService.kContextMenu, true);
      prefs.setBool(PreferencesService.kFileManagerExt, true);
      prefs.setBool(PreferencesService.kQuickEntry, true);
      prefs.setString(PreferencesService.kPulseInterval, '45');

      expect(prefs.getBool(PreferencesService.kKeyboardNav), isFalse);
      expect(prefs.getBool(PreferencesService.kReduceMotion), isTrue);
      expect(prefs.getBool(PreferencesService.kIntegrityPulse), isTrue);
      expect(prefs.getBool(PreferencesService.kDragPack), isFalse);
      expect(prefs.getBool(PreferencesService.kContextMenu), isTrue);
      expect(prefs.getBool(PreferencesService.kFileManagerExt), isTrue);
      expect(prefs.getBool(PreferencesService.kQuickEntry), isTrue);
      expect(prefs.getString(PreferencesService.kPulseInterval), '45');
    });

    test('AppState 的开关 setter 会同步落盘', () {
      final st = AppState(prefs: PreferencesService.memory());
      addTearDown(st.dispose);

      st.setKeyboardNav(false);
      st.setReduceMotion(true);
      st.setDragPack(false);
      st.setContextMenu(true);
      st.setFileManagerExt(true);
      st.setQuickEntry(true);

      expect(st.keyboardNav, isFalse);
      expect(st.reduceMotion, isTrue);
      expect(st.dragPack, isFalse);
      expect(st.contextMenu, isTrue);
      expect(st.fileManagerExt, isTrue);
      expect(st.quickEntry, isTrue);
    });

    test('校验脉冲间隔下限为 10 秒', () {
      final st = AppState(prefs: PreferencesService.memory());
      addTearDown(st.dispose);

      st.setPulseInterval(3);
      expect(st.pulseInterval, 10);
      st.setPulseInterval(60);
      expect(st.pulseInterval, 60);
    });
  });

  group('减少动态效果', () {
    test('全局开关使动画时长降为 0', () {
      A7MotionConfig.setReduceMotion(false);
      expect(A7MotionConfig.reduceMotion, isFalse);

      A7MotionConfig.setReduceMotion(true);
      expect(A7MotionConfig.reduceMotion, isTrue);
      expect(a7ReduceMotion, isTrue);

      A7MotionConfig.setReduceMotion(false);
    });
  });

  group('完整性校验服务', () {
    test('未校验时无结果', () {
      final svc = IntegrityService();
      expect(svc.resultOf('/nonexistent'), isNull);
      expect(svc.resultCount, 0);
      expect(svc.isRunning, isFalse);
    });

    test('校验失败（文件不存在）记录 invalid 状态', () async {
      final svc = IntegrityService();
      var notified = 0;
      IntegrityResult? last;
      svc.onChanged = (path, result) {
        notified++;
        last = result;
      };

      final file = _makeArchive('/tmp/a7_nonexistent_xyz.7z');
      await svc.checkNow([file]);

      expect(notified, greaterThanOrEqualTo(1));
      expect(last, isNotNull);
      expect(last!.state, IntegrityState.invalid);
      expect(svc.resultOf(file.fullPath)?.state, IntegrityState.invalid);
    });

    test('校验真实归档得到 valid 状态', () async {
      // 造一个真实的 zip
      final tmp = await Directory.systemTemp.createTemp('a7_integrity');
      addTearDown(() => tmp.delete(recursive: true));

      // 先写源文件，再用归档服务压缩（走真实 7-Zip 引擎）
      await File('${tmp.path}/data.txt').writeAsString('payload');
      final zipPath = '${tmp.path}/ok.zip';
      final arcSvc = ArchiveService();
      final cr = await arcSvc.compress(
        inputs: ['${tmp.path}/data.txt'],
        outputPath: zipPath,
        format: 'zip',
      );
      expect(cr.success, isTrue, reason: '压缩应成功：${cr.message}');
      expect(await File(zipPath).exists(), isTrue);

      final svc = IntegrityService();
      final file = _makeArchive(zipPath);
      await svc.checkNow([file]);

      final res = svc.resultOf(zipPath);
      expect(res, isNotNull);
      expect(res!.state, IntegrityState.valid);
    });

    test('停止后定时器被取消', () {
      final svc = IntegrityService();
      svc.start(
        interval: const Duration(seconds: 1),
        targetsProvider: () => const [],
      );
      expect(svc.isRunning, isTrue);
      svc.stop();
      expect(svc.isRunning, isFalse);
    });
  });

  group('系统集成产物', () {
    test('安装后生成 mime / desktop / nautilus 三件产物', () {
      const svc = SystemIntegrationService();
      final result = svc.install(
        enableContextMenu: true,
        enableFileManagerExt: true,
        enableDragDrop: true,
      );

      expect(result.ok, isTrue, reason: result.error ?? '');
      expect(result.installed, contains('mime'));
      expect(result.installed, contains('desktop'));
      expect(result.installed, contains('nautilus'));
      expect(result.installed, contains('nautilus-scripts'));

      // 产物真实存在
      expect(File(SystemIntegrationService.mimeFile).existsSync(), isTrue);
      expect(File(SystemIntegrationService.desktopFile).existsSync(), isTrue);
      expect(
          File(SystemIntegrationService.nautilusScript).existsSync(), isTrue);
      expect(File(SystemIntegrationService.extractScript).existsSync(), isTrue);
      expect(File(SystemIntegrationService.testScript).existsSync(), isTrue);
      expect(
        File(SystemIntegrationService.compressScript).existsSync(),
        isTrue,
      );
      expect(
        Process.runSync(
          'sh',
          ['-n', SystemIntegrationService.extractScript],
        ).exitCode,
        0,
      );
      expect(
        Process.runSync('sh', ['-n', SystemIntegrationService.testScript])
            .exitCode,
        0,
      );
      expect(
        Process.runSync('sh', ['-n', SystemIntegrationService.compressScript])
            .exitCode,
        0,
      );

      // desktop 含 MimeType 与 Actions
      final desktop =
          File(SystemIntegrationService.desktopFile).readAsStringSync();
      expect(desktop, contains('MimeType='));
      expect(desktop, contains('Actions='));
      expect(desktop, contains('[Desktop Action ExtractHere]'));
      expect(desktop, contains('[Desktop Action TestArchive]'));
      expect(desktop, contains('[Desktop Action Compress]'));

      // mime 含归档 glob
      final mime = File(SystemIntegrationService.mimeFile).readAsStringSync();
      expect(mime, contains('*.7z'));
      expect(mime, contains('*.zip'));
      expect(mime, contains('*.iso'));

      // nautilus 扩展含关键实现
      final script =
          File(SystemIntegrationService.nautilusScript).readAsStringSync();
      expect(script, contains('Nautilus.MenuProvider'));
      expect(script, contains('get_file_items'));
      expect(script, contains(SystemIntegrationService.executablePath));
      expect(script, isNot(contains('启动.sh')));
    });

    test('关闭某项后对应产物被移除', () {
      const svc = SystemIntegrationService();
      svc.install(
        enableContextMenu: false,
        enableFileManagerExt: false,
        enableDragDrop: true,
      );

      expect(File(SystemIntegrationService.mimeFile).existsSync(), isFalse);
      expect(
          File(SystemIntegrationService.nautilusScript).existsSync(), isFalse);
      expect(
          File(SystemIntegrationService.extractScript).existsSync(), isFalse);
      expect(File(SystemIntegrationService.testScript).existsSync(), isFalse);
      expect(File(SystemIntegrationService.desktopFile).existsSync(), isTrue);

      final desktop =
          File(SystemIntegrationService.desktopFile).readAsStringSync();
      expect(desktop, isNot(contains('MimeType=')));
      expect(desktop, isNot(contains('[Desktop Action ExtractHere]')));
    });

    test('状态查询反映实际文件存在性', () {
      const svc = SystemIntegrationService();
      svc.install(
        enableContextMenu: true,
        enableFileManagerExt: true,
        enableDragDrop: true,
      );
      final s = svc.status();
      expect(s['mime'], isTrue);
      expect(s['desktop'], isTrue);
      expect(s['nautilus'], isTrue);
      expect(s['nautilus_scripts'], isTrue);
    });
  }, skip: !Platform.isLinux);

  group('命令行动作解析', () {
    test('空参数为空动作', () {
      expect(CliAction.parse(const []).isEmpty, isTrue);
    });

    test('--extract-here 解析出路径', () {
      final a = CliAction.parse(['--extract-here', '/tmp/a.7z', '/tmp/b.zip']);
      expect(a.kind, '--extract-here');
      expect(a.paths, ['/tmp/a.7z', '/tmp/b.zip']);
    });

    test('--test 解析出路径', () {
      final a = CliAction.parse(['--test', '/tmp/a.7z']);
      expect(a.kind, '--test');
      expect(a.paths, ['/tmp/a.7z']);
    });

    test('--compress 用于普通文件右键压缩', () {
      final a = CliAction.parse(['--compress', '/tmp/a.txt']);
      expect(a.kind, '--compress');
      expect(a.paths, ['/tmp/a.txt']);
    });

    test('裸路径视为 open', () {
      final a = CliAction.parse(['/tmp/a.7z']);
      expect(a.kind, '--open');
      expect(a.paths, ['/tmp/a.7z']);
    });

    test('选项参数被过滤', () {
      final a = CliAction.parse(['--test', '--verbose', '/tmp/a.7z']);
      expect(a.paths, ['/tmp/a.7z']);
    });

    test('parseRaw 剔除 argv[0]，无参数启动不会误触发 open', () {
      expect(
        CliAction.parseRaw(['/tmp/桌面/ARCHIVE 7/archive7']).isEmpty,
        isTrue,
      );
      final a = CliAction.parseRaw([
        '/tmp/桌面/ARCHIVE 7/archive7',
        '/tmp/a.7z',
      ]);
      expect(a.kind, '--open');
      expect(a.paths, ['/tmp/a.7z']);
    });

    test('OIDC 回跳 URL 识别为认证动作而不是文件路径', () {
      const callback =
          'archive7://auth/callback#state=s&accessToken=a&refreshToken=r';
      final action = CliAction.parse([callback]);
      expect(action.kind, '--auth-callback');
      expect(action.paths, [callback]);
      expect(CliAction.parseRaw(['archive7.exe', callback]).kind,
          '--auth-callback');
    });

    test('普通文件拖到桌面图标会使用默认设置自动压缩', () async {
      final backend = ArchiveService();
      if (!await backend.isAvailable()) return;
      final tmp = await Directory.systemTemp.createTemp('a7_icon_drop_');
      addTearDown(() => tmp.delete(recursive: true));
      final source = File('${tmp.path}/payload.txt')
        ..writeAsStringSync('desktop icon drag');
      final st = AppState(prefs: PreferencesService.memory());
      addTearDown(st.dispose);
      await CliRunner.run(
        st,
        CliAction(kind: '--open', paths: [source.path]),
      );
      final output = '${tmp.path}/payload.7z';
      final sw = Stopwatch()..start();
      // 并行执行时 CPU 争抢会拖慢 7-Zip 子进程，窗口放宽到 30s。
      while (sw.elapsed < const Duration(seconds: 30) &&
          (!File(output).existsSync() ||
              !st.files.any((f) => f.fullPath == output))) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(File(output).existsSync(), isTrue,
          reason: '未生成 $output；任务=${_taskDump(st)}');
      expect(st.files.any((f) => f.fullPath == output), isTrue);
      expect(st.currentDir, tmp.path);
    });
  });

  group('已运行实例的命令行 IPC', () {
    test('Unix socket 能把二次拖入路径交给真实压缩任务', () async {
      final backend = ArchiveService();
      if (!await backend.isAvailable()) return;
      final tmp = await Directory.systemTemp.createTemp('a7_cli_ipc_');
      final path = '${tmp.path}/cli.sock';
      CliIpcServer.socketPathOverride = path;
      addTearDown(() async {
        await CliIpcServer.close();
        CliIpcServer.socketPathOverride = null;
        if (await tmp.exists()) await tmp.delete(recursive: true);
      });
      final source = File('${tmp.path}/ipc.txt')
        ..writeAsStringSync('ipc payload');
      final st = AppState(prefs: PreferencesService.memory());
      addTearDown(st.dispose);
      await CliIpcServer.start(st);
      final socket = await Socket.connect(
        InternetAddress(path, type: InternetAddressType.unix),
        0,
      );
      socket.write('--compress\u0000${source.path}\u0000');
      await socket.flush();
      await socket.close();

      final output = '${tmp.path}/ipc.7z';
      final sw = Stopwatch()..start();
      // 并行执行时 CPU 争抢会拖慢 7-Zip 子进程，窗口放宽到 30s。
      while (sw.elapsed < const Duration(seconds: 30) &&
          !File(output).existsSync()) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(File(output).existsSync(), isTrue,
          reason: '未生成 $output；任务=${_taskDump(st)}');
    }, skip: !Platform.isLinux);
  });
}

/// 构造测试用的 [ArchiveFile]。
ArchiveFile _makeArchive(String path) {
  final name = path.split('/').last;
  final dot = name.lastIndexOf('.');
  final ext = dot > 0 ? name.substring(dot + 1) : '';
  final base = dot > 0 ? name.substring(0, dot) : name;
  return ArchiveFile(
    name: base,
    ext: ext,
    size: '0 B',
    packed: '—',
    ratio: 0,
    type: ext.toUpperCase(),
    date: '',
    crc: '—',
    kind: 'archive',
    path: path.contains('/') ? path.substring(0, path.lastIndexOf('/')) : '.',
    color: const Color(0xFF5B6CFF),
    fullPath: path,
  );
}

/// 失败时输出任务快照，便于判断是「没启动」还是「卡住」。
String _taskDump(AppState st) {
  if (st.tasks.isEmpty) return '<空：压缩任务未入队>';
  return st.tasks
      .map((t) => '${t.name}/${t.state.name}/${(t.pct * 100).round()}%')
      .join(', ');
}
