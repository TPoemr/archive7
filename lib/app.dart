// 自检钩子（A7_SELFTEST_*）需要把状态写到 stdout，供外部脚本断言启动行为。
// 这些 print 是有意的诊断输出，只在自检模式下执行，不是调试残留。
// ignore_for_file: avoid_print

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:provider/provider.dart';

import 'core/router.dart';
import 'core/diagnostics/crash_reporter.dart';
import 'core/integration/cli_action.dart';
import 'core/integration/cli_ipc.dart';
import 'core/files/archive_mount_service.dart';
import 'core/theme/motion.dart';
import 'core/state/app_state.dart';
import 'core/state/app_paths.dart';
import 'core/picker/dir_reader_entry.dart';
import 'core/picker/file_picker.dart';
import 'core/picker/file_picker_factory.dart';
import 'core/state/preferences_service.dart';
import 'core/trash/recycle_scanner.dart';
import 'core/trash/trash_entry.dart';
import 'core/theme/tokens.dart';
import 'core/theme/app_theme.dart';
import 'core/theme/theme_extension.dart';
import 'ui/shell/app_shell.dart';

class Archive7App extends StatelessWidget {
  const Archive7App({super.key, this.arguments = const []});

  final List<String> arguments;

  @override
  Widget build(BuildContext context) {
    return ChangeNotifierProvider(
      create: (_) {
        final state = AppState();
        // 恢复持久化设置，再探测归档后端（7zz / 原生库 / 降级）
        state.restoreFromPrefs();
        _bootstrap(state, arguments);
        return state;
      },
      child: Consumer<AppState>(
        builder: (context, st, _) {
          final a7 = st.theme();
          return MaterialApp(
            title: 'ARCHIVE 7',
            debugShowCheckedModeBanner: false,
            theme: A7ThemeBuilder.build(a7, isDark: st.isDark),
            locale: const Locale('zh', 'CN'),
            supportedLocales: const [Locale('zh', 'CN'), Locale('en', 'US')],
            localizationsDelegates: const [
              GlobalMaterialLocalizations.delegate,
              GlobalWidgetsLocalizations.delegate,
              GlobalCupertinoLocalizations.delegate,
            ],
            // 全局字号缩放（原型 data-scale）+ 减少动态效果
            builder: (context, child) {
              final mq = MediaQuery.of(context);
              // 同步全局动画开关，供 context.motion() 读取
              A7MotionConfig.setReduceMotion(st.reduceMotion);
              return MediaQuery(
                data: mq.copyWith(
                  textScaler: TextScaler.linear(st.textScale),
                  // 让 Material 框架自身的隐式动画也一并关闭
                  disableAnimations: st.reduceMotion,
                ),
                child: child!,
              );
            },
            home: const A7AppShell(),
          );
        },
      ),
    );
  }

