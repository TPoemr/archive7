import 'dart:ffi';

import 'package:ffi/ffi.dart';

class NativeSha256 {
  NativeSha256._(this._library);

  static NativeSha256? create() {
    try {
      final library = DynamicLibrary.open('libcrypto.so.3');
      final value = NativeSha256._(library).._bind();
      value._context = calloc<Uint8>(256);
      value._init(value._context);
      return value;
    } on Object {
      try {
        final library = DynamicLibrary.open('libcrypto.so');
        final value = NativeSha256._(library).._bind();
        value._context = calloc<Uint8>(256);
        value._init(value._context);
        return value;
      } on Object {
        return null;
      }
    }
  }

  final DynamicLibrary _library;
  late final Pointer<Uint8> _context;
  late final int Function(Pointer<Uint8>) _init;
  late final int Function(Pointer<Uint8>, Pointer<Uint8>, int) _update;
  late final int Function(Pointer<Uint8>, Pointer<Uint8>) _final;
  bool _finished = false;

  void _bind() {
    _init = _library.lookupFunction<Int32 Function(Pointer<Uint8>),
        int Function(Pointer<Uint8>)>('SHA256_Init');
    _update = _library.lookupFunction<
        Int32 Function(Pointer<Uint8>, Pointer<Uint8>, IntPtr),
        int Function(Pointer<Uint8>, Pointer<Uint8>, int)>('SHA256_Update');
    _final = _library.lookupFunction<
        Int32 Function(Pointer<Uint8>, Pointer<Uint8>),
        int Function(Pointer<Uint8>, Pointer<Uint8>)>('SHA256_Final');
  }

  void update(List<int> bytes) {
    if (_finished) throw StateError('SHA-256 context is already finalized');
    if (bytes.isEmpty) return;
    final pointer = calloc<Uint8>(bytes.length);
    try {
      pointer.asTypedList(bytes.length).setAll(0, bytes);
      if (_update(_context, pointer, bytes.length) != 1) {
        throw StateError('OpenSSL SHA-256 update failed');
      }
    } finally {
      calloc.free(pointer);
    }
  }

  String finish() {
    if (_finished) throw StateError('SHA-256 context is already finalized');
    _finished = true;
    final output = calloc<Uint8>(32);
    try {
      if (_final(output, _context) != 1) {
        throw StateError('OpenSSL SHA-256 finalization failed');
      }
      return output
          .asTypedList(32)
          .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
          .join();
    } finally {
      calloc.free(output);
      calloc.free(_context);
    }
  }
}
