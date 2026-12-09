import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

import '../core/crypto/a7_digest.dart';
import 'archive_engine.dart';

/// 通过 FFI 直连 7-Zip 原生库的引擎。
///
/// **HarmonyOS 专用路径**：OpenHarmony 沙箱禁止执行任意二进制文件，
/// 因此把归档内核编译为 `lib7zbridge.so` 随应用打包，
/// 通过 `dart:ffi` 直接调用 `native/7z_bridge.c` 暴露的 C ABI。
///
/// 后端包含两层：
/// - libarchive（基础层）：只读/写入的通用格式支持
/// - 7-Zip 核心（`native/7zcore`，链接进同一 `.so`）：加密、分卷、编辑、修复
///
/// 扩展符号采用**可选绑定**：老版本 `.so` 缺少新符号时，对应能力如实
/// 降级为「不支持」，而不是让整个引擎加载失败。
class FfiArchiveEngine extends ArchiveEngine {
  FfiArchiveEngine({this.libraryPath});

  /// 原生库路径；null 时按平台约定自动查找。
  final String? libraryPath;

  DynamicLibrary? _lib;
  bool? _available;

  // ── 基础 C ABI（必须存在）────────────────────────────────
  late final int Function() _a7Available;
  late final Pointer<Utf8> Function() _a7Version;
  late final int Function(Pointer<Utf8>, Pointer<Uint8>, int) _a7List;
  late final int Function(Pointer<Utf8>, Pointer<Pointer<Utf8>>, int,
      Pointer<Utf8>, int, Pointer<Utf8>) _a7Create;
  late final int Function(Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>)
      _a7Extract;
  late final int Function(Pointer<Utf8>, Pointer<Utf8>) _a7Test;
  late final Pointer<Utf8> Function() _a7Formats;

  // ── P1-A 可选 C ABI（老库可能没有）───────────────────────
  int Function(Pointer<Utf8>)? _a7IsEncrypted;
  int Function(Pointer<Utf8>)? _a7IsCorrupt;
  Pointer<Utf8> Function(
          Pointer<Utf8>, Pointer<Utf8>, Pointer<Int32>, Pointer<Int32>)?
      _a7ListAlloc;
  void Function(Pointer<Void>)? _a7FreeMem;
  int Function(Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>, Pointer<Uint8>, int,
      Pointer<Int64>)? _a7ReadInside;
  int Function(Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>)?
      _a7ExtractEntry;
  int Function(Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>, int)?
      _a7Conflicts;
  Pointer<Utf8> Function()? _a7CreateFormats;
  Pointer<Utf8> Function()? _a7LastError;

  /// C 侧错误码（与 `native/7z_bridge.c` 枚举保持一致）。
  static const _codeOk = 0;
  static const _codeNeedPassword = 8;

  @override
  String get name => '原生归档库（libarchive + 7-Zip 核心）';

  @override
  Future<bool> isAvailable() async {
    if (_available != null) return _available!;
    try {
      final lib = _openLibrary();
      _lib = lib;
      _a7Available = lib
          .lookupFunction<Int32 Function(), int Function()>('a7_arc_available');
      _a7Version = lib.lookupFunction<Pointer<Utf8> Function(),
          Pointer<Utf8> Function()>('a7_arc_version');
      _a7List = lib.lookupFunction<
          Int32 Function(Pointer<Utf8>, Pointer<Uint8>, Int32),
          int Function(Pointer<Utf8>, Pointer<Uint8>, int)>('a7_arc_list');
      _a7Create = lib.lookupFunction<
          Int32 Function(Pointer<Utf8>, Pointer<Pointer<Utf8>>, Int32,
              Pointer<Utf8>, Int32, Pointer<Utf8>),
          int Function(Pointer<Utf8>, Pointer<Pointer<Utf8>>, int,
              Pointer<Utf8>, int, Pointer<Utf8>)>('a7_arc_create');
      _a7Extract = lib.lookupFunction<
          Int32 Function(Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>),
          int Function(
              Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>)>('a7_arc_extract');
      _a7Test = lib.lookupFunction<Int32 Function(Pointer<Utf8>, Pointer<Utf8>),
          int Function(Pointer<Utf8>, Pointer<Utf8>)>('a7_arc_test');
      _a7Formats = lib.lookupFunction<Pointer<Utf8> Function(),
          Pointer<Utf8> Function()>('a7_arc_formats');

      _bindExtended(lib);

      // 库可加载且内核已编译进去才算真正可用
      _available = _a7Available() == 1;
    } catch (_) {
      _available = false;
    }
    return _available!;
  }

