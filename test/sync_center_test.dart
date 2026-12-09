import 'dart:convert';
import 'dart:io';

import 'package:archive7/core/files/file_thumbnail_service.dart';
import 'package:archive7/core/files/volume_service.dart';
import 'package:archive7/core/router.dart';
import 'package:archive7/core/state/app_state.dart';
import 'package:archive7/core/state/catalog.dart';
import 'package:archive7/core/state/models.dart';
import 'package:archive7/core/state/preferences_service.dart';
import 'package:archive7/core/sync/sync_backend.dart';
import 'package:archive7/core/sync/sync_center_state.dart';
import 'package:archive7/core/sync/sync_credential_store.dart';
import 'package:archive7/core/theme/app_theme.dart';
import 'package:archive7/core/theme/theme_extension.dart';
import 'package:archive7/ui/views/browse_view.dart';
import 'package:archive7/ui/views/location_picker_dialog.dart';
import 'package:archive7/ui/views/sync_center_view.dart';
import 'package:archive7/ui/widgets/file_table.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';

class _FakeSyncBackend implements SyncBackend {
  _FakeSyncBackend(this.config, this.credentials);

  final SyncCenterState config;
  final SecureSyncCredentialStore credentials;
  String? receivedSecret;
  bool disposed = false;

  @override
  SyncCapabilities get capabilities => SyncCapabilities(
        devicePairing: config.mode == SyncMode.peerToPeer,
        folderSync: true,
        backgroundSync: true,
        pauseFolder: true,
        cancelTransfer: true,
        remoteStorage: config.mode == SyncMode.seafile,
      );

  @override
  Future<SyncCenterState> connect({String? secret}) async {
    receivedSecret = secret;
    return config.copyWith(
      connection: SyncConnectionState.connected,
      localDeviceId: config.mode == SyncMode.peerToPeer ? 'TEST-DEVICE-ID' : '',
      capabilities: capabilities,
    );
  }

  @override
  Future<SyncCenterState> refresh() async => connect();

  @override
  Future<void> disconnect() async => disposed = true;

  @override
  Future<SyncCenterState> addDevice(String deviceId, {String? name}) async =>
      connect();

  @override
  Future<SyncCenterState> acceptPendingDevice(String deviceId) async =>
      connect();

  @override
  Future<SyncCenterState> addFolder(SyncFolderInput input) async => connect();

  @override
  Future<SyncCenterState> setFolderPaused(String folderId, bool paused) async =>
      connect();

  @override
  Future<void> cancelTransfer(String transferId) async {}

  @override
  Future<SyncCenterState> resolveConflict(
    SyncConflict conflict,
    ConflictResolutionPolicy policy,
  ) async =>
      connect();

  @override
  Future<List<SyncRepository>> listRepositories() async => const [
        SyncRepository(id: 'repo1', name: '文档', permission: 'rw'),
      ];
}

AppState _fakeState(PreferencesService prefs) => AppState(
      prefs: prefs,
      syncCredentials: SecureSyncCredentialStore(persistent: false),
      syncBackendFactory: (config, credentials) =>
          _FakeSyncBackend(config, credentials),
    );

Widget _wrap(AppState state, Widget child) {
  return ChangeNotifierProvider<AppState>.value(
    value: state,
    child: MaterialApp(
      theme: A7ThemeBuilder.build(A7Theme.dark, isDark: true),
      home: Scaffold(body: child),
    ),
  );
}

