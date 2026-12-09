import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

class NativeAesGcm {
  NativeAesGcm._(this._library);

  static NativeAesGcm? create() {
    try {
      final library = DynamicLibrary.open('libcrypto.so.3');
      return NativeAesGcm._(library);
    } on Object {
      try {
        return NativeAesGcm._(DynamicLibrary.open('libcrypto.so'));
      } on Object {
        return null;
      }
    }
  }

  final DynamicLibrary _library;
  late final _ctxNew = _library.lookupFunction<Pointer<Void> Function(),
      Pointer<Void> Function()>('EVP_CIPHER_CTX_new');
  late final _ctxFree = _library.lookupFunction<Void Function(Pointer<Void>),
      void Function(Pointer<Void>)>('EVP_CIPHER_CTX_free');
  late final _aes256Gcm = _library.lookupFunction<Pointer<Void> Function(),
      Pointer<Void> Function()>('EVP_aes_256_gcm');
  late final _ctrl = _library.lookupFunction<
      Int32 Function(Pointer<Void>, Int32, Int32, Pointer<Void>),
      int Function(
          Pointer<Void>, int, int, Pointer<Void>)>('EVP_CIPHER_CTX_ctrl');
  late final _encryptInit = _library.lookupFunction<
      Int32 Function(Pointer<Void>, Pointer<Void>, Pointer<Void>,
          Pointer<Uint8>, Pointer<Uint8>),
      int Function(Pointer<Void>, Pointer<Void>, Pointer<Void>, Pointer<Uint8>,
          Pointer<Uint8>)>('EVP_EncryptInit_ex');
  late final _encryptUpdate = _library.lookupFunction<
      Int32 Function(
          Pointer<Void>, Pointer<Uint8>, Pointer<Int32>, Pointer<Uint8>, Int32),
      int Function(Pointer<Void>, Pointer<Uint8>, Pointer<Int32>,
          Pointer<Uint8>, int)>('EVP_EncryptUpdate');
  late final _encryptFinal = _library.lookupFunction<
      Int32 Function(Pointer<Void>, Pointer<Uint8>, Pointer<Int32>),
      int Function(Pointer<Void>, Pointer<Uint8>,
          Pointer<Int32>)>('EVP_EncryptFinal_ex');
  late final _decryptInit = _library.lookupFunction<
      Int32 Function(Pointer<Void>, Pointer<Void>, Pointer<Void>,
          Pointer<Uint8>, Pointer<Uint8>),
      int Function(Pointer<Void>, Pointer<Void>, Pointer<Void>, Pointer<Uint8>,
          Pointer<Uint8>)>('EVP_DecryptInit_ex');
  late final _decryptUpdate = _library.lookupFunction<
      Int32 Function(
          Pointer<Void>, Pointer<Uint8>, Pointer<Int32>, Pointer<Uint8>, Int32),
      int Function(Pointer<Void>, Pointer<Uint8>, Pointer<Int32>,
          Pointer<Uint8>, int)>('EVP_DecryptUpdate');
  late final _decryptFinal = _library.lookupFunction<
      Int32 Function(Pointer<Void>, Pointer<Uint8>, Pointer<Int32>),
      int Function(Pointer<Void>, Pointer<Uint8>,
          Pointer<Int32>)>('EVP_DecryptFinal_ex');

  static const _setIvLength = 0x9;
  static const _getTag = 0x10;
  static const _setTag = 0x11;

  Uint8List encrypt({
    required Uint8List plaintext,
    required Uint8List key,
    required Uint8List nonce,
    required List<int> aad,
  }) {
    _validate(key, nonce);
    final context = _ctxNew();
    if (context == nullptr) {
      throw StateError('OpenSSL context allocation failed');
    }
    final keyPtr = _copy(key);
    final noncePtr = _copy(nonce);
    final inputPtr = _copy(plaintext);
    final aadPtr = _copy(Uint8List.fromList(aad));
    final outputPtr = calloc<Uint8>(plaintext.length + 16);
    final tagPtr = calloc<Uint8>(16);
    try {
      _require(_encryptInit(context, _aes256Gcm(), nullptr, nullptr, nullptr));
      _require(_ctrl(context, _setIvLength, nonce.length, nullptr));
      _require(_encryptInit(context, nullptr, nullptr, keyPtr, noncePtr));
      _updateAad(_encryptUpdate, context, aadPtr, aad.length);
      final written = _update(
          _encryptUpdate, context, outputPtr, inputPtr, plaintext.length);
      final finalLength = calloc<Int32>();
      try {
        _require(_encryptFinal(context, outputPtr + written, finalLength));
        _require(_ctrl(context, _getTag, 16, tagPtr.cast<Void>()));
        final ciphertextLength = written + finalLength.value;
        final result = Uint8List(nonce.length + ciphertextLength + 16);
        result.setRange(0, nonce.length, nonce);
        result.setRange(nonce.length, nonce.length + ciphertextLength,
            outputPtr.asTypedList(ciphertextLength));
        result.setRange(
            result.length - 16, result.length, tagPtr.asTypedList(16));
        return result;
      } finally {
        calloc.free(finalLength);
      }
    } finally {
      _ctxFree(context);
      for (final pointer in [
        keyPtr,
        noncePtr,
        inputPtr,
        aadPtr,
        outputPtr,
        tagPtr
      ]) {
        calloc.free(pointer);
      }
    }
  }