  /// 绑定 P1 扩展符号；缺失即视为该能力不可用（不抛异常）。
  void _bindExtended(DynamicLibrary lib) {
    T? tryLookup<T extends Function>(String symbol, T Function() bind) {
      try {
        return bind();
      } catch (_) {
        return null;
      }
    }

    _a7IsEncrypted = tryLookup(
        'a7_arc_is_encrypted',
        () => lib.lookupFunction<Int32 Function(Pointer<Utf8>),
            int Function(Pointer<Utf8>)>('a7_arc_is_encrypted'));
    _a7IsCorrupt = tryLookup(
        'a7_arc_is_corrupt',
        () => lib.lookupFunction<Int32 Function(Pointer<Utf8>),
            int Function(Pointer<Utf8>)>('a7_arc_is_corrupt'));
    _a7ListAlloc = tryLookup(
        'a7_arc_list_alloc',
        () => lib.lookupFunction<
            Pointer<Utf8> Function(
                Pointer<Utf8>, Pointer<Utf8>, Pointer<Int32>, Pointer<Int32>),
            Pointer<Utf8> Function(Pointer<Utf8>, Pointer<Utf8>, Pointer<Int32>,
                Pointer<Int32>)>('a7_arc_list_alloc'));
    _a7FreeMem = tryLookup(
        'a7_arc_free_mem',
        () => lib.lookupFunction<Void Function(Pointer<Void>),
            void Function(Pointer<Void>)>('a7_arc_free_mem'));
    _a7ReadInside = tryLookup(
        'a7_arc_read_inside',
        () => lib.lookupFunction<
            Int32 Function(Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>,
                Pointer<Uint8>, Int32, Pointer<Int64>),
            int Function(Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>,
                Pointer<Uint8>, int, Pointer<Int64>)>('a7_arc_read_inside'));
    _a7ExtractEntry = tryLookup(
        'a7_arc_extract_entry',
        () => lib.lookupFunction<
            Int32 Function(
                Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>),
            int Function(Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>,
                Pointer<Utf8>)>('a7_arc_extract_entry'));
    _a7Conflicts = tryLookup(
        'a7_arc_conflicts',
        () => lib.lookupFunction<
            Int32 Function(Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>,
                Pointer<Utf8>, Int32),
            int Function(Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>,
                Pointer<Utf8>, int)>('a7_arc_conflicts'));
    _a7CreateFormats = tryLookup(
        'a7_arc_create_formats',
        () => lib.lookupFunction<Pointer<Utf8> Function(),
            Pointer<Utf8> Function()>('a7_arc_create_formats'));
    _a7LastError = tryLookup(
        'a7_arc_last_error',
        () => lib.lookupFunction<Pointer<Utf8> Function(),
            Pointer<Utf8> Function()>('a7_arc_last_error'));
  }

  /// 打开原生库（按平台约定路径查找）。
  DynamicLibrary _openLibrary() {
    final candidates = <String>[
      if (libraryPath != null) libraryPath!,
      if (Platform.isAndroid || Platform.isLinux) 'lib7zbridge.so',
      if (Platform.isWindows) '7zbridge.dll',
      if (Platform.isMacOS) 'lib7zbridge.dylib',
      // 鸿蒙应用沙箱内的库目录
      if (Platform.isLinux)
        '/data/storage/el1/bundle/libs/arm64-v8a/lib7zbridge.so',
    ];
    Object? lastError;
    for (final p in candidates) {
      try {
        return DynamicLibrary.open(p);
      } catch (e) {
        lastError = e;
      }
    }
    throw StateError('无法加载 7zbridge 原生库：$lastError');
  }

  /// 7-Zip 核心版本号。
  String get version {
    if (_lib == null) return '未加载';
    try {
      return _a7Version().toDartString();
    } catch (_) {
      return '未知';
    }
  }

  /// 读取后端最近一次失败的具体原因（无则返回 null）。
  String? _lastError() {
    final fn = _a7LastError;
    if (fn == null) return null;
    try {
      final s = fn().toDartString().trim();
      return s.isEmpty ? null : s;
    } catch (_) {
      return null;
    }
  }