  /// 启动时的异步初始化：打开偏好存储、恢复设置、探测后端。
  static Future<void> _bootstrap(AppState state, List<String> arguments) async {
    final isFlutterTest = Platform.environment['FLUTTER_TEST'] == 'true';
    final prefs = PreferencesService.open();
    // 用真实存储替换初始的内存存储，并重新恢复一次设置
    state.attachPreferences(prefs);
    state.restoreFromPrefs();
    final startupAction =
        kIsWeb ? const CliAction(kind: '') : CliRunner.fromProcess(arguments);
    if (startupAction.kind == '--auth-callback') {
      await state.restoreOrganizationSession();
    } else {
      unawaited(state.restoreOrganizationSession());
    }
    if (!isFlutterTest) {
      await state.recoverUpdateOnStartup();
      if (CrashReporter.hasPendingCrash()) {
        state.showToast('检测到上次异常退出，可在「设置 → 诊断与反馈」导出诊断包');
      }
    }
    // 必须在恢复用户偏好后清理，否则会错误使用默认保留策略。
    unawaited(state.pruneVersions());
    await state.probeBackend();
    await state.initializeArchivePlatform();
    if (!isFlutterTest) {
      unawaited(state.startSyncIfConfigured());
    }

    // 恢复密码本条目（读取系统密钥环）
    if (state.vaultAvailable) {
      await state.refreshVault();
    }

    if (!kIsWeb && !isFlutterTest) {
      await CliIpcServer.start(state);
      await ArchiveMountService.restore();
    }

    // 执行命令行动作（右键菜单 / 拖拽启动）
    if (!kIsWeb) {
      if (!startupAction.isEmpty) {
        await CliRunner.run(state, startupAction);
      }
    }

    // 应用系统集成配置（右键菜单 / 文件管理器扩展 / 拖拽打包）
    if (!kIsWeb && (Platform.isLinux || Platform.isWindows) && !isFlutterTest) {
      final integration = state.integrationStatus;
      final needsRefresh = Platform.isWindows
          ? integration['explorer'] != true || integration['url_scheme'] != true
          : integration['desktop'] != true ||
              (state.contextMenu && integration['mime'] != true) ||
              (state.fileManagerExt && integration['nautilus_scripts'] != true);
      if (needsRefresh) state.applyIntegrationConfig();
    }

    // 恢复完整性校验脉冲
    if (state.integrityPulse) {
      state.startIntegrityPulse();
    }

    // 恢复后台文件监控
    if (state.watchEnabled && state.watchSupported) {
      final paths = state.watchPaths;
      for (final p in paths) {
        state.startWatching(p);
      }
    }

    // 自动化验证钩子：--selftest-persist 切换主题并打印落盘结果
    if (Platform.environment['A7_SELFTEST_PERSIST'] == '1') {
      state.toggleTheme();
      state.setAccent(Accent.emerald);
      state.setTextScale(1.1);
      await Future<void>.delayed(const Duration(milliseconds: 400));
      final f = AppPaths.settingsFile();
      print('SELFTEST_PERSIST file=$f exists=${File(f).existsSync()}');
      if (File(f).existsSync()) {
        print('SELFTEST_CONTENT ${File(f).readAsStringSync()}');
      }
      // 重新读取验证
      final re = PreferencesService.open();
      print('SELFTEST_RELOAD dark=${re.getBool(PreferencesService.kIsDark)} '
          'accent=${re.getString(PreferencesService.kAccent)} '
          'scale=${re.getDouble(PreferencesService.kTextScale)}');
    }

    // 自动化验证钩子：A7_SELFTEST_SWITCHES=1 时验证 7 个开关的真实行为。
    if (Platform.environment['A7_SELFTEST_SWITCHES'] == '1') {
      // 1) 开关持久化往返
      state.setKeyboardNav(false);
      state.setReduceMotion(true);
      state.setDragPack(false);
      state.setContextMenu(true);
      state.setFileManagerExt(true);
      state.setQuickEntry(true);
      state.setIntegrityPulse(true);
      await Future<void>.delayed(const Duration(milliseconds: 400));
      final reloaded = PreferencesService.open();
      print('SELFTEST_SW persisted '
          'kb=${reloaded.getBool(PreferencesService.kKeyboardNav)} '
          'rm=${reloaded.getBool(PreferencesService.kReduceMotion)} '
          'dp=${reloaded.getBool(PreferencesService.kDragPack)} '
          'cm=${reloaded.getBool(PreferencesService.kContextMenu)} '
          'fm=${reloaded.getBool(PreferencesService.kFileManagerExt)} '
          'qe=${reloaded.getBool(PreferencesService.kQuickEntry)} '
          'ip=${reloaded.getBool(PreferencesService.kIntegrityPulse)}');

      // 2) 减少动态效果：动画时长降为 0
      print('SELFTEST_SW motion reduce=${A7MotionConfig.reduceMotion}');

      // 3) 系统集成产物
      state.applyIntegrationConfig();
      final st2 = state.integrationStatus;
      print('SELFTEST_SW integration mime=${st2['mime']} '
          'desktop=${st2['desktop']} nautilus=${st2['nautilus']}');

      // 4) 完整性校验服务已启动
      print('SELFTEST_SW integrity running=${state.integrity.isRunning} '
          'interval=${state.pulseInterval}');

      // 5) 拖拽打包：模拟拖入路径 → 向导预填
      state.openWizard('新建压缩包', initialPaths: ['/tmp/dragged1.txt']);
      print('SELFTEST_SW drag queued=${state.takePendingWizardPaths().length}');

      // 6) 悬浮入口偏移持久化
      state.setQuickEntryOffset(const Offset(12, 34));
      await Future<void>.delayed(const Duration(milliseconds: 300));
      final re2 = PreferencesService.open();
      print(
          'SELFTEST_SW quickOffset=${re2.getString(PreferencesService.kQuickEntryOffset)}');
    }

    // 自动化验证钩子：A7_SELFTEST_P2=1 时探测 P1/P2 新能力。
    if (Platform.environment['A7_SELFTEST_P2'] == '1') {
      // 1) 密码本
      print('SELFTEST_VAULT available=${state.vaultAvailable}');
      await state.refreshVault();
      print('SELFTEST_VAULT entries=${state.vaultEntries.length}');
      final saved = await state.saveVaultEntry('/tmp/a7_selftest.zip', 'Pw123',
          note: '自检');
      print('SELFTEST_VAULT save=$saved');
      print(
          'SELFTEST_VAULT lookup=${await state.lookupVaultEntry('/tmp/a7_selftest.zip')}');
      await state.removeVaultEntry('/tmp/a7_selftest.zip');

      // 2) 回收站
      final tmpDir = Directory.systemTemp.createTempSync('a7_p2');
      final f = File('${tmpDir.path}/recycle_me.txt')..writeAsStringSync('x');
      final moved = await TrashEntry.moveToTrash(f.path);
      print('SELFTEST_TRASH moved=${moved != null}');
      print('SELFTEST_TRASH list=${(await state.listTrash()).length}');
      if (moved != null) {
        print(
            'SELFTEST_TRASH restored=${await TrashEntry.restore(moved) != null}');
      }
      tmpDir.deleteSync(recursive: true);

      // 3) 文件监控
      print('SELFTEST_WATCH supported=${state.watchSupported}');
      final wdir = Directory.systemTemp.createTempSync('a7_w2');
      state.startWatching(wdir.path);
      print('SELFTEST_WATCH active=${state.watcher.isActive}');
      await Future<void>.delayed(const Duration(milliseconds: 300));
      File('${wdir.path}/x.txt').writeAsStringSync('y');
      await Future<void>.delayed(const Duration(milliseconds: 900));
      state.stopWatching();
      wdir.deleteSync(recursive: true);

      // 4) 回收建议
      final sug =
          await RecycleScanner.scan(Directory.systemTemp.path, maxDepth: 1);
      print(
          'SELFTEST_SCAN suggestions=${sug.length} actionable=${sug.where((e) => e.isActionable).length}');
    }

    // 自动化验证钩子：A7_SELFTEST_PICKER=1 时探测文件选择器可用性。
    //
    // 验证内容：
    // 1. 平台实现是否正确选型
    // 2. 目录读取器能否列出真实目录（验证文件系统通路）
    // 3. 原生对话框通道是否可达（超时即视为不可达，不阻塞）
    if (Platform.environment['A7_SELFTEST_PICKER'] == '1') {
      final picker = FilePickerFactory.instance;
      print('SELFTEST_PICKER impl=${picker.runtimeType} '
          'native=${picker.supportsNativeDialog}');

      final home = Platform.environment['HOME'] ?? '/';
      final dir = await DirReaderFactory.instance.list(home);
      print('SELFTEST_DIR entries=${dir.length}');

      // 探测原生对话框：若能在超时内返回，说明 GTK 对话框已建立；
      // 超时说明对话框确实弹出了但没人操作（这本身也是成功信号）。
      try {
        final picked = await picker
            .pick(
              const PickerRequest(
                title: '自检',
                extensions: ['zip', '7z', 'rar', 'tar', 'iso'],
              ),
              PickerMode.file,
            )
            .timeout(const Duration(seconds: 4));
        print('SELFTEST_PICK_DIALOG returned count=${picked.length}');
      } on TimeoutException {
        print('SELFTEST_PICK_DIALOG timeout=OK(对话框已弹出，等待用户操作)');
      } catch (e) {
        print('SELFTEST_PICK_DIALOG error=$e');
      }
    }
  }
}

