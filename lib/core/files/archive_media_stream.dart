import 'dart:async';
import 'dart:io';

import '../../engine/archive_service.dart';
import '../search/bundled_tool_resolver.dart';

/// 归档内媒体的流式会话。
///
/// 通过 loopback HTTP 提供条目字节：7zz `x -so` 边解压边推送，
/// 播放器无需等待整文件提取；同时写临时缓存，完整后支持 Range/seek。
/// 服务只绑定 127.0.0.1 随机端口，URL 不含文件系统路径。
class ArchiveMediaStream {
  ArchiveMediaStream._({
    required this.archivePath,
    required this.entryPath,
    required this.password,
    required this.size,
    required this.server,
    required this.cacheFile,
  });

  final String archivePath;
  final String entryPath;
  final String? password;
  final int size;
  final HttpServer server;
  final File cacheFile;

  Process? _process;
  Future<void>? _extracting;
  bool _complete = false;
  bool _closed = false;

  Uri get url => Uri(
        scheme: 'http',
        host: '127.0.0.1',
        port: server.port,
        path: '/media',
      );

  static Future<ArchiveMediaStream> open(
    String archivePath,
    String entryPath, {
    String? password,
  }) async {
    final query = await ArchiveService().listInsideChecked(
      archivePath,
      password: password,
    );
    final entries = query.data;
    var size = 0;
    for (final e in entries) {
      if (e.path == entryPath) {
        size = e.size;
        break;
      }
    }
    final tmp = await Directory.systemTemp.createTemp('a7_media_stream_');
    final cache = File('${tmp.path}/media.bin');
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final stream = ArchiveMediaStream._(
      archivePath: archivePath,
      entryPath: entryPath,
      password: password,
      size: size,
      server: server,
      cacheFile: cache,
    );
    server.listen(stream._handle, onError: (_) {});
    return stream;
  }

  String get _contentType {
    final ext = entryPath.split('.').last.toLowerCase();
    return switch (ext) {
      'mp4' || 'm4v' => 'video/mp4',
      'webm' => 'video/webm',
      'mkv' => 'video/x-matroska',
      'mov' => 'video/quicktime',
      'avi' => 'video/x-msvideo',
      'mp3' => 'audio/mpeg',
      'm4a' || 'aac' => 'audio/mp4',
      'flac' => 'audio/flac',
      'ogg' || 'opus' => 'audio/ogg',
      'wav' => 'audio/wav',
      'wma' => 'audio/x-ms-wma',
      _ => 'application/octet-stream',
    };
  }

  Future<void> _handle(HttpRequest request) async {
    if (_closed) {
      request.response.statusCode = 503;
      await request.response.close();
      return;
    }
    final range = request.headers.value(HttpHeaders.rangeHeader);
    if (_complete) {
      await _serveCached(request, range);
      return;
    }
    if (range != null && !range.startsWith('bytes=0-')) {
      // 缓存未完成时无法随机定位：让播放器重试，缓存完成后即可 seek。
      request.response.statusCode = 416;
      request.response.headers
          .set(HttpHeaders.contentRangeHeader, 'bytes */$size');
      await request.response.close();
      return;
    }

    final extracting = _extracting;
    if (extracting != null) {
      await extracting;
      if (_closed) return;
      await _serveCached(request, range);
      return;
    }

    final task = _extractAndStream(request);
    _extracting = task;
    try {
      await task;
    } finally {
      _extracting = null;
    }
  }

  Future<void> _extractAndStream(HttpRequest request) async {
    final sevenZip = BundledToolResolver.executeAny(
        BundledToolResolver.archiveBackendCandidates);
    if (sevenZip == null) {
      request.response.statusCode = 503;
      await request.response.close();
      return;
    }
    final pw = password;
    final args = <String>[
      'x',
      '-so',
      if (pw != null && pw.isNotEmpty) '-p$pw',
      archivePath,
      entryPath,
    ];
    final proc = await Process.start(
      sevenZip,
      args,
      environment: BundledToolResolver.processEnvironment(),
    );
    _process = proc;
    final raf = await cacheFile.open(mode: FileMode.write);
    request.response
      ..statusCode = HttpStatus.ok
      ..headers.contentType = ContentType.parse(_contentType)
      ..headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    if (size > 0) request.response.contentLength = size;
    try {
      await for (final chunk in proc.stdout) {
        await raf.writeFrom(chunk);
        request.response.add(chunk);
        if (_closed) break;
      }
      await raf.flush();
      await request.response.flush();
      await request.response.close();
      final code = await proc.exitCode;
      if (code != 0) {
        throw StateError('7zz 流式提取失败（退出码 $code）');
      }
      _complete = true;
    } catch (_) {
      try {
        await request.response.close();
      } catch (_) {}
      proc.kill(ProcessSignal.sigterm);
    } finally {
      await raf.close();
    }
  }

  Future<void> _serveCached(HttpRequest request, String? range) async {
    final length = await cacheFile.length();
    var start = 0;
    var end = length - 1;
    if (range != null) {
      final m = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(range);
      if (m == null) {
        request.response.statusCode = 416;
        await request.response.close();
        return;
      }
      start = int.parse(m.group(1)!);
      if (m.group(2)!.isNotEmpty) end = int.parse(m.group(2)!);
      if (start > end || start >= length) {
        request.response.statusCode = 416;
        request.response.headers
            .set(HttpHeaders.contentRangeHeader, 'bytes */$length');
        await request.response.close();
        return;
      }
      request.response.statusCode = HttpStatus.partialContent;
      request.response.headers
          .set(HttpHeaders.contentRangeHeader, 'bytes $start-$end/$length');
    }
    request.response
      ..headers.contentType = ContentType.parse(_contentType)
      ..headers.set(HttpHeaders.acceptRangesHeader, 'bytes')
      ..contentLength = end - start + 1;
    final raf = await cacheFile.open();
    try {
      await raf.setPosition(start);
      var remaining = end - start + 1;
      while (remaining > 0) {
        final chunk = await raf.read(remaining > 65536 ? 65536 : remaining);
        if (chunk.isEmpty) break;
        request.response.add(chunk);
        remaining -= chunk.length;
      }
      await request.response.close();
    } finally {
      await raf.close();
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _process?.kill(ProcessSignal.sigterm);
    await server.close(force: true);
    try {
      final dir = cacheFile.parent;
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (_) {}
  }
}
