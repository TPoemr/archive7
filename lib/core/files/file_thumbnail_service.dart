import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../search/bundled_tool_resolver.dart';
import '../state/app_paths.dart';
import '../state/models.dart';

typedef ThumbnailProcessRunner = Future<ProcessResult> Function(
  String executable,
  List<String> arguments,
  Map<String, String> environment,
);

class FileThumbnailService {
  FileThumbnailService({
    Directory? cacheDirectory,
    String? Function(String)? toolResolver,
    ThumbnailProcessRunner? processRunner,
    this.maxConcurrent = 2,
    this.maxCacheEntries = 240,
    this.maxMemoryEntries = 160,
  })  : _cacheDirectory = cacheDirectory,
        _toolResolver = toolResolver ?? BundledToolResolver.execute,
        _processRunner = processRunner,
        assert(maxConcurrent > 0),
        assert(maxCacheEntries > 0),
        assert(maxMemoryEntries > 0);

  static final FileThumbnailService instance = FileThumbnailService();

  final Directory? _cacheDirectory;
  final String? Function(String) _toolResolver;
  final ThumbnailProcessRunner? _processRunner;
  final int maxConcurrent;
  final int maxCacheEntries;
  final int maxMemoryEntries;

  final Map<String, Future<String?>> _pending = {};
  final LinkedHashMap<String, String?> _memory = LinkedHashMap();
  final Queue<Completer<void>> _waiters = Queue();
  int _active = 0;

  Future<String?> resolve(ArchiveFile file) async {
    if (file.fullPath.isEmpty || file.kind == 'directory') return null;
    if (file.kind == 'image') {
      return await File(file.fullPath).exists() ? file.fullPath : null;
    }
    if (file.kind != 'pdf' && file.kind != 'video') return null;

    final FileStat stat;
    try {
      stat = await File(file.fullPath).stat();
    } catch (_) {
      return null;
    }
    final identity = '${p.normalize(file.fullPath)}\u0000${file.kind}'
        '\u0000${stat.size}\u0000${stat.modified.microsecondsSinceEpoch}';
    final key = sha256.convert(utf8.encode(identity)).toString();
    if (_memory.containsKey(key)) {
      final cached = _memory.remove(key);
      if (cached == null) return null;
      if (await File(cached).exists()) {
        _memory[key] = cached;
        return cached;
      }
      // The disk cache may have pruned this entry after it was memorized.
    }
    final pending = _pending[key];
    if (pending != null) return pending;

    final extension = file.kind == 'video' ? 'jpg' : 'png';
    final target = p.join(_cachePath, '$key.$extension');

    final flight = _generate(file, key, target).catchError((Object _) => null);
    _pending[key] = flight;
    try {
      final result = await flight;
      _remember(key, result);
      return result;
    } catch (_) {
      _remember(key, null);
      return null;
    } finally {
      _pending.remove(key)?.ignore();
    }
  }

  String get _cachePath =>
      _cacheDirectory?.path ?? p.join(AppPaths.dataDir(), 'thumbnails');

  Future<Directory> get _cache async {
    final directory = Directory(_cachePath);
    if (!await directory.exists()) {
      await directory.create(recursive: true);
    }
    return directory;
  }

  Future<String?> _generate(
    ArchiveFile file,
    String key,
    String target,
  ) async {
    await _acquire();
    final work = Directory(p.join('$target.work-$pid-$key'));
    try {
      if (await File(target).exists()) {
        try {
          await File(target).setLastModified(DateTime.now());
        } catch (_) {}
        return target;
      }
      if (!await work.exists()) await work.create(recursive: true);
      final String? output;
      if (file.kind == 'pdf') {
        output = await _renderPdf(file.fullPath, work);
      } else {
        output = await _renderVideo(file.fullPath, work);
      }
      if (output == null || !await File(output).exists()) return null;
      final temporary =
          '$target.tmp-$pid-${DateTime.now().microsecondsSinceEpoch}';
      await File(output).copy(temporary);
      await File(temporary).rename(target);
      try {
        await _prune(target);
      } catch (_) {}
      return target;
    } finally {
      try {
        if (await work.exists()) await work.delete(recursive: true);
      } finally {
        _release();
      }
    }
  }