  /// 扩展能力是否全部可用（供设置页显示后端档位）。
  bool get hasExtendedAbi =>
      _a7IsEncrypted != null &&
      _a7ListAlloc != null &&
      _a7ReadInside != null &&
      _a7ExtractEntry != null;

  @override
  Future<List<String>> supportedFormats() async {
    if (!await isAvailable()) return const [];
    try {
      final raw = _a7Formats().toDartString();
      return raw
          .split(',')
          .map((s) => s.trim())
          .where((s) => s.isNotEmpty)
          .toList();
    } catch (_) {
      return const [];
    }
  }

  @override
  Future<List<String>> supportedCreateFormats() async {
    if (!await isAvailable()) return const [];
    // 老库没有该符号时，退回「可读格式」作为保守答案
    if (_a7CreateFormats == null) return supportedFormats();
    try {
      final raw = _a7CreateFormats!().toDartString();
      return raw
          .split(',')
          .map((s) => s.trim())
          .where((s) => s.isNotEmpty)
          .toList();
    } catch (_) {
      return const [];
    }
  }

  @override
  Future<List<ArchiveEntry>> list(String dir,
      {ArchiveQueryOptions? options}) async {
    final d = Directory(dir);
    if (!await d.exists()) {
      throw ArchiveBackendException('目录不存在或不可访问：$dir');
    }
    final out = <ArchiveEntry>[];
    await for (final e in d.list()) {
      if (e is! File) continue;
      final st = await e.stat();
      out.add(ArchiveEntry(
        path: e.path,
        name: e.path.split(Platform.pathSeparator).last,
        size: st.size,
        packedSize: st.size,
        modified: st.modified,
      ));
    }
    return out;
  }

  @override
  Future<List<ArchiveEntry>> listInside(String archivePath) =>
      _listWithPassword(archivePath, null);

  @override
  Future<List<ArchiveEntry>> listInsideWithPassword(
    String archivePath, {
    String? password,
  }) =>
      _listWithPassword(archivePath, password);

  /// 列归档内容。
  ///
  /// 优先走动态分配的 [FfiArchiveEngine._a7ListAlloc]（任意长度不截断）；
  /// 老库缺少该符号时退回固定 64KB 缓冲，并在可能截断时明确报错，
  /// 避免把「列表不全」当成功结果交给 UI。
  Future<List<ArchiveEntry>> _listWithPassword(
    String archivePath,
    String? password,
  ) async {
    if (!await isAvailable()) return const [];

    final pArc = archivePath.toNativeUtf8();
    final pPw = (password ?? '').toNativeUtf8();
    try {
      if (_a7ListAlloc != null && _a7FreeMem != null) {
        final pLen = calloc<Int32>();
        final pErr = calloc<Int32>();
        try {
          final p = _a7ListAlloc!(pArc, pPw, pLen, pErr);
          final err = pErr.value;
          if (p == nullptr) {
            throw ArchiveBackendException(err == _codeNeedPassword
                ? '归档已加密，需要密码或密码不正确'
                : (_lastError() ?? '无法读取归档（错误码 $err）'));
          }
          try {
            final text = pLen.value > 0
                ? p.toDartString(length: pLen.value)
                : p.toDartString();
            return _parseSlt(text);
          } finally {
            _a7FreeMem!(p.cast());
          }
        } finally {
          calloc.free(pLen);
          calloc.free(pErr);
        }
      }

      // 老库兜底：固定缓冲
      const cap = 64 * 1024;
      final outBuf = calloc<Uint8>(cap);
      try {
        final code = _a7List(pArc, outBuf, cap);
        if (code == _codeNeedPassword) {
          throw const ArchiveBackendException('归档已加密，需要密码或密码不正确');
        }
        if (code != 0) {
          throw ArchiveBackendException('无法读取归档（错误码 $code）');
        }
        final text = outBuf.cast<Utf8>().toDartString();
        if (text.length >= cap - 2) {
          throw const ArchiveBackendException('该归档条目过多，当前原生库版本无法完整列出，请升级应用');
        }
        return _parseSlt(text);
      } finally {
        calloc.free(outBuf);
      }
    } finally {
      malloc.free(pArc);
      malloc.free(pPw);
    }
  }

