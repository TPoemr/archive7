/// PE/COFF（.efi）映像检查：Authenticode SHA-256、SBAT 与 SVN 撤销值。
///
/// 纯 Dart 实现，不依赖外部工具。Authenticode 哈希按 UEFI/PE 规范计算：
/// 排除 OptionalHeader.CheckSum、DataDirectory[4]（证书表目录）本身，
/// 以及证书表指向的属性证书数据；其余字节按文件顺序参与 SHA-256。
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'sbat_levels.dart';
import 'uefi_revocation.dart';

/// PE 头解析结果。
class PeHeaderInfo {
 const PeHeaderInfo({
    required this.machine,
    required this.isPe32Plus,
    required this.checksumOffset,
    required this.securityDirOffset,
    required this.certificateOffset,
    required this.certificateSize,
    required this.fileSize,
  });

  final int machine;
  final bool isPe32Plus;
  final int checksumOffset;
  final int securityDirOffset;
  final int certificateOffset;
  final int certificateSize;
  final int fileSize;

  String get architecture => switch (machine) {
        0x8664 => 'x64',
        0x14c => 'x86',
        0xaa64 => 'aarch64',
        0x1c4 => 'arm',
        _ => 'unknown',
      };
}

/// 提取到的 SBAT 元数据。
class SbatInfo {
 const SbatInfo({
    required this.raw,
    required this.version,
    this.entries = const {},
  });

 final String raw;
 final String? version;

 /// `.sbat` 段里的全部 `产品名 -> 版本`，用于最低版本比较。
 final Map<String, int> entries;
}

/// 单个文件的校验发现。
class UefiFileFinding {
 const UefiFileFinding({
    required this.relativePath,
    required this.authenticodeHash,
    required this.flatHash,
    required this.architecture,
    required this.sbat,
    required this.reasons,
  });

 final String relativePath;
 final String authenticodeHash;
 final String flatHash;
 final String architecture;
 final SbatInfo? sbat;

 /// 人类可读的命中原因；为空表示未发现撤销项。
 final List<String> reasons;

 bool get isRevoked => reasons.isNotEmpty;
}

/// PE 映像底层检查器。
class PeImageInspector {
 const PeImageInspector._();

  /// 解析 PE 头。非 PE 文件返回 null。
  static PeHeaderInfo? parseHeader(Uint8List bytes) {
    if (bytes.length < 0x40) return null;
    final peOffset = _u32le(bytes, 0x3c);
    if (peOffset <= 0 || peOffset + 24 > bytes.length) return null;
    if (bytes[peOffset] != 0x50 ||
        bytes[peOffset + 1] != 0x45 ||
        bytes[peOffset + 2] != 0x00 ||
        bytes[peOffset + 3] != 0x00) {
      return null;
    }

    final coff = peOffset + 4;
    final machine = _u16le(bytes, coff);
    final optional = coff + 20;
    if (optional + 2 > bytes.length) return null;
    final magic = _u16le(bytes, optional);
    final plus = magic == 0x20b;
    if (!plus && magic != 0x10b) return null;

    final dataDirs = optional + (plus ? 112 : 96);
    if (dataDirs + 5 * 8 > bytes.length) return null;
    final securityDir = dataDirs + 4 * 8;
    final certOffset = _u32le(bytes, securityDir);
    final certSize = _u32le(bytes, securityDir + 4);
    final hasCert = certSize > 0 &&
        certOffset > 0 &&
        certOffset + certSize <= bytes.length;

    return PeHeaderInfo(
      machine: machine,
      isPe32Plus: plus,
      checksumOffset: optional + 64,
      securityDirOffset: securityDir,
      certificateOffset: hasCert ? certOffset : 0,
      certificateSize: hasCert ? certSize : 0,
      fileSize: bytes.length,
    );
  }

