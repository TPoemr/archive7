import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:archive7/core/integration/windows_named_pipe_io.dart';
import 'package:ffi/ffi.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:win32/win32.dart';

void main() {
  test(
    'Windows named pipe frames payloads and rejects oversized messages',
    () async {
      final received = Completer<List<int>>();
      final rejected = Completer<String>();
      final messages = <List<int>>[];
      final pipeName = r'\\.\pipe\com.archive7.studio.cli.test.' '$pid';
      final server = WindowsNamedPipeServer(
        (bytes) {
          messages.add(bytes);
          if (!received.isCompleted) received.complete(bytes);
        },
        onError: (message) {
          if (!rejected.isCompleted) rejected.complete(message);
        },
        pipeName: pipeName,
      );
      await server.start();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      addTearDown(server.close);

      Future<int> connect() async {
        for (var attempt = 0; attempt < 100; attempt++) {
          final name = pipeName.toNativeUtf16();
          final handle = CreateFile(
            name,
            GENERIC_ACCESS_RIGHTS.GENERIC_WRITE,
            0,
            nullptr,
            FILE_CREATION_DISPOSITION.OPEN_EXISTING,
            0,
            0,
          );
          calloc.free(name);
          if (handle != INVALID_HANDLE_VALUE) return handle;
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        return INVALID_HANDLE_VALUE;
      }

      Future<void> writePayload(List<int> payload) async {
        for (var attempt = 0; attempt < 100; attempt++) {
          final handle = await connect();
          expect(handle, isNot(INVALID_HANDLE_VALUE));
          final buffer = calloc<Uint8>(payload.length);
          final written = calloc<Uint32>();
          try {
            buffer.asTypedList(payload.length).setAll(0, payload);
            final ok =
                WriteFile(handle, buffer, payload.length, written, nullptr);
            if (ok == 1) {
              expect(written.value, payload.length);
              return;
            }
          } finally {
            calloc.free(written);
            calloc.free(buffer);
            CloseHandle(handle);
          }
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        fail('WriteFile did not succeed after retries');
      }

      final payload = <int>[
        ...'--test'.codeUnits,
        0,
        ...'C:\\a.zip'.codeUnits,
        0
      ];
      await writePayload(payload);
      expect(
          await received.future.timeout(const Duration(seconds: 15)), payload);

      await writePayload(List<int>.filled(64 * 1024 + 1, 0x41));
      expect(
        await rejected.future.timeout(const Duration(seconds: 15)),
        contains('64 KiB'),
      );
      expect(messages, hasLength(1));
    },
    skip: !Platform.isWindows,
  );
}
