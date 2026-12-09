import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../state/app_state.dart';
import 'cli_action.dart';
import 'windows_named_pipe_stub.dart'
    if (dart.library.io) 'windows_named_pipe_io.dart';

/// 把二次桌面启动的路径参数转发给已运行的 Flutter 实例。
class CliIpcServer {
  const CliIpcServer._();

  static ServerSocket? _server;
  static WindowsNamedPipeServer? _windowsServer;
  static Future<void> _queue = Future<void>.value();
  static String? socketPathOverride;

  static String? get socketPath {
    final override = socketPathOverride;
    if (override != null && override.isNotEmpty) return override;
    if (!Platform.isLinux) return null;
    final runtime = Platform.environment['XDG_RUNTIME_DIR'];
    if (runtime == null || runtime.isEmpty) return null;
    return '$runtime/com.archive7.studio-cli.sock';
  }

  static Future<void> start(AppState state) async {
    if (_server != null || _windowsServer != null) return;
    if (Platform.isWindows) {
      final server = WindowsNamedPipeServer(
        (bytes) => _dispatch(state, bytes),
        onError: state.showToast,
      );
      await server.start();
      _windowsServer = server;
      return;
    }
    final path = socketPath;
    if (path == null) return;
    try {
      final stale = File(path);
      if (await stale.exists()) {
        try {
          final probe = await Socket.connect(
            InternetAddress(path, type: InternetAddressType.unix),
            0,
          ).timeout(const Duration(milliseconds: 250));
          await probe.close();
          return;
        } catch (_) {
          await stale.delete();
        }
      }
      final server = await ServerSocket.bind(
        InternetAddress(path, type: InternetAddressType.unix),
        0,
      );
      _server = server;
      server.listen((socket) {
        final bytes = <int>[];
        socket.listen(
          bytes.addAll,
          onDone: () {
            _dispatch(state, bytes);
            socket.destroy();
          },
          onError: (_) => socket.destroy(),
        );
      });
    } catch (_) {
      // D-Bus / 文件系统限制下仍保留单次启动的 CLI 行为。
    }
  }

  static void _dispatch(AppState state, List<int> bytes) {
    final raw = utf8.decode(bytes, allowMalformed: true);
    final args = raw.split('\u0000').where((arg) => arg.isNotEmpty).toList();
    if (args.isEmpty) return;
    _queue = _queue.then((_) async {
      await CliRunner.run(state, CliAction.parse(args));
    });
  }

  static Future<void> close() async {
    await _windowsServer?.close();
    _windowsServer = null;
    await _server?.close();
    _server = null;
    final path = socketPath;
    if (path != null) {
      try {
        final file = File(path);
        if (await file.exists()) await file.delete();
      } catch (_) {}
    }
  }
}
