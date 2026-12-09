import 'dart:io';

import 'package:archive7/core/localservice/local_service_manager.dart';
import 'package:archive7/core/localservice/webdav_server.dart';
import 'package:archive7/core/remote/models.dart';
import 'package:archive7/core/state/app_paths.dart';
import 'package:archive7/core/state/preferences_service.dart';
import 'package:archive7/core/remote/webdav_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path/path.dart' as p;

/// 嵌入式 WebDAV 服务 + 应用内 WebDAV 客户端的真实 HTTP 往返测试。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  test(
      '本地 WebDAV：建目录/上传/列表/下载/删除',
      () => _withRealHttp(() async {
            final tmp = await Directory.systemTemp.createTemp('a7_webdav_');
            final root = p.join(tmp.path, 'dav');
            // WebDavStorage.createDirectory('') 是空操作；先建好客户端的 remoteDir。
            Directory('$root/archive7').createSync(recursive: true);
            final server = LocalWebDavServer(
              root: root,
              user: 'admin',
              password: 'test-password-for-webdav-roundtrip',
              host: '127.0.0.1',
              port: 0,
              urlPrefix: '/a7dav',
              allowRecursiveDelete: true, // 本测试需要删除非空目录
            );
            final bound = await server.start();
            final port = bound.port;
            final config = RemoteServerConfig(
              id: 'local-dav',
              name: '本地 WebDAV',
              kind: RemoteKind.webdav,
              baseUrl: 'http://127.0.0.1:$port/a7dav',
              username: 'admin',
              remoteDir: '/archive7',
            );
            final storage = WebDavStorage(config);
            storage.setCredential('test-password-for-webdav-roundtrip');

            try {
              final mkdir = await storage.createDirectory('');
              expect(mkdir.ok, isTrue, reason: mkdir.error ?? '');

              final conn = await storage.testConnection();
              expect(conn.ok, isTrue, reason: conn.error ?? '');

              final payload = List<int>.generate(1024, (i) => i % 251);
              final src = File('${tmp.path}/src.bin')
                ..writeAsBytesSync(payload);
              final up = await storage.upload(src.path, '/src.bin');
              expect(up.ok, isTrue, reason: up.error ?? '');

              final listed = await storage.list('/');
              expect(listed.ok, isTrue, reason: listed.error ?? '');
              expect(listed.data.map((e) => e.name), contains('src.bin'));

              final dst = File('${tmp.path}/dst.bin');
              final down = await storage.download('/src.bin', dst.path);
              expect(down.ok, isTrue, reason: down.error ?? '');
              expect(dst.readAsBytesSync(), payload);

              final removed = await storage.delete('/src.bin');
              expect(removed.ok, isTrue, reason: removed.error ?? '');
              final after = await storage.list('/');
              expect(after.data.map((e) => e.name), isNot(contains('src.bin')));
              expect(server.recentLog.any((l) => l.contains('PUT')), isTrue);
            } finally {
              storage.close();
              await server.stop();
              await _deleteDirectory(tmp);
            }
          }));

  test('本地服务管理器：启动、状态、停止', () async {
    final tmp = await Directory.systemTemp.createTemp('a7_localmgr_');
    final previousOverride = AppPaths.overrideDataDir;
    AppPaths.overrideDataDir = tmp.path;
    addTearDown(() => AppPaths.overrideDataDir = previousOverride);
    final prefs = PreferencesService.memory();
    await prefs.setString(PreferencesService.kLocalWebDavPort, '18085');
    await prefs.setString(
      PreferencesService.kLocalWebDavRoot,
      '${tmp.path}/dav',
    );
    final manager = LocalServiceManager(prefs: prefs);
    try {
      final started = await manager.startWebDav();
      expect(started.status, '运行中', reason: started.detail);
      expect(manager.isWebDavRunning, isTrue);
      final statuses = await manager.status();
      expect(statuses.length, 4);
      expect(statuses.first.status, '运行中');
      expect(statuses.first.endpoint, contains('18085'));
    } finally {
      await manager.stopWebDav();
      expect(manager.isWebDavRunning, isFalse);
      await _deleteDirectory(tmp);
    }
  });
}

Future<T> _withRealHttp<T>(Future<T> Function() body) =>
    HttpOverrides.runWithHttpOverrides(body, _RealHttpOverrides());

class _RealHttpOverrides extends HttpOverrides {}

Future<void> _deleteDirectory(Directory directory) async {
  for (var attempt = 0;; attempt++) {
    try {
      if (await directory.exists()) await directory.delete(recursive: true);
      return;
    } on FileSystemException catch (error) {
      if (!Platform.isWindows ||
          error.osError?.errorCode != 32 ||
          attempt >= 39) {
        rethrow;
      }
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
  }
}