  Future<String?> _renderPdf(String path, Directory work) async {
    final executable =
        _toolResolver(Platform.isWindows ? 'pdftoppm.exe' : 'pdftoppm');
    if (executable == null) return null;
    final prefix = p.join(work.path, 'page');
    final result = await _run(
        executable,
        [
          '-f',
          '1',
          '-l',
          '1',
          '-singlefile',
          '-scale-to',
          '720',
          '-png',
          path,
          prefix,
        ],
        const Duration(seconds: 8),
        tool: 'pdftoppm');
    if (result.exitCode != 0) return null;
    final output = File('$prefix.png');
    return await output.exists() ? output.path : null;
  }

  Future<String?> _renderVideo(String path, Directory work) async {
    final executable =
        _toolResolver(Platform.isWindows ? 'ffmpeg.exe' : 'ffmpeg');
    if (executable == null) return null;
    final output = p.join(work.path, 'cover.jpg');
    final result = await _run(
        executable,
        [
          '-v',
          'error',
          '-ss',
          '00:00:00.200',
          '-i',
          path,
          '-frames:v',
          '1',
          '-vf',
          'scale=720:-2',
          '-y',
          output,
        ],
        const Duration(seconds: 12));
    if (result.exitCode != 0) return null;
    return await File(output).exists() ? output : null;
  }

  Future<ProcessResult> _run(
    String executable,
    List<String> arguments,
    Duration timeout, {
    String? tool,
  }) async {
    final environment = BundledToolResolver.processEnvironment(tool: tool);
    final injected = _processRunner;
    if (injected != null) {
      return injected(executable, arguments, environment).timeout(timeout);
    }
    final process = await Process.start(
      executable,
      arguments,
      environment: environment,
      runInShell: false,
    );
    final stdout = process.stdout.transform(utf8.decoder).join();
    final stderr = process.stderr.transform(utf8.decoder).join();
    final int code;
    try {
      code = await process.exitCode.timeout(timeout);
    } on TimeoutException {
      if (Platform.isWindows) {
        process.kill();
      } else {
        process.kill(ProcessSignal.sigterm);
        try {
          await process.exitCode.timeout(const Duration(seconds: 1));
        } on TimeoutException {
          process.kill(ProcessSignal.sigkill);
          await process.exitCode.timeout(const Duration(seconds: 1));
        }
      }
      rethrow;
    }
    return ProcessResult(process.pid, code, await stdout, await stderr);
  }

  Future<void> _acquire() async {
    if (_active < maxConcurrent) {
      _active++;
      return;
    }
    final waiter = Completer<void>();
    _waiters.add(waiter);
    await waiter.future;
  }

  void _release() {
    if (_waiters.isEmpty) {
      _active--;
      return;
    }
    _waiters.removeFirst().complete();
  }

  void _remember(String key, String? path) {
    _memory.remove(key);
    _memory[key] = path;
    while (_memory.length > maxMemoryEntries) {
      _memory.remove(_memory.keys.first);
    }
  }

  Future<void> _prune(String protectedTarget) async {
    final directory = await _cache;
    final files = <File>[];
    for (final entity in await directory.list(followLinks: false).toList()) {
      if (entity is File &&
          entity.path != protectedTarget &&
          (entity.path.endsWith('.png') || entity.path.endsWith('.jpg'))) {
        files.add(entity);
      }
    }
    if (files.length < maxCacheEntries) return;
    final dated = <({File file, DateTime modified, DateTime changed})>[];
    for (final file in files) {
      try {
        final stat = await file.stat();
        dated.add((
          file: file,
          modified: stat.modified,
          changed: stat.changed,
        ));
      } catch (_) {}
    }
    dated.sort((a, b) {
      final byModified = a.modified.compareTo(b.modified);
      if (byModified != 0) return byModified;
      final byChanged = a.changed.compareTo(b.changed);
      if (byChanged != 0) return byChanged;
      return a.file.path.compareTo(b.file.path);
    });
    for (final item in dated.take(dated.length - maxCacheEntries + 1)) {
      try {
        await item.file.delete();
        _memory.removeWhere((_, path) => path == item.file.path);
      } catch (_) {}
    }
  }
}