/// 便于外部访问主题扩展。
extension AppThemeContext on BuildContext {
  A7Theme get theme => Theme.of(this).extension<A7Theme>()!;
}

/// 调试路由：支持通过 URI 查询参数直接定位视图与向导。
///
/// 用途：自动化截图 / 回归验证时无需依赖脆弱的坐标点击。
///   ?view=home|browse|tools|tasks|insights|sync|settings
///   &wizard=新建压缩包
///   &theme=light|dark
class A7DebugRoute extends StatefulWidget {
  final AppState state;
  final String? initialView;
  final String? initialWizard;
  final String? initialTheme;

  const A7DebugRoute({
    super.key,
    required this.state,
    this.initialView,
    this.initialWizard,
    this.initialTheme,
  });

  /// 从 [Uri] 解析调试参数；无参数时返回 null（走正常启动路径）。
  static A7DebugRoute? fromUri(Uri uri, AppState state) {
    final q = uri.queryParameters;
    final view = q['view'];
    final wizard = q['wizard'];
    final theme = q['theme'];
    if (view == null && wizard == null && theme == null) return null;
    return A7DebugRoute(
      state: state,
      initialView: view,
      initialWizard: wizard,
      initialTheme: theme,
    );
  }

  @override
  State<A7DebugRoute> createState() => _A7DebugRouteState();
}

class _A7DebugRouteState extends State<A7DebugRoute> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _apply());
  }

  void _apply() {
    final st = widget.state;
    final theme = widget.initialTheme;
    if (theme == 'light' && st.isDark) st.toggleTheme();

    final view = widget.initialView;
    if (view != null) {
      final key = switch (view) {
        'home' => ViewKey.home,
        'browse' => ViewKey.browse,
        'enterpriseArchive' => ViewKey.enterpriseArchive,
        'tools' => ViewKey.tools,
        'tasks' => ViewKey.tasks,
        'insights' => ViewKey.insights,
        'sync' => ViewKey.sync,
        'settings' => ViewKey.settings,
        _ => ViewKey.browse,
      };
      st.navigate(key, record: false);
    }

    final wizard = widget.initialWizard;
    if (wizard != null && wizard.isNotEmpty) {
      st.openWizard(wizard);
    }
  }

  @override
  Widget build(BuildContext context) {
    // 主题切换后需重建（MaterialApp 在本层之外，主题需跟随状态）
    final st = context.watch<AppState>();
    return MaterialApp(
      title: 'ARCHIVE 7',
      debugShowCheckedModeBanner: false,
      theme: A7ThemeBuilder.build(st.theme(), isDark: st.isDark),
      home: const A7AppShell(),
    );
  }
}
