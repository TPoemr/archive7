import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../../engine/archive_service.dart';
import '../search/archive_content_search.dart';
import 'archive_database.dart';
import 'archive_models.dart';
import 'archive_object_store.dart';

/// Extracts searchable text from an already materialized original file.
typedef ArchiveProfessionalExtractor = Future<({String text, bool metadata})?>
    Function(File file, {String? name, int? maxFileBytes});

/// Immutable snapshot of a professional content-index run.
class ContentIndexRun {
  const ContentIndexRun({
    required this.startedAt,
    required this.finishedAt,
    required this.total,
    required this.done,
    required this.indexed,
    required this.unchanged,
    required this.skipped,
    required this.failed,
    required this.cancelled,
    this.failures = const [],
  });

  final DateTime startedAt;
  final DateTime finishedAt;
  final int total;
  final int done;
  final int indexed;
  final int unchanged;
  final int skipped;
  final int failed;
  final bool cancelled;
  final List<({String contentId, String error})> failures;

  Duration get elapsed => finishedAt.difference(startedAt);
}

/// Immutable progress snapshot emitted after each processed object.
class ContentIndexProgress {
  const ContentIndexProgress({
    required this.done,
    required this.total,
    required this.indexed,
    required this.unchanged,
    required this.skipped,
    required this.failed,
    required this.cancelled,
    this.currentContentId,
    this.error,
  });

  final int done;
  final int total;
  final int indexed;
  final int unchanged;
  final int skipped;
  final int failed;
  final bool cancelled;
  final String? currentContentId;
  final String? error;

  double get ratio => total <= 0 ? 0 : done / total;
}

/// Builds the content index from each object's original preservation bitstream.
class ArchiveProfessionalIndexService {
  ArchiveProfessionalIndexService(
    this.database,
    this.objectStore, {
    ArchiveProfessionalExtractor? extractor,
    ArchiveContentSearchService? contentExtractor,
    this.maxFileBytes = 64 * 1024 * 1024,
    this.extractorName = 'archiveContent',
  }) : _extractor = extractor ??
            contentExtractor?.extractFile ??
            ArchiveContentSearchService(ArchiveService()).extractFile;

  final ArchiveDatabase database;
  final ArchiveObjectStore objectStore;
  final int maxFileBytes;
  final String extractorName;
  final ArchiveProfessionalExtractor _extractor;

  Future<ContentIndexRun> index(
    List<ContentObject> content, {
    bool force = false,
    bool Function()? shouldCancel,
    void Function(ContentIndexProgress)? onProgress,
  }) async {
    final startedAt = DateTime.now().toUtc();
    var done = 0;
    var indexed = 0;
    var unchanged = 0;
    var skipped = 0;
    var failed = 0;
    var cancelled = false;
    final failures = <({String contentId, String error})>[];

    bool isCancelled() => shouldCancel?.call() ?? false;
    void emit(String? currentId, [String? error]) {
      onProgress?.call(ContentIndexProgress(
        done: done,
        total: content.length,
        indexed: indexed,
        unchanged: unchanged,
        skipped: skipped,
        failed: failed,
        cancelled: cancelled,
        currentContentId: currentId,
        error: error,
      ));
    }

    Directory? workspace;
    try {
      workspace = await Directory.systemTemp.createTemp('a7_content_index_');
      emit(null);
      for (var index = 0; index < content.length; index++) {
        if (isCancelled()) {
          cancelled = true;
          break;
        }
        final object = content[index];
        String? lastError;
        try {
          final original = database
              .representationsForContent(object.id)
              .where((representation) =>
                  representation.role == RepresentationRole.original)
              .firstOrNull;
          if (original == null) {
            _upsert(object, object.sha256, ContentIndexStatus.skipped, '');
            skipped++;
          } else {
            final bitstream = database.bitstreamById(original.bitstreamId);
            final target = Directory(p.join(workspace.path, 'object-$index'));
            final materialized =
                await objectStore.materialize(bitstream, target);
            final file = File(p.join(
              target.path,
              'source${_extension(object.name)}',
            ));
            if (file.path != materialized.path) {
              await materialized.rename(file.path);
            }
            final sourceSha256 =
                (await sha256.bind(file.openRead()).single).toString();
            if (sourceSha256 != bitstream.sha256 ||
                sourceSha256 != object.sha256) {
              throw const FileSystemException(
                  'Original bitstream does not match content SHA-256');
            }
            if (isCancelled()) {
              cancelled = true;
              break;
            }
            final previous = database.contentIndexFor(object.id);
            if (!force && previous?.sourceSha256 == sourceSha256) {
              unchanged++;
            } else {
              final extracted = await _extractor(
                file,
                name: object.name,
                maxFileBytes: maxFileBytes,
              );
              if (isCancelled()) {
                cancelled = true;
                break;
              }
              if (extracted == null || extracted.text.trim().isEmpty) {
                _upsert(object, sourceSha256, ContentIndexStatus.skipped, '');
                skipped++;
              } else {
                _upsert(object, sourceSha256, ContentIndexStatus.indexed,
                    extracted.text);
                indexed++;
              }
            }
          }
        } catch (error) {
          if (isCancelled()) {
            cancelled = true;
            break;
          }
          final sourceSha256 = database
                  .representationsForContent(object.id)
                  .where((representation) =>
                      representation.role == RepresentationRole.original)
                  .firstOrNull
                  ?.sourceSha256 ??
              object.sha256;
          _upsert(object, sourceSha256, ContentIndexStatus.failed, '');
          failures.add((contentId: object.id, error: error.toString()));
          lastError = error.toString();
          failed++;
        }
        done++;
        emit(object.id, lastError);
      }
    } finally {
      try {
        await workspace?.delete(recursive: true);
      } catch (_) {}
    }
    cancelled = cancelled || isCancelled();
    emit(null);
    return ContentIndexRun(
      startedAt: startedAt,
      finishedAt: DateTime.now().toUtc(),
      total: content.length,
      done: done,
      indexed: indexed,
      unchanged: unchanged,
      skipped: skipped,
      failed: failed,
      cancelled: cancelled,
      failures: List.unmodifiable(failures),
    );
  }

  void _upsert(
    ContentObject object,
    String sourceSha256,
    ContentIndexStatus status,
    String text,
  ) {
    database.upsertContentIndex(ContentIndexEntry(
      contentId: object.id,
      text: text,
      sourceSha256: sourceSha256,
      extractor: extractorName,
      status: status,
      updatedAt: DateTime.now().toUtc(),
    ));
  }

  static String _extension(String name) {
    final extension = p.extension(name);
    return RegExp(r'^\.[^/\\\x00]+$').hasMatch(extension) ? extension : '';
  }
}
