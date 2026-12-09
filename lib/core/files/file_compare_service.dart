import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

class DirectoryCompareEntry {
  final String relativePath;
  final String status;

  const DirectoryCompareEntry(this.relativePath, this.status);
}

class BinaryDiffRow {
  final int offset;
  final int? left;
  final int? right;

  const BinaryDiffRow(this.offset, this.left, this.right);
}

class FileCompareReport {
  final String left;
  final String right;
  final bool identical;
  final bool directory;
  final List<DirectoryCompareEntry> entries;
  final String? unifiedDiff;
  final List<BinaryDiffRow> binaryDiff;
  final String? error;

  const FileCompareReport({
    required this.left,
    required this.right,
    required this.identical,
    required this.directory,
    this.entries = const [],
    this.unifiedDiff,
    this.binaryDiff = const [],
    this.error,
  });
}

class FileCompareService {
  const FileCompareService();

  Future<FileCompareReport> compare(
    String left,
    String right, {
    int maxBytes = 64 * 1024,
    int maxRows = 512,
  }) async {
    final leftType = FileSystemEntity.typeSync(left, followLinks: false);
    final rightType = FileSystemEntity.typeSync(right, followLinks: false);
    if (leftType == FileSystemEntityType.notFound ||
        rightType == FileSystemEntityType.notFound) {
      return FileCompareReport(
        left: left,
        right: right,
        identical: false,
        directory: false,
        error: '其中一个路径不存在',
      );
    }
    if (leftType == FileSystemEntityType.directory ||
        rightType == FileSystemEntityType.directory) {
      if (leftType != FileSystemEntityType.directory ||
          rightType != FileSystemEntityType.directory) {
        return FileCompareReport(
          left: left,
          right: right,
          identical: false,
          directory: true,
          error: '文件和目录不能直接比较',
        );
      }
      return _compareDirectories(Directory(left), Directory(right));
    }

    final leftHash = await _hashEntity(left);
    final rightHash = await _hashEntity(right);
    var diff = '';
    if (Platform.isLinux && await _looksText(left) && await _looksText(right)) {
      final result = await Process.run('diff', ['-u', left, right]);
      if (result.exitCode == 0 || result.exitCode == 1) {
        final out = '${result.stdout}';
        // diff 对二进制文件只输出 "Binary files … differ"，
        // 这不是可用文本 diff；交给逐字节十六进制差异处理。
        if (!out.contains('Binary files') && !out.contains('二进制文件')) {
          diff = out;
        }
      }
    }
    List<BinaryDiffRow> binaryDiff = const [];
    if (leftHash != rightHash && diff.isEmpty) {
      binaryDiff = await _binaryDiff(left, right, maxBytes: maxBytes, maxRows: maxRows);
    }
    return FileCompareReport(
      left: left,
      right: right,
      identical: leftHash == rightHash,
      directory: false,
      unifiedDiff: diff,
      binaryDiff: binaryDiff,
    );
  }

  static Future<List<BinaryDiffRow>> _binaryDiff(
    String left,
    String right, {
    int maxBytes = 64 * 1024,
    int maxRows = 512,
  }) async {
    // maxBytes/maxRows 由调用方按用户偏好传入。
    final leftBytes = await _readHead(left, maxBytes);
    final rightBytes = await _readHead(right, maxBytes);
    final length = leftBytes.length > rightBytes.length
        ? leftBytes.length
        : rightBytes.length;
    final rows = <BinaryDiffRow>[];
    for (var i = 0; i < length && rows.length < maxRows; i++) {
      final l = i < leftBytes.length ? leftBytes[i] : null;
      final r = i < rightBytes.length ? rightBytes[i] : null;
      if (l != r) rows.add(BinaryDiffRow(i, l, r));
    }
    return rows;
  }

  static Future<List<int>> _readHead(String path, int maxBytes) async {
    final handle = await File(path).open();
    try {
      return await handle.read(maxBytes);
    } finally {
      await handle.close();
    }
  }

  Future<FileCompareReport> _compareDirectories(
    Directory left,
    Directory right,
  ) async {
    final leftEntries = await _snapshot(left);
    final rightEntries = await _snapshot(right);
    final paths = {...leftEntries.keys, ...rightEntries.keys}.toList()..sort();
    final rows = <DirectoryCompareEntry>[];
    for (final relative in paths) {
      final l = leftEntries[relative];
      final r = rightEntries[relative];
      if (l == null) {
        rows.add(DirectoryCompareEntry(relative, '仅右侧'));
      } else if (r == null) {
        rows.add(DirectoryCompareEntry(relative, '仅左侧'));
      } else if (l != r) {
        rows.add(DirectoryCompareEntry(relative, '内容不同'));
      }
    }
    return FileCompareReport(
      left: left.path,
      right: right.path,
      identical: rows.isEmpty,
      directory: true,
      entries: rows,
    );
  }

  Future<Map<String, String>> _snapshot(Directory root) async {
    final out = <String, String>{};
    await for (final entity in root.list(recursive: true, followLinks: false)) {
      final relative = p.relative(entity.path, from: root.path);
      final type = FileSystemEntity.typeSync(entity.path, followLinks: false);
      if (type == FileSystemEntityType.directory) continue;
      out[relative] = await _hashEntity(entity.path);
    }
    return out;
  }

  static Future<String> _hashEntity(String path) async {
    final type = FileSystemEntity.typeSync(path, followLinks: false);
    if (type == FileSystemEntityType.link) {
      return 'link:${await Link(path).target()}';
    }
    final digest = await sha256.bind(File(path).openRead()).first;
    return digest.toString();
  }

  static Future<bool> _looksText(String path) async {
    try {
      final length = await File(path).length();
      if (length > 2 * 1024 * 1024) return false;
      final bytes = await File(path).readAsBytes();
      if (bytes.contains(0)) return false;
      utf8.decode(bytes);
      return true;
    } catch (_) {
      return false;
    }
  }
}