  /// 解析 7-Zip 的 `-slt` 风格输出。
  static List<ArchiveEntry> _parseSlt(String text) {
    final out = <ArchiveEntry>[];
    ArchiveEntry? cur;
    var isFolder = false;
    for (final line in const LineSplitter().convert(text)) {
      final t = line.trim();
      if (t.isEmpty) {
        if (cur != null) out.add(_copy(cur, isDirectory: isFolder));
        cur = null;
        isFolder = false;
        continue;
      }
      final idx = t.indexOf(' = ');
      if (idx < 0) continue;
      final k = t.substring(0, idx).trim();
      final v = t.substring(idx + 3).trim();
      switch (k) {
        case 'Path':
          cur = ArchiveEntry(path: v, name: v.split(RegExp(r'[/\\]')).last);
        case 'Folder':
          isFolder = v == '+';
        case 'Size':
          cur ??= ArchiveEntry(path: v, name: v);
          cur = _copy(cur, size: int.tryParse(v) ?? 0);
        case 'Packed Size':
          cur ??= ArchiveEntry(path: v, name: v);
          cur = _copy(cur, packedSize: int.tryParse(v) ?? 0);
        case 'CRC':
          cur ??= ArchiveEntry(path: v, name: v);
          cur = _copy(cur, crc: v);
        case 'Modified':
          cur ??= ArchiveEntry(path: v, name: v);
          cur = _copy(cur, modified: _parseSltTime(v));
      }
    }
    if (cur != null) out.add(_copy(cur, isDirectory: isFolder));
    return out;
  }

  /// 兼容两种时间来源：
  /// - 7-Zip `-slt` 的 `2024-05-01 12:34:56.1234567`
  /// - 原生库输出的 Unix 时间戳（秒）
  static DateTime? _parseSltTime(String v) {
    final epoch = int.tryParse(v);
    if (epoch != null) {
      return DateTime.fromMillisecondsSinceEpoch(epoch * 1000);
    }
    var s = v;
    final dot = s.indexOf('.');
    if (dot > 0) s = s.substring(0, dot);
    return DateTime.tryParse(s.replaceFirst(' ', 'T'));
  }

  static ArchiveEntry _copy(
    ArchiveEntry e, {
    int? size,
    int? packedSize,
    String? crc,
    DateTime? modified,
    bool? isDirectory,
  }) =>
      ArchiveEntry(
        path: e.path,
        name: e.name,
        size: size ?? e.size,
        packedSize: packedSize ?? e.packedSize,
        crc: crc ?? e.crc,
        modified: modified ?? e.modified,
        isDirectory: isDirectory ?? e.isDirectory,
      );

  @override
  Future<List<int>> readInside(
    String archivePath,
    String entryPath, {
    int maxBytes = 64 * 1024,
  }) =>
      _readInside(archivePath, entryPath, maxBytes: maxBytes);

  @override
  Future<List<int>> readInsideWithPassword(
    String archivePath,
    String entryPath, {
    int maxBytes = 64 * 1024,
    String? password,
  }) =>
      _readInside(archivePath, entryPath,
          maxBytes: maxBytes, password: password);

  /// 从归档内直接读取条目内容（免落盘预览）。
  Future<List<int>> _readInside(
    String archivePath,
    String entryPath, {
    int maxBytes = 64 * 1024,
    String? password,
  }) async {
    if (!await isAvailable() || _a7ReadInside == null) return const [];
    final cap = maxBytes <= 0 ? 64 * 1024 : maxBytes;

    final pArc = archivePath.toNativeUtf8();
    final pEntry = entryPath.toNativeUtf8();
    final pPw = (password ?? '').toNativeUtf8();
    final buf = calloc<Uint8>(cap);
    final pSize = calloc<Int64>();
    try {
      final code = _a7ReadInside!(pArc, pEntry, pPw, buf, cap, pSize);
      if (code != _codeOk) return const [];
      final n = pSize.value;
      if (n <= 0) return const [];
      return List<int>.from(buf.asTypedList(n));
    } finally {
      calloc.free(pArc);
      calloc.free(pEntry);
      calloc.free(pPw);
      calloc.free(buf);
      calloc.free(pSize);
    }
  }

