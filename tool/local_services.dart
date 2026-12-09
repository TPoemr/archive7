// 本地服务命令行管理器（纯 Dart，不依赖 Flutter UI）。
//
// 用法：
//   dart run tool/local_services.dart start   # 后台启动嵌入式 WebDAV
//   dart run tool/local_services.dart stop    # 停止
//   dart run tool/local_services.dart status  # HTTP 健康检查
//   dart run tool/local_services.dart _serve  # 内部命令：前台服务进程
import 'dart:convert';
import 'dart:io';

import 'package:archive7/core/localservice/webdav_credential.dart';
import 'package:archive7/core/localservice/webdav_server.dart';
import 'package:archive7/core/state/app_paths.dart';

Future<void> main(List<String> args) async {
  final cmd = args.isEmpty ? 'status' : args.first;
  final pidFile = File('${AppPaths.ensureDataDir()}/local-services/webdav.pid');
  switch (cmd) {
    case 'start':
      await pidFile.parent.create(recursive: true);
      if (pidFile.existsSync()) {
        final old = int.tryParse(pidFile.readAsStringSync().trim());
        if (old != null) {
          try {
            Process.killPid(old);
          } catch (_) {}
        }
      }
      final self = Platform.resolvedExecutable;
      final process = await Process.start(
        self,
        [
          '${Directory.current.path}/tool/local_services.dart',
          '_serve',
        ],
        mode: ProcessStartMode.detached,
        environment: {
          ...Platform.environment,
          'A7_WEBDAV_ROOT':
              Platform.environment['A7_WEBDAV_ROOT'] ?? '${AppPaths.ensureDataDir()}/local-dav',
          'A7_WEBDAV_PORT': Platform.environment['A7_WEBDAV_PORT'] ?? '8084',
        },
      );
      pidFile.writeAsStringSync('${process.pid}');
      stdout.writeln('WebDAV 已启动 pid=${process.pid}');
      break;
    case 'stop':
      if (!pidFile.existsSync()) {
        stdout.writeln('WebDAV 未运行');
        return;
      }
      final pid = int.tryParse(pidFile.readAsStringSync().trim());
      if (pid != null) {
        try {
          Process.killPid(pid);
        } catch (e) {
          stdout.writeln('停止失败：$e');
          return;
        }
      }
      pidFile.deleteSync();
      stdout.writeln('WebDAV 已停止');
      break;
    case 'status':
      final port = int.tryParse(Platform.environment['A7_WEBDAV_PORT'] ?? '8084') ?? 8084;
      final uri = Uri.parse('http://127.0.0.1:$port/a7dav/archive7/');
      final client = HttpClient();
      try {
        final req = await client.openUrl('PROPFIND', uri);
        req.headers.set('Depth', '0');
        req.headers.set(
          HttpHeaders.authorizationHeader,
          'Basic ${base64.encode(utf8.encode('admin:password'))}',
        );
        final resp = await req.close();
        await resp.drain<void>();
        stdout.writeln('WebDAV ${resp.statusCode == 207 ? '运行中' : '异常'} HTTP ${resp.statusCode}');
      } catch (e) {
        stdout.writeln('WebDAV 未启动：$e');
      } finally {
        client.close();
      }
      break;
    case '_serve':
      final root = Platform.environment['A7_WEBDAV_ROOT'] ??
          '${AppPaths.ensureDataDir()}/local-dav';
      final port = int.tryParse(Platform.environment['A7_WEBDAV_PORT'] ?? '8084') ?? 8084;
      Directory('$root/archive7').createSync(recursive: true);
      final credential = await WebDavCredentialService().ensureCredential();
      final server = LocalWebDavServer(
        root: root,
        port: port,
        user: credential.user,
        password: credential.password,
      );
      final bound = await server.start();
      stdout.writeln('A7_WEBDAV_READY ${bound.port}');
      // 保持 detached 进程存活。
      await Future<void>.delayed(const Duration(days: 365));
      break;
    default:
      stderr.writeln('用法：local_services.dart [start|stop|status]');
      exitCode = 2;
  }
}