void main() {
  group('SyncCenterState', () {
    test('默认状态不包含伪造设备或运行数据', () {
      const state = SyncCenterState();
      expect(state.mode, SyncMode.unconfigured);
      expect(state.configured, isFalse);
      expect(state.connected, isFalse);
      expect(state.devices, isEmpty);
      expect(state.folders, isEmpty);
      expect(state.transfers, isEmpty);
      expect(state.conflicts, isEmpty);
      expect(state.lastSyncedAt, isNull);
    });

    test('JSON 往返保留配置，不包含密码字段', () {
      final state = SyncCenterState(
        mode: SyncMode.seafile,
        deviceName: '书房电脑',
        serverUrl: 'https://cloud.example.com',
        username: 'alice',
        lastSyncedAt: DateTime.utc(2026, 11, 24, 8),
      );
      final json = state.toJson();
      expect(json.keys, isNot(contains('password')));
      expect(json.toString(), isNot(contains('secret')));
      final restored = SyncCenterState.fromJson(json);
      expect(restored.mode, state.mode);
      expect(restored.deviceName, state.deviceName);
      expect(restored.serverUrl, state.serverUrl);
      expect(restored.username, state.username);
      expect(restored.lastSyncedAt, state.lastSyncedAt);
      expect(restored.devices, isEmpty);
    });

    test('非法枚举回退到未配置与未连接', () {
      final state = SyncCenterState.fromJson({
        'mode': 'unknown',
        'connection': 'unknown',
      });
      expect(state.mode, SyncMode.unconfigured);
      expect(state.connection, SyncConnectionState.disconnected);
    });

    test('传输进度限制在 0 到 1', () {
      const transfer = SyncTransfer(
        id: 't1',
        folderId: 'f1',
        fileName: 'large.bin',
        direction: SyncDirection.upload,
        totalBytes: 100,
        transferredBytes: 160,
      );
      expect(transfer.progress, 1);
    });
  });

  group('AppState 同步配置', () {
    test('P2P 配置持久化且重启后强制离线', () async {
      final prefs = PreferencesService.memory();
      final state = _fakeState(prefs);
      addTearDown(state.dispose);
      await state.configurePeerToPeer('  台式机  ');
      expect(state.syncCenter.mode, SyncMode.peerToPeer);
      expect(state.syncCenter.deviceName, '台式机');
      expect(state.syncCenter.connection, SyncConnectionState.disconnected);

      await prefs.setString(
        PreferencesService.kSyncCenter,
        jsonEncode({
          'mode': 'peerToPeer',
          'connection': 'connected',
          'deviceName': '台式机',
        }),
      );
      state.restoreFromPrefs();
      expect(state.syncCenter.mode, SyncMode.peerToPeer);
      expect(state.syncCenter.deviceName, '台式机');
      expect(state.syncCenter.connection, SyncConnectionState.disconnected);
      expect(state.syncCenter.connected, isFalse);
    });

    test('Seafile 只持久化地址和用户名，切换模式清空旧配置', () async {
      final prefs = PreferencesService.memory();
      final state = _fakeState(prefs);
      addTearDown(state.dispose);
      await state.configureSeafile('https://cloud.example.com///', ' alice ');
      expect(state.syncCenter.serverUrl, 'https://cloud.example.com');
      expect(state.syncCenter.username, 'alice');
      final saved = prefs.getString(PreferencesService.kSyncCenter);
      expect(saved, isNot(contains('password')));
      expect(saved, isNot(contains('secret')));

      await state.configurePeerToPeer('笔记本');
      expect(state.syncCenter.mode, SyncMode.peerToPeer);
      expect(state.syncCenter.serverUrl, isEmpty);
      expect(state.syncCenter.username, isEmpty);
      expect(state.syncCenter.lastSyncedAt, isNull);
      expect(state.syncCenter.devices, isEmpty);
    });

    test('空配置不覆盖已保存状态', () async {
      final state = AppState(prefs: PreferencesService.memory());
      addTearDown(state.dispose);
      await state.configurePeerToPeer('本机');
      await state.configurePeerToPeer('   ');
      await state.configureSeafile('', 'alice');
      expect(state.syncCenter.mode, SyncMode.peerToPeer);
      expect(state.syncCenter.deviceName, '本机');
    });

    test('损坏的偏好 JSON 回退到安全默认值', () async {
      final prefs = PreferencesService.memory();
      await prefs.setString(PreferencesService.kSyncCenter, '{broken');
      final state = _fakeState(prefs);
      addTearDown(state.dispose);
      state.restoreFromPrefs();
      expect(state.syncCenter.configured, isFalse);
      expect(state.syncCenter.connection, SyncConnectionState.disconnected);
    });
  });

  group('同步中心界面', () {
    testWidgets('未配置时展示两种模式且不展示虚假设备', (tester) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final state = AppState(prefs: PreferencesService.memory());
      addTearDown(state.dispose);
      await tester.pumpWidget(_wrap(state, const A7SyncCenterView()));
      await tester.pumpAndSettle();

      expect(find.text('无服务器 P2P'), findsOneWidget);
      expect(find.text('Seafile 服务器'), findsOneWidget);
      expect(find.text('配置 P2P'), findsOneWidget);
      expect(find.text('配置服务器'), findsOneWidget);
      expect(find.textContaining('真实后端状态'), findsOneWidget);
      expect(find.text('尚未发现设备'), findsNothing);
    });

    testWidgets('窄屏下两种模式纵向排列且无溢出', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final state = AppState(prefs: PreferencesService.memory());
      addTearDown(state.dispose);
      await tester.pumpWidget(_wrap(state, const A7SyncCenterView()));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('无服务器 P2P'), findsOneWidget);
      expect(find.text('Seafile 服务器'), findsOneWidget);
      final p2p = tester.getTopLeft(find.text('无服务器 P2P'));
      final seafile = tester.getTopLeft(find.text('Seafile 服务器'));
      expect(seafile.dy, greaterThan(p2p.dy));
    });

    testWidgets('P2P 配置流程保存名称并连接真实后端接口', (tester) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final prefs = PreferencesService.memory();
      final state = _fakeState(prefs);
      addTearDown(state.dispose);
      await tester.pumpWidget(_wrap(state, const A7SyncCenterView()));
      await tester.tap(find.text('配置 P2P'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextFormField), '客厅电脑');
      await tester.tap(find.text('保存并连接'));
      await tester.pumpAndSettle();

      expect(state.syncCenter.mode, SyncMode.peerToPeer);
      expect(state.syncCenter.deviceName, '客厅电脑');
      expect(state.syncCenter.connected, isTrue);
      expect(find.text('设备名称：客厅电脑'), findsOneWidget);
      expect(find.text('断开'), findsOneWidget);
      expect(find.text('总览'), findsOneWidget);
      expect(find.text('设备'), findsWidgets);
      expect(find.text('同步文件夹'), findsWidgets);
      await state.disconnectSync();
      await tester.pump(const Duration(seconds: 2));
    });

    testWidgets('Seafile 校验 URL，密码不进入偏好', (tester) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final prefs = PreferencesService.memory();
      late _FakeSyncBackend backend;
      final state = AppState(
        prefs: prefs,
        syncCredentials: SecureSyncCredentialStore(persistent: false),
        syncBackendFactory: (config, credentials) =>
            backend = _FakeSyncBackend(config, credentials),
      );
      addTearDown(state.dispose);
      await tester.pumpWidget(_wrap(state, const A7SyncCenterView()));
      await tester.tap(find.text('配置服务器'));
      await tester.pumpAndSettle();
      final fields = find.byType(TextFormField);
      await tester.enterText(fields.at(0), 'not-a-url');
      await tester.enterText(fields.at(1), 'alice');
      await tester.enterText(fields.at(2), 'temporary-secret');
      await tester.tap(find.text('保存并连接'));
      await tester.pumpAndSettle();
      expect(find.text('请输入完整的 HTTP 或 HTTPS 地址'), findsOneWidget);
      expect(state.syncCenter.configured, isFalse);

      await tester.enterText(fields.at(0), 'https://cloud.example.com');
      await tester.tap(find.text('保存并连接'));
      await tester.pumpAndSettle();
      expect(state.syncCenter.mode, SyncMode.seafile);
      expect(state.syncCenter.username, 'alice');
      expect(state.syncCenter.connection, SyncConnectionState.connected);
      expect(backend.receivedSecret, 'temporary-secret');
      expect(prefs.getString(PreferencesService.kSyncCenter),
          isNot(contains('temporary-secret')));
      await state.disconnectSync();
      await tester.pump(const Duration(seconds: 2));
    });

    testWidgets('Seafile 令牌失效后可重新输入密码连接', (tester) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final state = _fakeState(PreferencesService.memory());
      addTearDown(state.dispose);
      await state.configureSeafile('https://cloud.example.com', 'alice');
      await state.connectSync(secret: 'first-password');
      await state.disconnectSync();
      await tester.pumpWidget(_wrap(state, const A7SyncCenterView()));
      await tester.pumpAndSettle();
      await tester.tap(find.text('验证并连接'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'new-password');
      await tester.tap(find.text('连接'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(state.syncCenter.connected, isTrue);
      await state.disconnectSync();
      await tester.pump(const Duration(seconds: 2));
    });

    testWidgets('取消配置不改变当前模式', (tester) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final state = AppState(prefs: PreferencesService.memory());
      addTearDown(state.dispose);
      await tester.pumpWidget(_wrap(state, const A7SyncCenterView()));
      await tester.tap(find.text('配置 P2P'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(state.syncCenter.configured, isFalse);
    });
  });

  testWidgets('打开位置提供真实同步中心回调', (tester) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    var opened = false;
    await tester.pumpWidget(
      MaterialApp(
        theme: A7ThemeBuilder.build(A7Theme.dark, isDark: true),
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showDialog<void>(
                context: context,
                builder: (_) => LocationPickerDialog(
                  onOpen: (_) {},
                  onSync: () => opened = true,
                  volumeLoader: () async => [],
                ),
              ),
              child: const Text('打开位置'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开位置'));
    await tester.pumpAndSettle();
    expect(find.text('同步中心'), findsOneWidget);
    await tester.tap(find.text('同步中心'));
    await tester.pumpAndSettle();
    expect(opened, isTrue);
    expect(find.byType(LocationPickerDialog), findsNothing);
  });

  test('导航与命令目录包含同步中心', () {
    expect(ViewKey.values, contains(ViewKey.sync));
    expect(kNav.map((item) => item.key), contains(ViewKey.sync));
    expect(crumbFor(ViewKey.sync), contains('同步中心'));
    expect(
      A7Catalog.commands().any((command) => command.act == 'view:sync'),
      isTrue,
    );
  });

  test('全部同步文件递归展示真实内容并过滤内部标记', () async {
    final root = Directory.systemTemp.createTempSync('a7-sync-browse-');
    addTearDown(() => root.deleteSync(recursive: true));
    final syncDir = Directory('${root.path}/shared')..createSync();
    File('${syncDir.path}/根目录.txt').writeAsStringSync('root');
    final nested = Directory('${syncDir.path}/nested')..createSync();
    File('${nested.path}/子目录.txt').writeAsStringSync('nested');
    Directory('${syncDir.path}/.stfolder').createSync();
    File('${syncDir.path}/.stfolder/DO_NOT_DELOVE').writeAsStringSync('marker');
    File('${syncDir.path}/upload.part').writeAsStringSync('partial');

    final prefs = PreferencesService.memory();
    await prefs.setString(
      PreferencesService.kSyncCenter,
      jsonEncode({
        'mode': 'peerToPeer',
        'deviceName': '测试设备',
        'folders': [
          {
            'id': 'shared',
            'name': '共享目录',
            'localPath': syncDir.path,
            'remotePath': 'shared',
          },
        ],
      }),
    );
    final state = AppState(prefs: prefs);
    addTearDown(state.dispose);
    state.restoreFromPrefs();
    await state.scanAllSyncFiles();

    expect(state.viewingAllSyncFiles, isTrue);
    expect(state.scanError, isNull);
    expect(state.files.map((file) => file.fullName),
        containsAll(['根目录.txt', 'nested/子目录.txt']));
    expect(state.files.any((file) => file.fullPath.contains('.stfolder')),
        isFalse);
    expect(state.files.any((file) => file.fullPath.endsWith('.part')), isFalse);
    expect(state.canNavigateUp, isFalse);

    await state.scanRealDirectory(syncDir.path);
    expect(state.viewingAllSyncFiles, isFalse);
    expect(state.files.any((file) => file.name == '根目录'), isTrue);
  });

  testWidgets('文件浏览使用并列位置侧栏并适配窄屏', (tester) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final root = Directory.systemTemp.createTempSync('a7-sync-shortcut-');
    addTearDown(() => root.deleteSync(recursive: true));
    final mount = Directory('${root.path}/mounted')..createSync();
    File('${root.path}/sync.txt').writeAsStringSync('sync');
    File('${mount.path}/disk.txt').writeAsStringSync('disk');
    final prefs = PreferencesService.memory();
    await prefs.setString(
      PreferencesService.kSyncCenter,
      jsonEncode({
        'mode': 'peerToPeer',
        'deviceName': '测试设备',
        'folders': [
          {'id': 'f1', 'name': '我的同步目录', 'localPath': root.path},
        ],
      }),
    );
    final state = AppState(
      prefs: prefs,
      volumeLoader: () async => [
        VolumeInfo(
          device: '/dev/sdb1',
          mountPoint: mount.path,
          fsType: 'ext4',
          label: '数据盘',
          removable: true,
        ),
      ],
      archiveMountLoader: () => const [],
    );
    addTearDown(state.dispose);
    state.restoreFromPrefs();
    state.currentDir = root.path;
    await tester.pumpWidget(_wrap(state, const A7BrowseView()));
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      await state.refreshMountLocations();
      await state.scanRealDirectory(root.path);
    });
    await tester.pumpAndSettle();

    expect(find.text('主文件夹'), findsOneWidget);
    expect(find.text('本地磁盘'), findsOneWidget);
    expect(find.text('数据盘'), findsOneWidget);
    expect(find.text('我的同步目录'), findsOneWidget);
    expect(find.text('管理同步'), findsOneWidget);
    expect(find.text('网络位置'), findsNothing);
    expect(find.text('所有位置'), findsNothing);
    expect(find.text('目录占用'), findsNothing);
    expect(find.text('归档收益暂无可靠数据'), findsNothing);
    expect(find.text('未校验'), findsNothing);
    expect(find.text('位置'), findsNothing);
    expect(find.text('状态'), findsNothing);
    expect(find.text('大小'), findsOneWidget);
    expect(find.text('修改日期'), findsOneWidget);

    state.pushRecentFile('${root.path}/sync.txt');
    state.toggleFavorite('${root.path}/sync.txt');
    await tester.pump();
    await tester.tap(find.text('最近'));
    await tester.runAsync(() => state.scanFileSpace(FileSpaceScope.recent));
    await tester.pumpAndSettle();
    expect(state.fileSpaceScope, FileSpaceScope.recent);
    expect(state.files.single.fullName, 'sync.txt');

    await tester.tap(find.text('收藏'));
    await tester.runAsync(() => state.scanFileSpace(FileSpaceScope.favorites));
    await tester.pumpAndSettle();
    expect(state.fileSpaceScope, FileSpaceScope.favorites);
    expect(state.files.single.fullName, 'sync.txt');

    await tester.tap(find.text('数据盘'));
    await tester.runAsync(() => state.scanRealDirectory(mount.path));
    await tester.pumpAndSettle();
    expect(p.normalize(state.currentDir), p.normalize(mount.path));
    expect(state.files.any((file) => file.fullName == 'disk.txt'), isTrue);

    await tester.tap(find.text('我的同步目录'));
    await tester.runAsync(() => state.scanRealDirectory(root.path));
    await tester.pumpAndSettle();
    expect(state.currentDir, root.path);
    expect(state.files.any((file) => file.fullName == 'sync.txt'), isTrue);

    tester.view.physicalSize = const Size(720, 900);
    await tester.pumpAndSettle();
    expect(find.text('搜索文件，或输入 > 命令'), findsOneWidget);
    expect(find.text('数据盘'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('空间视图默认关闭并可切换', (tester) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final root = Directory.systemTemp.createTempSync('a7-spatial-');
    addTearDown(() => root.deleteSync(recursive: true));
    Directory('${root.path}/folder').createSync();
    File('${root.path}/a.7z').writeAsStringSync('archive');
    File('${root.path}/photo.jpg').writeAsBytesSync(base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII='));
    File('${root.path}/doc.pdf').writeAsStringSync('pdf');
    File('${root.path}/note.bin').writeAsStringSync('binary');
    final state = AppState(
      prefs: PreferencesService.memory(),
      volumeLoader: () async => const [],
      archiveMountLoader: () => const [],
    );
    addTearDown(state.dispose);
    state.restoreFromPrefs();
    final thumbnails = FileThumbnailService(
      cacheDirectory: root,
      toolResolver: (_) => null,
    );
    await tester.pumpWidget(_wrap(
      state,
      A7BrowseView(thumbnailService: thumbnails),
    ));
    await tester.pumpAndSettle();
    await tester.runAsync(() => state.scanRealDirectory(root.path));
    await tester.pumpAndSettle();

    expect(find.byType(A7FileTable), findsOneWidget);
    expect(find.text('文件夹 · 1'), findsNothing);
    await tester.tap(find.byTooltip('切换文件视图'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('空间视图（实验）'));
    await tester.pumpAndSettle();

    expect(find.byType(A7FileTable), findsNothing);
    expect(find.text('文件夹 · 1'), findsOneWidget);
    expect(find.text('媒体 · 1'), findsOneWidget);
    expect(find.text('文档 · 1'), findsOneWidget);
    expect(find.text('紧凑'), findsOneWidget);
    expect(find.text('舒展'), findsOneWidget);
    final spatialScrollable = find.descendant(
      of: find.byType(CustomScrollView),
      matching: find.byType(Scrollable),
    );
    await tester.scrollUntilVisible(
      find.text('归档 · 1'),
      180,
      scrollable: spatialScrollable,
    );
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('其他 · 1'),
      180,
      scrollable: spatialScrollable,
    );
    await tester.pumpAndSettle();

    await tester.drag(find.byType(CustomScrollView), const Offset(0, 500));
    await tester.pumpAndSettle();
    final photoCard = find
        .ancestor(
          of: find.text('photo.jpg').first,
          matching: find.byType(Tooltip),
        )
        .first;
    await tester.scrollUntilVisible(
      photoCard,
      180,
      scrollable: spatialScrollable,
    );
    final scrollable = tester.state<ScrollableState>(spatialScrollable);
    await scrollable.position.ensureVisible(
      tester.renderObject(photoCard),
      alignment: 0.5,
    );
    await tester.pumpAndSettle();
    await tester.tap(photoCard);
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();
    expect(state.selected, hasLength(1));
    expect(state.files[state.selected.single].fullName, 'photo.jpg');
    await tester.drag(find.byType(CustomScrollView), const Offset(0, 600));
    await tester.pumpAndSettle();
    expect(find.text('打开预览'), findsOneWidget);
    expect(find.text('在文件夹中显示'), findsOneWidget);
    expect(find.byTooltip('上一个'), findsOneWidget);
    expect(find.byTooltip('下一个'), findsOneWidget);

    await tester.tap(find.text('紧凑'));
    await tester.pumpAndSettle();
    expect(state.compactDensity, isTrue);
    await tester.tap(find.text('舒展'));
    await tester.pumpAndSettle();
    expect(state.compactDensity, isFalse);

    tester.view.physicalSize = const Size(720, 900);
    await tester.pumpAndSettle();
    expect(find.text('photo.jpg'), findsWidgets);
    expect(find.text('打开预览'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