  /// 计算 PE Authenticode SHA-256；非 PE 返回 null。
  static String? authenticodeSha256(Uint8List bytes) {
    final h = parseHeader(bytes);
    if (h == null) return null;
    final builder = BytesBuilder();
    _addRange(builder, bytes, 0, h.checksumOffset);
    _addRange(builder, bytes, h.checksumOffset + 4, h.securityDirOffset);
    final afterDir = h.securityDirOffset + 8;
    final certStart = h.certificateSize > 0 ? h.certificateOffset : bytes.length;
    _addRange(builder, bytes, afterDir, certStart);
    if (h.certificateSize > 0) {
      final certEnd = h.certificateOffset + h.certificateSize;
      _addRange(builder, bytes, certEnd, bytes.length);
    }
    return sha256.convert(builder.takeBytes()).toString().toUpperCase();
  }

  /// 整文件 SHA-256（用于 dbx 中的 flatHash 条目）。
  static String flatSha256(Uint8List bytes) =>
      sha256.convert(bytes).toString().toUpperCase();

  /// 从 PE 原始字节中提取 `.sbat` 段的全部产品与版本。
  static SbatInfo? extractSbat(Uint8List bytes) {
    final marker = utf8.encode('sbat,');
    final idx = _indexOf(bytes, marker, 0);
    if (idx < 0) return null;
    final end = _indexOf(bytes, utf8.encode('\x00'), idx);
    final sliceEnd = end < 0 ? (idx + 512).clamp(0, bytes.length) : end;
    if (sliceEnd <= idx) return null;
    final raw = utf8
        .decode(bytes.sublist(idx, sliceEnd), allowMalformed: true)
        .trim();
    final entries = <String, int>{};
    for (final line in raw.split(RegExp(r'\r?\n'))) {
      final parts = line.split(',');
      if (parts.length < 2) continue;
      final product = parts.first.trim();
      final version = int.tryParse(parts[1].trim());
      if (product.isNotEmpty && version != null) {
        entries[product] = version;
      }
    }
    return SbatInfo(
      raw: raw,
      version: entries['sbat']?.toString(),
      entries: Map.unmodifiable(entries),
    );
  }

  /// 按最低版本表判定 SBAT 是否过旧。未知产品不误判。
  static String? checkSbatRevocation(SbatInfo? sbat, {SbatLevels? levels}) {
    if (sbat == null || sbat.entries.isEmpty) return null;
    final table = levels ?? SbatLevels.bundled;
    for (final entry in sbat.entries.entries) {
      for (final min in table.minimums) {
        if (entry.key != min.product) continue;
        if (entry.value >= min.version) continue;
        final kind = min.product == 'BOOTMGRSECURITYVERSIONNUMBER'
            ? 'Windows SVN'
            : 'Linux SBAT';
        return 'SBAT 版本过低：${entry.key} ${entry.value} < 最低 ${min.version}'
            '（$kind，可能被固件拒绝引导）';
      }
    }
    return null;
  }

  /// 检查 SVN 撤销值：在 PE 字节中搜索 `0x01 + GUID + 版本` 模式。
  ///
  /// 找到相同 GUID 但版本低于撤销要求时判定命中；版本一致或更高视为已修复。
  static String? checkSvn(Uint8List bytes, DbxSvnRevocation revocation) {
    final pattern = revocation.bytes;
    final required = revocation.minimumVersion;
    if (pattern == null || required == null || pattern.length < 25) return null;

    // 只按「类型 + GUID」前缀搜索；版本字段可能随修复版本变化。
    final prefix = Uint8List.fromList(pattern.sublist(0, 17));
    var from = 0;
    while (true) {
      final at = _indexOf(bytes, prefix, from);
      if (at < 0 || at + 25 > bytes.length) return null;
      final found = _u64le(bytes, at + 17);
      if (found < required) {
        return 'SVN ${revocation.filename} ${revocation.version}（检测到 $found < 要求 $required）：${revocation.description}';
      }
      from = at + 1;
    }
  }