  @override
  Future<bool> extractEntryToFile(
    String archivePath,
    String entryPath,
    String outputPath, {
    String? password,
  }) async {
    if (!await isAvailable() || _a7ExtractEntry == null) return false;
    final pArc = archivePath.toNativeUtf8();
    final pEntry = entryPath.toNativeUtf8();
    final pOut = outputPath.toNativeUtf8();
    final pPw = (password ?? '').toNativeUtf8();
    try {
      return _a7ExtractEntry!(pArc, pEntry, pOut, pPw) == _codeOk;
    } finally {
      malloc.free(pArc);
      malloc.free(pEntry);
      malloc.free(pOut);
      malloc.free(pPw);
    }
  }

  @override
  Future<bool> isEncrypted(String path) async {
    if (!await isAvailable() || _a7IsEncrypted == null) return false;
    final p = path.toNativeUtf8();
    try {
      return _a7IsEncrypted!(p) == 1;
    } finally {
      malloc.free(p);
    }
  }

  @override
  Future<bool> isCorruptArchive(String path) async {
    if (!await isAvailable() || _a7IsCorrupt == null) return false;
    final p = path.toNativeUtf8();
    try {
      return _a7IsCorrupt!(p) == 1;
    } finally {
      malloc.free(p);
    }
  }

  @override
  Future<List<String>> extractConflicts({
    required String archivePath,
    required String outputDir,
    bool createSubFolder = true,
    String? password,
  }) async {
    if (!await isAvailable() || _a7Conflicts == null) return const [];

    // 原生层按「最终落地目录」判断冲突，子目录规则由这里决定，
    // 与 extract 的输出结构保持一致，避免向导提示与实际结果不符。
    final targetDir = createSubFolder
        ? '$outputDir/${archiveStemOf(archivePath)}'
        : outputDir;

    final pArc = archivePath.toNativeUtf8();
    final pDir = targetDir.toNativeUtf8();
    final pPw = (password ?? '').toNativeUtf8();
    // Utf8 是 Opaque，不满足 AllocatorAlloc 的 SizedNativeType 约束，
    // 因此按字节分配再转换视图。
    final raw = calloc<Uint8>(64 * 1024);
    try {
      final code = _a7Conflicts!(pArc, pDir, pPw, raw.cast<Utf8>(), 64 * 1024);
      if (code != _codeOk) return const [];
      final text = raw.cast<Utf8>().toDartString();
      return const LineSplitter()
          .convert(text)
          .map((s) => s.trim())
          .where((s) => s.isNotEmpty)
          .toList();
    } finally {
      calloc.free(pArc);
      calloc.free(pDir);
      calloc.free(pPw);
      calloc.free(raw);
    }
  }

  @override
  Future<ArchiveCompressionEstimate?> estimateCompression({
    required List<String> inputs,
    required String format,
    int level = 6,
  }) async {
    if (!await isAvailable()) return null;

    // 用真实样本压缩后按比例外推：比按格式查表准确，
    // 且完全复用 create 路径，不会出现「估算与实际两套算法」。
    const sampleCap = 8 * 1024 * 1024;
    const sampleMaxFiles = 32;
    final sample = <String>[];
    var sampleBytes = 0;
    var totalBytes = 0;
    var truncated = false;

    void walk(String p) {
      final type = FileSystemEntity.typeSync(p, followLinks: true);
      if (type == FileSystemEntityType.file) {
        int len;
        try {
          len = File(p).lengthSync();
        } catch (_) {
          return;
        }
        totalBytes += len;
        if (sample.length < sampleMaxFiles && sampleBytes + len <= sampleCap) {
          sample.add(p);
          sampleBytes += len;
        } else {
          truncated = true;
        }
      } else if (type == FileSystemEntityType.directory) {
        try {
          for (final e in Directory(p).listSync(recursive: true)) {
            if (e is File) walk(e.path);
          }
        } catch (_) {}
      }
    }

    for (final p in inputs) {
      walk(p);
    }
    if (totalBytes <= 0 || sample.isEmpty) return null;

    Directory? tmpDir;
    try {
      tmpDir = await Directory.systemTemp.createTemp('a7_estimate_');
      final tmpArc = '${tmpDir.path}/sample.${_extForFormat(format)}';
      final sw = Stopwatch()..start();
      final r = await create(
        inputs: sample,
        outputPath: tmpArc,
        format: format,
        level: level,
      );
      sw.stop();
      if (!r.success || !File(tmpArc).existsSync()) return null;

      final archiveBytes = File(tmpArc).lengthSync();
      final ratio = sampleBytes <= 0 ? 1.0 : archiveBytes / sampleBytes;
      final estimated = (totalBytes * ratio).round();

      // 时间外推：把样本耗时按数据量线性放大。
      // 样本较小时固定开销占比高，故只作粗估，UI 以「约」呈现。
      final ms = truncated && sampleBytes > 0
          ? (sw.elapsedMilliseconds * (totalBytes / sampleBytes)).round()
          : sw.elapsedMilliseconds;

      return ArchiveCompressionEstimate(
        totalInputBytes: totalBytes,
        sampledBytes: sampleBytes,
        estimatedArchiveBytes: estimated,
        estimatedDuration: Duration(milliseconds: ms.clamp(0, 1 << 31)),
        format: format,
        level: level,
      );
    } catch (_) {
      return null;
    } finally {
      try {
        await tmpDir?.delete(recursive: true);
      } catch (_) {}
    }
  }

