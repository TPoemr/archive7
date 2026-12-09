import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

import '../state/app_paths.dart';
import 'iso_source.dart';

class DownloadCancelled implements Exception {
  const DownloadCancelled();

  @override
  String toString() => '下载已取消';
}

class IsoDownloadResult {
  const IsoDownloadResult({
    required this.ok,
    this.path = '',
    this.size = 0,
    this.digest = '',
    this.resumed = false,
    this.error = '',
  });

  final bool ok;
  final String path;
  final int size;
  final String digest;
  final bool resumed;
  final String error;
}

class _DigestSink implements ChunkedConversionSink<Digest> {
  Digest? _value;

  Digest get value => _value ?? Digest(Uint8List(0));

  @override
  void add(Digest data) => _value = data;

  @override
  void close() {}
}

/// ISO 直连下载器。
///
/// 安全边界：HTTPS + 官方域名白名单（含重定向后再次检查）、单文件上限、
/// 下载到 `.part`、SHA-256/SHA-1 校验、ISO 魔数检查、校验通过才原子改名。
class IsoDownloadService {
  IsoDownloadService({
    http.Client? client,
    String? downloadDir,
  })  : _client = client ?? http.Client(),
        _downloadDir = downloadDir;

  final http.Client _client;
  final String? _downloadDir;

  static const int maxBytes = 12 * 1024 * 1024 * 1024; // 12 GiB

  /// 官方来源域名后缀；精确匹配域名或其子域，避免 evil-microsoft.com。
  static const List<String> allowedHostSuffixes = [
    'microsoft.com',
    'ubuntu.com',
    'archlinux.org',
    'pkgbuild.com',
    'fedoraproject.org',
    'debian.org',
    'github.com',
    'githubusercontent.com',
  ];

  String get downloadDir =>
      _downloadDir ?? p.join(AppPaths.ensureDataDir(), 'downloads');

  static bool isAllowedHost(String host) {
    final h = host.toLowerCase();
    return allowedHostSuffixes.any(
      (suffix) => h == suffix || h.endsWith('.$suffix'),
    );
  }

  static String _safeName(IsoCandidate candidate) {
    var name = candidate.name;
    try {
      final uri = Uri.parse(candidate.url);
      final last = p.posix.basename(uri.path);
      if (last.isNotEmpty && last.contains('.')) name = last;
    } catch (_) {}
    name = name.replaceAll(RegExp(r'[^A-Za-z0-9._\-]'), '_');
    if (!name.toLowerCase().endsWith('.iso') &&
        !name.toLowerCase().endsWith('.img')) {
      name = '$name.iso';
    }
    return name;
  }