  /// 根据 dbx 快照判定单个 PE 文件。
  static UefiFileFinding inspect({
    required String relativePath,
    required Uint8List bytes,
    required DbxSnapshot dbx,
    SbatLevels? sbatLevels,
  }) {
    final auth = authenticodeSha256(bytes);
    final flat = flatSha256(bytes);
    final header = parseHeader(bytes);
    final authSet = dbx.authenticodeHashes();
    final flatSet = dbx.flatHashes();
    final reasons = <String>[];

    if (auth != null && authSet.contains(auth)) {
      final entry = dbx.images.firstWhere(
        (e) => e.authenticodeHash.toUpperCase() == auth,
      );
      reasons.add('Authenticode 哈希已撤销：${entry.filename}（${entry.description.isNotEmpty ? entry.description : entry.dateOfAddition}）');
    }
    if (flatSet.contains(flat)) {
      final entry = dbx.images.firstWhere(
        (e) => e.flatHash.toUpperCase() == flat,
      );
      reasons.add('整文件哈希已撤销：${entry.filename}（${entry.description.isNotEmpty ? entry.description : entry.dateOfAddition}）');
    }

    final sbat = extractSbat(bytes);
    final sbatHit = checkSbatRevocation(
      sbat,
      levels: sbatLevels ?? SbatLevels.bundled,
    );
    if (sbatHit != null) reasons.add(sbatHit);
    for (final svn in dbx.svns) {
      final hit = checkSvn(bytes, svn);
      if (hit != null) reasons.add(hit);
    }

    // 证书撤销只做启发式：在 PE 字节中查找证书主题名。DER 中 CN 通常以
    // ASCII/UTF-16 存储，命中意味着"可能使用被撤销的签名证书"，需人工复核。
    if (header != null) {
      for (final cert in dbx.certificates) {
        final cn = _commonName(cert.subjectName);
        if (cn.isEmpty) continue;
        if (_indexOf(bytes, utf8.encode(cn), 0) >= 0 ||
            _indexOf(bytes, _utf16le(cn), 0) >= 0) {
          reasons.add('可能使用已撤销签名证书：$cn（${cert.description}）');
        }
      }
    }

    return UefiFileFinding(
      relativePath: relativePath,
      authenticodeHash: auth ?? '',
      flatHash: flat,
      architecture: header?.architecture ?? 'raw',
      sbat: sbat,
      reasons: reasons.toSet().toList(),
    );
  }

  static void _addRange(BytesBuilder builder, Uint8List bytes, int start, int end) {
    final from = start.clamp(0, bytes.length);
    final to = end.clamp(from, bytes.length);
    if (to > from) builder.add(Uint8List.sublistView(bytes, from, to));
  }

  static int _u16le(List<int> b, int o) => b[o] | (b[o + 1] << 8);

  static int _u32le(List<int> b, int o) =>
      b[o] | (b[o + 1] << 8) | (b[o + 2] << 16) | (b[o + 3] << 24);

  static int _u64le(List<int> b, int o) {
    var v = 0;
    for (var i = 7; i >= 0; i--) {
      v = (v << 8) | b[o + i];
    }
    return v;
  }

  static int _indexOf(List<int> haystack, List<int> needle, int from) {
    if (needle.isEmpty || from > haystack.length - needle.length) return -1;
    for (var i = from; i <= haystack.length - needle.length; i++) {
      var ok = true;
      for (var j = 0; j < needle.length; j++) {
        if (haystack[i + j] != needle[j]) {
          ok = false;
          break;
        }
      }
      if (ok) return i;
    }
    return -1;
  }

  static String _commonName(String subject) {
    final m = RegExp(r'CN\s*=\s*([^,]+)').firstMatch(subject);
    return (m?.group(1) ?? '').trim();
  }

  static Uint8List _utf16le(String s) {
    final out = <int>[];
    for (final rune in s.runes) {
      final c = rune > 0xffff ? 0xfffd : rune;
      out.add(c & 0xff);
      out.add((c >> 8) & 0xff);
    }
    return Uint8List.fromList(out);
  }
}
