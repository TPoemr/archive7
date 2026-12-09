import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:win32/win32.dart';

class WindowsNamedPipeServer {
  WindowsNamedPipeServer(
    this.onMessage, {
    this.onError,
    this.pipeName = _pipeName,
  });

  final void Function(List<int>) onMessage;
  final void Function(String message)? onError;
  final String pipeName;
  Isolate? _isolate;
  ReceivePort? _receivePort;

  Future<void> start() async {
    if (_isolate != null) return;
    final port = ReceivePort();
    _receivePort = port;
    port.listen((message) {
      if (message is List<int>) onMessage(message);
      if (message is String) onError?.call(message);
    });
    _isolate = await Isolate.spawn(
      _serve,
      [port.sendPort, pipeName],
      errorsAreFatal: false,
    );
  }

  Future<void> close() async {
    _isolate?.kill(priority: Isolate.immediate);
    _isolate = null;
    _receivePort?.close();
    _receivePort = null;
  }
}

const _pipeName = r'\\.\pipe\com.archive7.studio.cli';
const _errorPipeConnected = 535;

void _serve(List<dynamic> arguments) {
  final output = arguments[0] as SendPort;
  final pipeName = arguments[1] as String;
  while (true) {
    final name = pipeName.toNativeUtf16();
    final handle = CreateNamedPipe(
      name,
      FILE_FLAGS_AND_ATTRIBUTES.PIPE_ACCESS_DUPLEX,
      NAMED_PIPE_MODE.PIPE_WAIT | NAMED_PIPE_MODE.PIPE_TYPE_BYTE,
      1,
      64 * 1024,
      64 * 1024,
      0,
      nullptr,
    );
    calloc.free(name);
    if (handle == INVALID_HANDLE_VALUE) {
      sleep(const Duration(milliseconds: 100));
      continue;
    }
    final connected = ConnectNamedPipe(handle, nullptr);
    if (connected == 0 && GetLastError() != _errorPipeConnected) {
      CloseHandle(handle);
      sleep(const Duration(milliseconds: 50));
      continue;
    }
    final bytes = <int>[];
    var rejected = false;
    final buffer = calloc<Uint8>(64 * 1024);
    final read = calloc<Uint32>();
    try {
      while (true) {
        read.value = 0;
        if (ReadFile(handle, buffer, 64 * 1024, read, nullptr) == 0) break;
        final count = read.value;
        if (count == 0) break;
        if (bytes.length + count > 64 * 1024) {
          rejected = true;
          output.send('命令行消息超过 64 KiB，已拒绝处理');
          break;
        }
        bytes.addAll(buffer.asTypedList(count));
      }
      if (!rejected && bytes.isNotEmpty) output.send(bytes);
    } finally {
      calloc.free(read);
      calloc.free(buffer);
      CloseHandle(handle);
    }
  }
}
