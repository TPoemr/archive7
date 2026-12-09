import 'dart:convert';
import 'dart:typed_data';

import '../crypto/a7_digest.dart';

/// 块级增量补丁（A7DLT2，兼容读取 A7DLT1）。
///
/// 发布端按固定块大小对旧文件建 SHA-256 短哈希索引，新文件命中相同块时
/// 记录「复制旧块」，否则记录「插入字节」。应用端重放操作并用完整
/// SHA-256/Ed25519 校验最终结果，避免把不可信补丁交给安装器。
///
/// DLT1 用 16 位块索引，旧包超过 65535 块（64KiB 块 → 4 GiB）时会截断；
/// DLT2 改为 32 位索引。apply 仍兼容 DLT1，历史补丁可正常应用。
class DeltaPatch {
  DeltaPatch._();

  static const String magic = 'A7DLT2';
  static const String magicV1 = 'A7DLT1';
  static const int defaultBlockSize = 64 * 1024;

  /// 生成补丁。返回 null 表示新文件与旧文件完全相同。
  static Uint8List? create(
    Uint8List oldBytes,
    Uint8List newBytes, {
    int blockSize = defaultBlockSize,
  }) {
    if (blockSize < 1024 || blockSize > 1024 * 1024) {
      throw ArgumentError.value(blockSize, 'blockSize', '超出范围');
    }
    if (oldBytes.length == newBytes.length &&
        _bytesEqual(oldBytes, newBytes)) {
      return null;
    }
    final index = <String, int>{};
    for (var offset = 0, i = 0;
        offset < oldBytes.length;
        offset += blockSize, i++) {
      final end = (offset + blockSize).clamp(0, oldBytes.length);
      final block = Uint8List.sublistView(oldBytes, offset, end);
      index.putIfAbsent(_key(block), () => i);
    }

    final ops = BytesBuilder(copy: false);
    var opCount = 0;
    final pending = BytesBuilder(copy: false);
    void flushPending() {
      final data = pending.takeBytes();
      if (data.isEmpty) return;
      var pos = 0;
      while (pos < data.length) {
        final end = (pos + blockSize).clamp(0, data.length);
        _writeInsert(ops, Uint8List.sublistView(data, pos, end));
        opCount++;
        pos = end;
      }
    }

    for (var offset = 0; offset < newBytes.length; offset += blockSize) {
      final end = (offset + blockSize).clamp(0, newBytes.length);
      final block = Uint8List.sublistView(newBytes, offset, end);
      final idx = index[_key(block)];
      if (idx != null) {
        final oldStart = idx * blockSize;
        final oldEnd = (oldStart + blockSize).clamp(0, oldBytes.length);
        if (_bytesEqual(
          Uint8List.sublistView(oldBytes, oldStart, oldEnd),
          block,
        )) {
          flushPending();
          ops.addByte(0);
          _writeUint32(ops, idx);
          opCount++;
          continue;
        }
      }
      pending.add(block);
    }
    flushPending();

    final header = utf8.encode(
      '$magic\n$blockSize\n${oldBytes.length}\n${newBytes.length}\n'
      '$opCount\n${A7Digest.sha256(oldBytes)}\n',
    );
    final body = ops.takeBytes();
    final total = header.length + body.length;
    final out = Uint8List(total)
      ..setRange(0, header.length, header)
      ..setRange(header.length, total, body);
    return out;
  }

  /// 应用补丁，返回重建后的完整文件字节。
  static Uint8List apply(Uint8List oldBytes, Uint8List patch) {
    final lines = <String>[];
    var cursor = 0;
    while (cursor < patch.length && lines.length < 6) {
      final nl = patch.indexOf(0x0A, cursor);
      if (nl < 0) throw const FormatException('补丁头不完整');
      lines.add(utf8.decode(patch.sublist(cursor, nl)));
      cursor = nl + 1;
    }
    if (lines.isEmpty ||
        (lines[0] != magic && lines[0] != magicV1)) {
      throw const FormatException('不是 A7DLT1/A7DLT2 补丁');
    }
    final isV1 = lines[0] == magicV1;
    final blockSize = int.tryParse(lines[1]) ?? 0;
    final oldLength = int.tryParse(lines[2]) ?? -1;
    final newLength = int.tryParse(lines[3]) ?? -1;
    final opCount = int.tryParse(lines[4]) ?? -1;
    final oldSha = lines.length > 5 ? lines[5].trim() : '';
    if (blockSize < 1024 ||
        blockSize > 1024 * 1024 ||
        oldLength < 0 ||
        newLength < 0 ||
        opCount < 0 ||
        oldBytes.length != oldLength ||
        oldSha.length != 64 ||
        A7Digest.sha256(oldBytes) != oldSha) {
      throw const FormatException('补丁头参数无效或基准文件不匹配');
    }

    final out = BytesBuilder(copy: false);
    var seen = 0;
    while (seen < opCount) {
      if (cursor >= patch.length) throw const FormatException('补丁体提前结束');
      final op = patch[cursor++];
      if (op == 0) {
        final width = isV1 ? 2 : 4;
        if (cursor + width > patch.length) {
          throw const FormatException('复制块字段不完整');
        }
        final idx = isV1
            ? ((patch[cursor] << 8) | patch[cursor + 1])
            : ((patch[cursor] << 24) |
                (patch[cursor + 1] << 16) |
                (patch[cursor + 2] << 8) |
                patch[cursor + 3]);
        cursor += width;
        final start = idx * blockSize;
        final end = (start + blockSize).clamp(0, oldBytes.length);
        if (start >= oldBytes.length) throw const FormatException('块索引越界');
        out.add(Uint8List.sublistView(oldBytes, start, end));
      } else if (op == 1) {
        if (cursor + 4 > patch.length) throw const FormatException('插入块字段不完整');
        final len = (patch[cursor] << 24) |
            (patch[cursor + 1] << 16) |
            (patch[cursor + 2] << 8) |
            patch[cursor + 3];
        cursor += 4;
        if (len < 0 || len > blockSize || cursor + len > patch.length) {
          throw const FormatException('插入块长度无效');
        }
        out.add(Uint8List.sublistView(patch, cursor, cursor + len));
        cursor += len;
      } else {
        throw const FormatException('未知补丁操作');
      }
      seen++;
    }
    final result = out.toBytes();
    if (result.length != newLength) {
      throw FormatException('重建长度不符：期望 $newLength，实际 ${result.length}');
    }
    return result;
  }

  static String _key(Uint8List block) =>
      A7Digest.sha256(block).substring(0, 16);

  static bool _bytesEqual(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  static void _writeUint32(BytesBuilder out, int value) {
    out.addByte((value >> 24) & 0xFF);
    out.addByte((value >> 16) & 0xFF);
    out.addByte((value >> 8) & 0xFF);
    out.addByte(value & 0xFF);
  }

  static void _writeInsert(BytesBuilder out, Uint8List data) {
    out.addByte(1);
    out.addByte((data.length >> 24) & 0xFF);
    out.addByte((data.length >> 16) & 0xFF);
    out.addByte((data.length >> 8) & 0xFF);
    out.addByte(data.length & 0xFF);
    out.add(data);
  }
}
