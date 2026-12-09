import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'archive_models.dart';
import 'archive_support.dart';

class ArchiveObjectStore {
  ArchiveObjectStore(this.root);

  final Directory root;
  Future<void> _pending = Future<void>.value();

  Directory get objectsDirectory => Directory(p.join(root.path, 'objects'));

  File fileFor(Bitstream bitstream) {
    _validateBitstream(bitstream);
    return File(pathWithin(root, bitstream.objectKey));
  }

  Future<void> migrateLayout(Bitstream bitstream) async {
    final destination = fileFor(bitstream);
    if (await destination.exists()) {
      if (!await verify(bitstream)) {
        throw FileSystemException(
            'Canonical CAS object is corrupted', destination.path);
      }
      return;
    }
    final legacy = File(pathWithin(objectsDirectory, bitstream.objectKey));
    if (await FileSystemEntity.type(legacy.path, followLinks: false) !=
        FileSystemEntityType.file) {
      return;
    }
    if (await legacy.length() != bitstream.size || await _hash(legacy) != bitstream.sha256) {
      throw FileSystemException(
          'Legacy CAS object failed verification', legacy.path);
    }
    await destination.parent.create(recursive: true);
    await legacy.rename(destination.path);
    await syncDirectory(destination.parent);
  }

  Future<Bitstream> put(
    File file, {
    void Function(int done, int total)? onProgress,
  }) {
    final previous = _pending;
    final completer = Completer<Bitstream>();
    _pending = completer.future.then<void>((_) {}, onError: (Object _) {});
    unawaited(previous.then<void>((_) async {
      try {
        completer.complete(await _put(file, onProgress));
      } catch (error, stackTrace) {
        completer.completeError(error, stackTrace);
      }
    }));
    return completer.future;
  }

  Future<Bitstream> _put(
    File file,
    void Function(int done, int total)? onProgress,
  ) async {
    final type = await FileSystemEntity.type(file.path, followLinks: false);
    if (type != FileSystemEntityType.file) {
      throw FileSystemException('CAS input must be a regular file', file.path);
    }
    await objectsDirectory.create(recursive: true);
    final temporary =
        File(p.join(objectsDirectory.path, '.${newArchiveId('upload')}'));
    final total = await file.length();
    final output = temporary.openWrite();
    var done = 0;
    try {
      await output.addStream(file.openRead().map((chunk) {
        done += chunk.length;
        onProgress?.call(done, total);
        return chunk;
      }));
      await output.flush();
    } finally {
      await output.close();
    }
    if (done != total) {
      throw FileSystemException('File changed while reading', file.path);
    }
    await syncFile(temporary);
    final value = (await sha256.bind(temporary.openRead()).single).toString();
    final bitstream = Bitstream(
      id: 'bitstream-$value',
      sha256: value,
      size: total,
      objectKey:
          'objects/${value.substring(0, 2)}/${value.substring(2, 4)}/$value',
    );
    final destination = fileFor(bitstream);
    await destination.parent.create(recursive: true);
    if (await destination.exists()) {
      if (!await verify(bitstream)) {
        throw FileSystemException(
            'Refusing to replace corrupted CAS object', destination.path);
      }
      await temporary.delete();
    } else {
      await temporary.rename(destination.path);
      await syncDirectory(destination.parent);
    }
    return bitstream;
  }

  Future<File> materialize(Bitstream bitstream, Directory target) async {
    if (!await verify(bitstream)) {
      throw FileSystemException(
          'CAS object failed verification', bitstream.objectKey);
    }
    await target.create(recursive: true);
    final output = File(p.join(target.path, bitstream.sha256));
    if (await output.exists()) {
      final type = await FileSystemEntity.type(output.path, followLinks: false);
      if (type != FileSystemEntityType.file ||
          await output.length() != bitstream.size ||
          (await _hash(output)) != bitstream.sha256) {
        throw FileSystemException(
            'Refusing to replace different content', output.path);
      }
      return output;
    }
    await copyFileStream(fileFor(bitstream), output);
    return output;
  }

  Future<bool> verify(Bitstream bitstream) async {
    try {
      final file = fileFor(bitstream);
      if (await FileSystemEntity.type(file.path, followLinks: false) !=
          FileSystemEntityType.file) {
        return false;
      }
      if (await file.length() != bitstream.size) return false;
      return await _hash(file) == bitstream.sha256;
    } on FileSystemException {
      return false;
    } on FormatException {
      return false;
    }
  }

  Future<String> _hash(File file) async =>
      (await sha256.bind(file.openRead()).single).toString();

  void _validateBitstream(Bitstream bitstream) {
    if (!isSha256(bitstream.sha256) || bitstream.size < 0) {
      throw const FormatException('Invalid bitstream');
    }
    final expected =
        'objects/${bitstream.sha256.substring(0, 2)}/${bitstream.sha256.substring(2, 4)}/${bitstream.sha256}';
    if (bitstream.objectKey != expected) {
      throw const FormatException('Invalid CAS object key');
    }
  }
}