  Uint8List decrypt({
    required Uint8List ciphertext,
    required Uint8List key,
    required List<int> aad,
  }) {
    if (ciphertext.length < 28) {
      throw const FormatException('Ciphertext is truncated');
    }
    final nonce = Uint8List.sublistView(ciphertext, 0, 12);
    final tag = Uint8List.sublistView(ciphertext, ciphertext.length - 16);
    final encrypted =
        Uint8List.sublistView(ciphertext, 12, ciphertext.length - 16);
    _validate(key, nonce);
    final context = _ctxNew();
    if (context == nullptr) {
      throw StateError('OpenSSL context allocation failed');
    }
    final keyPtr = _copy(key);
    final noncePtr = _copy(nonce);
    final inputPtr = _copy(encrypted);
    final aadPtr = _copy(Uint8List.fromList(aad));
    final tagPtr = _copy(tag);
    final outputPtr = calloc<Uint8>(encrypted.length + 16);
    try {
      _require(_decryptInit(context, _aes256Gcm(), nullptr, nullptr, nullptr));
      _require(_ctrl(context, _setIvLength, nonce.length, nullptr));
      _require(_decryptInit(context, nullptr, nullptr, keyPtr, noncePtr));
      _updateAad(_decryptUpdate, context, aadPtr, aad.length);
      final written = _update(
          _decryptUpdate, context, outputPtr, inputPtr, encrypted.length);
      _require(_ctrl(context, _setTag, 16, tagPtr.cast<Void>()));
      final finalLength = calloc<Int32>();
      try {
        if (_decryptFinal(context, outputPtr + written, finalLength) != 1) {
          throw const FormatException('Ciphertext authentication failed');
        }
        final plaintextLength = written + finalLength.value;
        final result = Uint8List(plaintextLength);
        result.setAll(0, outputPtr.asTypedList(plaintextLength));
        return result;
      } finally {
        calloc.free(finalLength);
      }
    } finally {
      _ctxFree(context);
      for (final pointer in [
        keyPtr,
        noncePtr,
        inputPtr,
        aadPtr,
        tagPtr,
        outputPtr
      ]) {
        calloc.free(pointer);
      }
    }
  }

  void _updateAad(
    int Function(
            Pointer<Void>, Pointer<Uint8>, Pointer<Int32>, Pointer<Uint8>, int)
        update,
    Pointer<Void> context,
    Pointer<Uint8> aad,
    int length,
  ) {
    final written = calloc<Int32>();
    try {
      _require(update(context, nullptr, written, aad, length));
    } finally {
      calloc.free(written);
    }
  }

  int _update(
    int Function(
            Pointer<Void>, Pointer<Uint8>, Pointer<Int32>, Pointer<Uint8>, int)
        update,
    Pointer<Void> context,
    Pointer<Uint8> output,
    Pointer<Uint8> input,
    int length,
  ) {
    final written = calloc<Int32>();
    try {
      _require(update(context, output, written, input, length));
      return written.value;
    } finally {
      calloc.free(written);
    }
  }

  Pointer<Uint8> _copy(Uint8List value) {
    final pointer = calloc<Uint8>(value.isEmpty ? 1 : value.length);
    if (value.isNotEmpty) pointer.asTypedList(value.length).setAll(0, value);
    return pointer;
  }

  static void _validate(Uint8List key, Uint8List nonce) {
    if (key.length != 32 || nonce.length != 12) {
      throw const FormatException('Invalid AES-256-GCM key or nonce length');
    }
  }

  static void _require(int result) {
    if (result != 1) throw StateError('OpenSSL AES-GCM operation failed');
  }
}
