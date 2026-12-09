import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

class DirectoryHashOptions {
  const DirectoryHashOptions({
    this.includePermissions = false,
    this.includeModified = false,
  });

  final bool includePermissions;
  final bool includeModified;
}

class DirectoryHashResult {
  const DirectoryHashResult({
    required this.hashes,
    required this.files,
    required this.folders,
    required this.symlinks,
    required this.bytes,
  });

  final Map<String, String> hashes;
  final int files;
  final int folders;
  final int symlinks;
  final int bytes;
}

/// 对目录树做稳定哈希。
///
/// 规范：
/// - 使用 POSIX 相对路径；
/// - 每个目录内按 UTF-8 字节序排序；
/// - 记录 D/F/L 类型，避免空目录被忽略；
/// - 文件记录长度和完整内容；
/// - 符号链接记录目标，不跟随链接；
/// - 可选加入 mode 和 mtime 秒数。
class DirectoryHashService {
  const DirectoryHashService._();

  static Future<DirectoryHashResult> hashDirectory(
    String directoryPath, {
    DirectoryHashOptions options = const DirectoryHashOptions(),
  }) async {
    final root = Directory(directoryPath);
    if (!await root.exists()) {
      throw FileSystemException('目录不存在', directoryPath);
    }
    final writer = _MultiHashWriter();
    var files = 0;
    var folders = 0;
    var symlinks = 0;
    var bytes = 0;

    Future<void> walk(Directory directory, String relativePrefix) async {
      final entities = await directory.list(followLinks: false).toList();
      entities.sort((a, b) {
        final an = p.basename(a.path);
        final bn = p.basename(b.path);
        return _compareBytes(utf8.encode(an), utf8.encode(bn));
      });
      for (final entity in entities) {
        final name = p.basename(entity.path);
        final relative =
            relativePrefix.isEmpty ? name : '$relativePrefix/$name';
        final stat = await entity.stat();
        if (entity is Directory) {
          folders++;
          writer
            ..add([0x44])
            ..addField(utf8.encode(relative));
          if (options.includePermissions) {
            writer.addUint32(stat.mode & 0x0FFF);
          }
          if (options.includeModified) {
            writer.addUint64(stat.modified.millisecondsSinceEpoch ~/ 1000);
          }
          await walk(entity, relative);
          continue;
        }
        if (entity is Link) {
          symlinks++;
          writer
            ..add([0x4C])
            ..addField(utf8.encode(relative))
            ..addField(utf8.encode(await entity.target()));
          if (options.includePermissions) {
            writer.addUint32(stat.mode & 0x0FFF);
          }
          if (options.includeModified) {
            writer.addUint64(stat.modified.millisecondsSinceEpoch ~/ 1000);
          }
          continue;
        }
        if (entity is! File) continue;
        files++;
        writer
          ..add([0x46])
          ..addField(utf8.encode(relative))
          ..addUint64(stat.size);
        if (options.includePermissions) {
          writer.addUint32(stat.mode & 0x0FFF);
        }
        if (options.includeModified) {
          writer.addUint64(stat.modified.millisecondsSinceEpoch ~/ 1000);
        }
        var actual = 0;
        await for (final chunk in entity.openRead()) {
          actual += chunk.length;
          writer.add(chunk);
        }
        if (actual != stat.size) {
          throw FileSystemException(
            '文件在哈希过程中发生变化，结果无效',
            entity.path,
          );
        }
        bytes += actual;
      }
    }

    await walk(root, '');
    return DirectoryHashResult(
      hashes: writer.finish(),
      files: files,
      folders: folders,
      symlinks: symlinks,
      bytes: bytes,
    );
  }

  static int _compareBytes(List<int> a, List<int> b) {
    final length = a.length < b.length ? a.length : b.length;
    for (var i = 0; i < length; i++) {
      final diff = a[i] - b[i];
      if (diff != 0) return diff;
    }
    return a.length.compareTo(b.length);
  }
}

class _MultiHashWriter {
  _MultiHashWriter()
      : _md5 = _DigestCollector(),
        _sha1 = _DigestCollector(),
        _sha256 = _DigestCollector() {
    _md5Sink = md5.startChunkedConversion(_md5);
    _sha1Sink = sha1.startChunkedConversion(_sha1);
    _sha256Sink = sha256.startChunkedConversion(_sha256);
  }

  final _DigestCollector _md5;
  final _DigestCollector _sha1;
  final _DigestCollector _sha256;
  late final ByteConversionSink _md5Sink;
  late final ByteConversionSink _sha1Sink;
  late final ByteConversionSink _sha256Sink;
  var _crc = 0xFFFFFFFF;
  bool _finished = false;

  static final Uint32List _crcTable = _makeCrcTable();

  void add(List<int> bytes) {
    if (_finished) throw StateError('哈希已经结束');
    _md5Sink.add(bytes);
    _sha1Sink.add(bytes);
    _sha256Sink.add(bytes);
    for (final byte in bytes) {
      _crc = _crcTable[(_crc ^ byte) & 0xFF] ^ (_crc >> 8);
    }
  }

  void addField(List<int> bytes) {
    addUint64(bytes.length);
    add(bytes);
  }

  void addUint32(int value) {
    final data = ByteData(4)..setUint32(0, value, Endian.little);
    add(data.buffer.asUint8List());
  }

  void addUint64(int value) {
    final data = ByteData(8)..setUint64(0, value, Endian.little);
    add(data.buffer.asUint8List());
  }

  Map<String, String> finish() {
    if (_finished) throw StateError('哈希已经结束');
    _finished = true;
    _md5Sink.close();
    _sha1Sink.close();
    _sha256Sink.close();
    final crc = (_crc ^ 0xFFFFFFFF) & 0xFFFFFFFF;
    return {
      'CRC32': crc.toRadixString(16).padLeft(8, '0').toUpperCase(),
      'MD5': _md5.value.toString(),
      'SHA-1': _sha1.value.toString(),
      'SHA-256': _sha256.value.toString(),
    };
  }

  static Uint32List _makeCrcTable() {
    final table = Uint32List(256);
    for (var i = 0; i < 256; i++) {
      var value = i;
      for (var bit = 0; bit < 8; bit++) {
        value = (value & 1) != 0 ? 0xEDB88320 ^ (value >> 1) : value >> 1;
      }
      table[i] = value;
    }
    return table;
  }
}

class _DigestCollector implements Sink<Digest> {
  late Digest value;

  @override
  void add(Digest data) {
    value = data;
  }

  @override
  void close() {}
}