  static String _extForFormat(String format) {
    switch (format.toLowerCase()) {
      case '7z':
        return '7z';
      case 'zip':
        return 'zip';
      case 'tar':
        return 'tar';
      case 'gz':
      case 'gzip':
        return 'tar.gz';
      case 'xz':
        return 'tar.xz';
      case 'bz2':
      case 'bzip2':
        return 'tar.bz2';
      case 'zst':
      case 'zstd':
        return 'tar.zst';
      default:
        return format.toLowerCase();
    }
  }

  @override
  Future<ArchiveResult> create({
    required List<String> inputs,
    required String outputPath,
    required String format,
    int level = 6,
    bool encryptContent = false,
    bool encryptNames = false,
    String? password,
    int? volumeSize,
    String? taskId,
    int speedLimit = 100,
    int? memoryLimitMb,
    int? threads,
    bool preservePosixMeta = false,
    TarNameConflictPolicy tarNameConflict = TarNameConflictPolicy.reject,
    ArchiveProgress? onProgress,
  }) async {
    if (!await isAvailable()) {
      return const ArchiveResult(success: false, message: '7-Zip 原生库不可用');
    }

    // 原生桥接只调用 libarchive 的写入接口，既不设置 passphrase，
    // 也没有分卷能力。这里必须明确失败而不是「静默不加密」——
    // 否则用户会以为拿到了加密归档，实际是明文，属于安全误导。
    if (encryptContent ||
        encryptNames ||
        (password != null && password.isNotEmpty)) {
      return const ArchiveResult(
        success: false,
        message: '原生后端（libarchive）不支持加密归档，请改用桌面端 7-Zip 后端创建加密包',
      );
    }
    if (volumeSize != null && volumeSize > 0) {
      return const ArchiveResult(
        success: false,
        message: '原生后端（libarchive）不支持分卷，请改用桌面端 7-Zip 后端',
      );
    }

    onProgress?.call(const ArchiveProgressInfo(percent: 0, phase: '正在压缩'));

    final pOut = outputPath.toNativeUtf8();
    final pFmt = format.toNativeUtf8();
    final pPw = (password ?? '').toNativeUtf8();
    final ptrs = calloc<Pointer<Utf8>>(inputs.length);
    try {
      for (var i = 0; i < inputs.length; i++) {
        ptrs[i] = inputs[i].toNativeUtf8();
      }
      final code = _a7Create(pOut, ptrs, inputs.length, pFmt, level, pPw);
      for (var i = 0; i < inputs.length; i++) {
        malloc.free(ptrs[i]);
      }
      if (code == 0) {
        onProgress
            ?.call(const ArchiveProgressInfo(percent: 100, phase: '压缩完成'));
      }
      final detail = code == 0 ? null : _lastError();
      return ArchiveResult(
        success: code == 0,
        message:
            code == 0 ? '操作成功（原生后端不提供实时进度）' : (detail ?? '创建归档失败（错误码 $code）'),
        exitCode: code,
      );
    } finally {
      calloc.free(ptrs);
      malloc.free(pOut);
      malloc.free(pFmt);
      malloc.free(pPw);
    }
  }