  Future<IsoDownloadResult> download(
    IsoCandidate candidate, {
    String? targetPath,
    bool resume = true,
    void Function(int done, int total)? onProgress,
    Future<bool> Function()? shouldCancel,
    Duration timeout = const Duration(hours: 6),
  }) async {
    if (!candidate.hasChecksum) {
      return const IsoDownloadResult(
        ok: false,
        error: '缺少 SHA-256 或 SHA-1 校验值，拒绝下载',
      );
    }
    final uri = Uri.tryParse(candidate.url);
    if (uri == null || !uri.hasAuthority) {
      return const IsoDownloadResult(
        ok: false,
        error: '下载地址无效',
      );
    }
    if (uri.scheme != 'https') {
      return const IsoDownloadResult(
        ok: false,
        error: 'ISO 下载必须使用 HTTPS',
      );
    }
    if (!isAllowedHost(uri.host)) {
      return IsoDownloadResult(
        ok: false,
        error: '域名 ${uri.host} 不在官方来源白名单内',
      );
    }

    final dir = Directory(downloadDir);
    if (!await dir.exists()) await dir.create(recursive: true);
    final target = targetPath ?? p.join(dir.path, _safeName(candidate));
    final part = File('$target.part');
    var resumed = false;

    final existing = File(target);
    if (await existing.exists() && await _verify(existing, candidate) != null) {
      final length = await existing.length();
      onProgress?.call(length, length);
      return IsoDownloadResult(
        ok: true,
        path: target,
        size: length,
        digest: await _fileSha256(existing),
      );
    }

    var start = 0;
    if (resume && await part.exists()) {
      start = await part.length();
      if (start > maxBytes) {
        await part.delete();
        start = 0;
      }
      resumed = start > 0;
    }

    final request = http.Request('GET', uri);
    if (start > 0) request.headers['Range'] = 'bytes=$start-';
    http.StreamedResponse response;
    try {
      response = await _client.send(request).timeout(timeout);
    } on TimeoutException {
      return const IsoDownloadResult(ok: false, error: '下载连接超时');
    } catch (e) {
      return IsoDownloadResult(ok: false, error: '下载失败：$e');
    }
    final finalHost = response.request?.url.host ?? uri.host;
    if (response.statusCode != 200 && response.statusCode != 206) {
      await response.stream.drain<void>();
      return IsoDownloadResult(
        ok: false,
        error: 'HTTP ${response.statusCode}（重定向目标：$finalHost）',
      );
    }
    if (!isAllowedHost(finalHost)) {
      await response.stream.drain<void>();
      return IsoDownloadResult(
        ok: false,
        error: '重定向目标 $finalHost 不在官方来源白名单内',
      );
    }
    if (response.statusCode == 200 && start > 0) {
      // 服务端不支持 Range，从头重写，放弃旧 .part。
      start = 0;
      resumed = false;
    }

    final remaining = response.contentLength ?? 0;
    final total = candidate.size > 0
        ? candidate.size
        : (resumed ? start + remaining : remaining);
    if (total > maxBytes) {
      await response.stream.drain<void>();
      return const IsoDownloadResult(
        ok: false,
        error: '镜像体积超过 12 GiB 上限',
      );
    }
    onProgress?.call(start, total);
    var done = start;
    try {
      final sink = part.openWrite(
        mode: resumed ? FileMode.append : FileMode.write,
      );
      await for (final chunk in response.stream) {
        if (await shouldCancel?.call() ?? false) {
          await sink.close();
          throw const DownloadCancelled();
        }
        sink.add(chunk);
        done += chunk.length;
        if (done > maxBytes) {
          await sink.close();
          return const IsoDownloadResult(
            ok: false,
            error: '镜像体积超过 12 GiB 上限',
          );
        }
        onProgress?.call(done, total);
      }
      await sink.close();
    } on DownloadCancelled {
      rethrow;
    } catch (e) {
      return IsoDownloadResult(ok: false, error: '写入失败：$e');
    }

    final hashError = await _verify(part, candidate);
    if (hashError != null) {
      return IsoDownloadResult(
        ok: false,
        error: '校验失败：$hashError；已保留 .part 供重试',
      );
    }
    final magicError = await _checkIsoMagic(part);
    if (magicError != null) {
      return IsoDownloadResult(ok: false, error: '镜像格式检查失败：$magicError');
    }

    final digest = await _fileSha256(part);
    await part.rename(target);
    return IsoDownloadResult(
      ok: true,
      path: target,
      size: done,
      digest: digest,
      resumed: resumed,
    );
  }

  static Future<String?> _verify(File file, IsoCandidate candidate) async {
    if (candidate.hasStrongChecksum) {
      final actual = await _fileSha256(file);
      if (actual.toLowerCase() != candidate.sha256.toLowerCase()) {
        return 'SHA-256 不符（实际 $actual）';
      }
      return null;
    }
    final actual = await _fileSha1(file);
    if (actual.toLowerCase() != candidate.sha1.toLowerCase()) {
      return 'SHA-1 不符（实际 $actual）';
    }
    return null;
  }

  static Future<String> _fileSha256(File file) async {
    final acc = _DigestSink();
    final sink = sha256.startChunkedConversion(acc);
    await for (final chunk in file.openRead()) {
      sink.add(chunk);
    }
    sink.close();
    return acc.value.toString();
  }

  static Future<String> _fileSha1(File file) async {
    final acc = _DigestSink();
    final sink = sha1.startChunkedConversion(acc);
    await for (final chunk in file.openRead()) {
      sink.add(chunk);
    }
    sink.close();
    return acc.value.toString();
  }

  /// ISO 9660 卷描述符位于 0x8000，起始字节为 0x01，紧随其后的标识为 CD001。
  static Future<String?> _checkIsoMagic(File file) async {
    final length = await file.length();
    if (length < 0x8006) return '文件过小，不是 ISO';
    final raf = await file.open();
    try {
      await raf.setPosition(0x8001);
      final marker = await raf.read(5);
      if (String.fromCharCodes(marker) != 'CD001') {
        return '0x8001 处缺少 CD001 标识';
      }
    } finally {
      await raf.close();
    }
    return null;
  }
}
