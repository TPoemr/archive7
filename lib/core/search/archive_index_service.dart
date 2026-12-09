import 'dart:async';
import 'dart:io';

import '../../engine/archive_service.dart';
import 'archive_content_search.dart';
import 'archive_text_index.dart';

/// 后台增量索引进度。
class ArchiveIndexProgress {
  const ArchiveIndexProgress({
    required this.done,
    required this.total,
    required this.currentArchive,
    required this.indexed,
    required this.unchanged,
    required this.skipped,
    required this.failed,
    required this.entries,
  });

  /// 已处理归档数。
  final int done;

  /// 待处理归档总数。
  final int total;

  /// 当前正在处理的归档路径。
  final String currentArchive;

  /// 本次新建/重建索引的归档数。
  final int indexed;

  /// 因体积与修改时间未变而跳过的归档数（增量命中）。
  final int unchanged;

  /// 因加密或无法读取而跳过的归档数。
  final int skipped;

  /// 处理失败的归档数。
  final int failed;

  /// 本次累计写入索引的条目数。
  final int entries;

  double get ratio => total <= 0 ? 0 : done / total;
  bool get finished => total > 0 && done >= total;
}

/// 后台增量索引服务。
///
/// 设计约束（与项目既有安全策略一致）：
/// - **只索引未加密归档**：加密归档的正文绝不落盘，避免明文绕过密码；
/// - **增量**：归档体积与修改时间都未变时直接跳过，不重复解析；
/// - **不伪装成功**：读不到或解析失败计入 [ArchiveIndexProgress.failed]，
///   不会当成“已完成”。
class ArchiveIndexService {
  ArchiveIndexService(
    this.service, {
    ArchiveTextIndex? textIndex,
    ArchiveContentSearchService? extractor,
    this.maxFileBytes = 64 * 1024 * 1024,
  })  : textIndex = textIndex ?? ArchiveTextIndex(),
        extractor = extractor ??
            ArchiveContentSearchService(
              service,
              textIndex: textIndex ?? ArchiveTextIndex(),
            );

  final ArchiveService service;
  final ArchiveTextIndex textIndex;
  final ArchiveContentSearchService extractor;
  final int maxFileBytes;

  /// 为 [archivePaths] 建立或更新索引。
  ///
  /// [onProgress] 每处理完一个归档回调一次；[shouldCancel] 返回 true 时
  /// 尽快停止并保留已写入的索引（已完成的归档不会回滚）。
  Future<ArchiveIndexProgress> build({
    required List<String> archivePaths,
    String? password,
    void Function(ArchiveIndexProgress progress)? onProgress,
    bool Function()? shouldCancel,
  }) async {
    final total = archivePaths.length;
    var done = 0;
    var indexed = 0;
    var unchanged = 0;
    var skipped = 0;
    var failed = 0;
    var entries = 0;

    ArchiveIndexProgress snapshot(String current) => ArchiveIndexProgress(
          done: done,
          total: total,
          currentArchive: current,
          indexed: indexed,
          unchanged: unchanged,
          skipped: skipped,
          failed: failed,
          entries: entries,
        );

    onProgress?.call(snapshot(''));

    for (final archivePath in archivePaths) {
      if (shouldCancel?.call() ?? false) break;

      try {
        final file = File(archivePath);
        final stat = await file.stat();

        // 增量：体积与修改时间都没变则直接命中，不再解析。
        if (await textIndex.isFresh(archivePath, stat)) {
          unchanged++;
        } else {
          // 加密归档不建索引：正文落盘会绕过归档密码。
          final probe = await service.test(archivePath, password: password);
          if (!probe.success) {
            skipped++;
          } else {
            final listed = await service.listInsideChecked(archivePath,
                password: password);
            if (listed.failed) {
              failed++;
            } else {
              final cache = <String, String>{};
              for (final entry in listed.data) {
                if (entry.isDirectory) continue;
                if (entry.size > maxFileBytes) continue;
                final ext = _extension(entry.name);
                if (!ArchiveContentSearchService.indexableExtensions
                    .contains(ext)) {
                  continue;
                }
                try {
                  final parsed = await extractor.extractForIndex(
                    archivePath,
                    entry,
                    password: password,
                  );
                  if (parsed == null) continue;
                  if (parsed.text.trim().isEmpty) continue;
                  cache[ArchiveTextIndex.entryKey(
                    entry.path,
                    entry.size,
                    entry.crc,
                  )] = parsed.text;
                } catch (_) {
                  // 单条目失败不影响同归档其它条目。
                }
              }
              await textIndex.save(archivePath, stat, cache);
              indexed++;
              entries += cache.length;
            }
          }
        }
      } catch (_) {
        failed++;
      }

      done++;
      onProgress?.call(snapshot(archivePath));
    }

    final finalState = snapshot('');
    onProgress?.call(finalState);
    return finalState;
  }

  static String _extension(String name) {
    final dot = name.lastIndexOf('.');
    if (dot < 0 || dot == name.length - 1) return '';
    return name.substring(dot + 1).toLowerCase();
  }
}

/// 后台索引运行态（供 UI 观察，不参与持久化）。
class ArchiveIndexRun {
  ArchiveIndexRun({
    required this.total,
    required this.startedAt,
  });

  final int total;
  final DateTime startedAt;
  int done = 0;
  String currentArchive = '';
  int indexed = 0;
  int unchanged = 0;
  int skipped = 0;
  int failed = 0;
  int entries = 0;
  bool cancelled = false;
  bool finished = false;
  String? error;

  double get ratio => total <= 0 ? 0 : done / total;

  void apply(ArchiveIndexProgress p) {
    done = p.done;
    currentArchive = p.currentArchive;
    indexed = p.indexed;
    unchanged = p.unchanged;
    skipped = p.skipped;
    failed = p.failed;
    entries = p.entries;
  }
}
