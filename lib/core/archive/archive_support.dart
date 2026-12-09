import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:math';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

final Random _random = Random.secure();

String newArchiveId(String prefix) {
  final bytes = List<int>.generate(12, (_) => _random.nextInt(256));
  return '$prefix-${bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join()}';
}

String canonicalJson(Object? value) {
  if (value is Map) {
    final keys = value.keys.map((key) => key.toString()).toList()..sort();
    return '{${keys.map((key) => '${jsonEncode(key)}:${canonicalJson(value[key])}').join(',')}}';
  }
  if (value is Iterable) {
    return '[${value.map(canonicalJson).join(',')}]';
  }
  return jsonEncode(value);
}

bool isSha256(String value) => RegExp(r'^[0-9a-f]{64}$').hasMatch(value);

String safeRelativePath(String value) {
  if (value.isEmpty ||
      value.contains('\u0000') ||
      value.contains('\\') ||
      p.posix.split(value).contains('..')) {
    throw const FormatException('Invalid relative path');
  }
  final normalized = p.posix.normalize(value);
  if (normalized == '.' ||
      normalized == '..' ||
      normalized.startsWith('../') ||
      normalized.startsWith('/') ||
      p.posix.isAbsolute(normalized) ||
      RegExp(r'^[A-Za-z]:').hasMatch(normalized)) {
    throw const FormatException('Path traversal is not allowed');
  }
  return normalized;
}

String pathWithin(Directory root, String relativePath) {
  final target = p.normalize(p.join(root.path, safeRelativePath(relativePath)));
  final normalizedRoot = p.normalize(root.absolute.path);
  if (!p.isWithin(normalizedRoot, target)) {
    throw const FormatException('Path escapes package root');
  }
  return target;
}

Future<void> syncFile(File file) async {
  if (!Platform.isLinux && !Platform.isAndroid) return;
  final lib = DynamicLibrary.process();
  final open = lib.lookupFunction<Int32 Function(Pointer<Utf8>, Int32),
      int Function(Pointer<Utf8>, int)>('open');
  final fsync =
      lib.lookupFunction<Int32 Function(Int32), int Function(int)>('fsync');
  final close =
      lib.lookupFunction<Int32 Function(Int32), int Function(int)>('close');
  final path = file.absolute.path.toNativeUtf8();
  final descriptor = open(path, 0);
  calloc.free(path);
  if (descriptor < 0) {
    throw FileSystemException('Unable to open file for fsync', file.path);
  }
  try {
    if (fsync(descriptor) != 0) {
      throw FileSystemException('fsync failed', file.path);
    }
  } finally {
    close(descriptor);
  }
}

Future<void> syncDirectory(Directory directory) async {
  if (!Platform.isLinux && !Platform.isAndroid) return;
  final lib = DynamicLibrary.process();
  final open = lib.lookupFunction<Int32 Function(Pointer<Utf8>, Int32),
      int Function(Pointer<Utf8>, int)>('open');
  final fsync =
      lib.lookupFunction<Int32 Function(Int32), int Function(int)>('fsync');
  final close =
      lib.lookupFunction<Int32 Function(Int32), int Function(int)>('close');
  final path = directory.absolute.path.toNativeUtf8();
  final descriptor = open(path, 0);
  calloc.free(path);
  if (descriptor < 0) return;
  try {
    fsync(descriptor);
  } finally {
    close(descriptor);
  }
}

Future<void> _replaceFile(File temporary, File target) async {
  if (!Platform.isWindows || !await target.exists()) {
    await temporary.rename(target.path);
    return;
  }
  final backup = File('${target.path}.${newArchiveId('bak')}');
  await _retryWindowsFileOperation(() => target.rename(backup.path));
  try {
    await _retryWindowsFileOperation(() => temporary.rename(target.path));
  } catch (_) {
    await _retryWindowsFileOperation(() => backup.rename(target.path));
    rethrow;
  }
  try {
    await _retryWindowsFileOperation(() => backup.delete());
  } catch (_) {
    // The replacement is already complete; a stale backup is harmless.
  }
}

Future<void> _retryWindowsFileOperation(Future<void> Function() action) async {
  const attempts = 8;
  for (var attempt = 0;; attempt++) {
    try {
      await action();
      return;
    } on FileSystemException {
      if (!Platform.isWindows || attempt == attempts - 1) rethrow;
      await Future<void>.delayed(Duration(milliseconds: 20 * (attempt + 1)));
    }
  }
}

Future<void> writeJsonAtomic(File file, Object? value) async {
  await file.parent.create(recursive: true);
  final temporary = File('${file.path}.${newArchiveId('tmp')}');
  final handle = await temporary.open(mode: FileMode.write);
  try {
    handle.writeStringSync(
        '${const JsonEncoder.withIndent('  ').convert(value)}\n');
    await handle.flush();
  } finally {
    await handle.close();
  }
  await syncFile(temporary);
  await _replaceFile(temporary, file);
  await syncDirectory(file.parent);
}

Future<Map<String, dynamic>> readJsonObject(File file) async {
  final decoded = jsonDecode(await file.readAsString());
  if (decoded is! Map<String, dynamic>) {
    throw const FormatException('Expected a JSON object');
  }
  return decoded;
}

Future<void> copyFileStream(
  File source,
  File target, {
  void Function(int done, int total)? onProgress,
}) async {
  await target.parent.create(recursive: true);
  final total = await source.length();
  final temporary = File('${target.path}.${newArchiveId('tmp')}');
  final input = source.openRead();
  final output = temporary.openWrite();
  var done = 0;
  try {
    await output.addStream(input.map((chunk) {
      done += chunk.length;
      onProgress?.call(done, total);
      return chunk;
    }));
    await output.flush();
  } finally {
    await output.close();
  }
  await syncFile(temporary);
  await _replaceFile(temporary, target);
  await syncDirectory(target.parent);
}

String mimeForPath(String path) {
  switch (p.extension(path).toLowerCase()) {
    case '.txt':
    case '.log':
    case '.csv':
      return 'text/plain';
    case '.json':
      return 'application/json';
    case '.xml':
      return 'application/xml';
    case '.pdf':
      return 'application/pdf';
    case '.jpg':
    case '.jpeg':
      return 'image/jpeg';
    case '.png':
      return 'image/png';
    case '.tif':
    case '.tiff':
      return 'image/tiff';
    case '.mp3':
      return 'audio/mpeg';
    case '.mp4':
      return 'video/mp4';
    case '.zip':
      return 'application/zip';
    default:
      return 'application/octet-stream';
  }
}