  @override
  Future<ArchiveResult> extract({
    required String archivePath,
    required String outputDir,
    String? password,
    bool keepStructure = true,
    bool createSubFolder = true,
    OverwritePolicy overwrite = OverwritePolicy.ask,
    String? taskId,
    int speedLimit = 100,
    int stripComponents = 0,
    ArchiveProgress? onProgress,
  }) async {
    if (!await isAvailable()) {
      return const ArchiveResult(success: false, message: '7-Zip 原生库不可用');
    }

    // 原生桥接按条目直接写入，遇到同名文件会覆盖，无法「跳过已存在」。
    // 用户明确要求跳过时必须失败，否则会造成静默覆盖（数据丢失风险）。
    if (overwrite == OverwritePolicy.skip) {
      return const ArchiveResult(
        success: false,
        message: '原生后端不支持「跳过已存在」，为避免覆盖已有文件已中止；请改用桌面端 7-Zip 后端',
      );
    }

    onProgress?.call(const ArchiveProgressInfo(percent: 0, phase: '正在解压'));

    final pArc = archivePath.toNativeUtf8();
    // 独立子目录：与桌面端 7-Zip 后端保持一致的输出结构
    final targetDir = createSubFolder
        ? '$outputDir/${archiveStemOf(archivePath)}'
        : outputDir;
    final pOut = targetDir.toNativeUtf8();
    final pPw = (password ?? '').toNativeUtf8();
    try {
      final code = _a7Extract(pArc, pOut, pPw);
      if (code == 0) {
        onProgress
            ?.call(const ArchiveProgressInfo(percent: 100, phase: '解压完成'));
      }
      // keepStructure=false（平铺）原生后端不支持，如实告知而不是假装已平铺
      final flattenNote = keepStructure ? '' : '；原生后端保留目录结构，未执行平铺';
      final msg = code == _codeNeedPassword
          ? '归档已加密，需要密码或密码不正确'
          : (code == 0
              ? '操作成功$flattenNote'
              : (_lastError() ?? '解压失败（错误码 $code）'));
      return ArchiveResult(
        success: code == 0,
        message: msg,
        exitCode: code,
      );
    } finally {
      malloc.free(pArc);
      malloc.free(pOut);
      malloc.free(pPw);
    }
  }

  @override
  Future<ArchiveResult> test(
    String archivePath, {
    String? password,
    String? taskId,
    int speedLimit = 100,
  }) async {
    if (!await isAvailable()) {
      return const ArchiveResult(success: false, message: '7-Zip 原生库不可用');
    }
    final pArc = archivePath.toNativeUtf8();
    final pPw = (password ?? '').toNativeUtf8();
    try {
      final code = _a7Test(pArc, pPw);
      final msg = code == _codeNeedPassword
          ? '归档已加密，需要密码或密码不正确'
          : (code == 0 ? '校验通过' : (_lastError() ?? '校验失败（错误码 $code）'));
      return ArchiveResult(
        success: code == 0,
        message: msg,
        exitCode: code,
      );
    } finally {
      malloc.free(pArc);
      malloc.free(pPw);
    }
  }

  @override
  Future<Map<String, String>> hash(String path, List<String> algorithms) async {
    // 原生桥接层没有哈希符号，鸿蒙沙箱又禁止 exec；
    // 用纯 Dart 摘要实现提供真实计算（已通过标准测试向量验证）。
    try {
      final f = File(path);
      if (!await f.exists()) return const {};
      // 流式摘要：大文件不会整份读入堆内存（鸿蒙端无 exec，这是唯一路径）。
      return A7Digest.computeFile(path, algorithms);
    } catch (_) {
      return const {};
    }
  }

  @override
  String buildCommand({
    required String operation,
    required String source,
    required String output,
    String format = '7z',
    int level = 5,
    bool recursive = true,
    bool showProgress = false,
    bool overwrite = true,
  }) {
    final parts = <String>[];
    if (recursive) parts.add('-r');
    if (showProgress) parts.add('-bsp1');
    if (overwrite) parts.add('-y');
    if (format == '7z') parts.add('-mx=$level');
    parts.add('-t$format');
    return '7zz $operation ${parts.join(' ')} "$output" "$source"';
  }
}
