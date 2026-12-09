import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'archive_database.dart';
import 'archive_models.dart';
import 'archive_object_store.dart';
import 'archive_support.dart';

class ArchiveMaintenanceCancelledException implements Exception {
  const ArchiveMaintenanceCancelledException();

  @override
  String toString() => 'Archive maintenance cancelled';
}

class ArchiveMaintenanceService {
  ArchiveMaintenanceService({
    required this.root,
    required this.database,
    required this.objects,
    required this.actor,
    required this.appendAudit,
  });

  final Directory root;
  final ArchiveDatabase database;
  final ArchiveObjectStore objects;
  final String Function() actor;
  final void Function(
    String action,
    String subjectType,
    String subjectId,
    Map<String, Object?> payload,
  ) appendAudit;

  Future<ArchiveMaintenanceStatus> status() async {
    final interval =
        int.tryParse(database.getSetting('fixity.intervalDays') ?? '') ?? 30;
    final next = int.tryParse(database.getSetting('fixity.nextDueAt') ?? '');
    return ArchiveMaintenanceStatus(
      intervalDays: interval,
      nextDueAt: next == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(next, isUtc: true),
      replicas: database.replicas(),
      lastRun: database.latestFixityRun(),
      activeRun: database.activeFixityRun(),
    );
  }

  Future<void> configureSchedule(int days) async {
    if (days < 1 || days > 3650) {
      throw const FormatException('Fixity interval must be 1..3650 days');
    }
    database.setSetting('fixity.intervalDays', '$days');
    database.setSetting(
        'fixity.nextDueAt', '${_nextDue(days).millisecondsSinceEpoch}');
    appendAudit('fixity.schedule', 'organization', 'local', {'days': days});
  }

  Future<ArchiveFixityRun?> runDueFixity() async {
    final status = await this.status();
    if (status.activeRun != null) {
      return runFixity(resumeRunId: status.activeRun!.id);
    }
    final due = status.nextDueAt;
    if (due == null || due.isAfter(DateTime.now())) return null;
    return runFixity();
  }

  Future<ArchiveFixityRun> runFixity({
    bool force = false,
    int limit = 1000,
    String? resumeRunId,
    bool Function()? shouldCancel,
    void Function(int done, int total)? onProgress,
  }) async {
    if (limit < 1 || limit > 100000) {
      throw const FormatException('Fixity limit must be 1..100000');
    }
    final existing = resumeRunId == null
        ? database.activeFixityRun()
        : database.fixityRunById(resumeRunId);
    if (existing != null && existing.status != ArchiveJobStatus.running) {
      throw StateError('Fixity run is not resumable');
    }
    final run = existing ?? database.createFixityRun(newArchiveId('fixity'));
    final priorFindings = database.fixityFindingsForRun(run.id);
    final completed =
        priorFindings.map((finding) => finding.bitstreamId).toSet();
    final pending = database
        .allBitstreams()
        .where((bitstream) => !completed.contains(bitstream.id))
        .take(limit)
        .toList(growable: false);
    final total = run.total > 0 ? run.total : database.allBitstreams().length;
    var checked = priorFindings.length;
    var damaged = priorFindings
        .where((finding) =>
            finding.status != ArchiveFixityFindingStatus.ok &&
            finding.status != ArchiveFixityFindingStatus.repaired)
        .length;
    var repaired = priorFindings
        .where(
            (finding) => finding.status == ArchiveFixityFindingStatus.repaired)
        .length;
    var failed = priorFindings
        .where((finding) =>
            finding.status == ArchiveFixityFindingStatus.unrepaired)
        .length;
    var cancelled = false;
    appendAudit('fixity.start', 'fixity', run.id, {
      'resumed': existing != null,
      'pending': pending.length,
      'force': force,
    });
    try {
      for (final bitstream in pending) {
        if (shouldCancel?.call() ?? false) {
          cancelled = true;
          break;
        }
        final healthy = await objects.verify(bitstream);
        ArchiveFixityFindingStatus status;
        var detail = healthy ? 'SHA-256 and size verified' : '';
        if (healthy) {
          status = ArchiveFixityFindingStatus.ok;
        } else {
          damaged++;
          final repair = await _repair(bitstream);
          status = repair.$1;
          detail = repair.$2;
          if (status == ArchiveFixityFindingStatus.repaired) {
            repaired++;
          } else {
            failed++;
          }
        }
        database.insertFixityFinding(ArchiveFixityFinding(
          id: newArchiveId('fixity-finding'),
          runId: run.id,
          bitstreamId: bitstream.id,
          status: status,
          detail: detail,
          checkedAt: DateTime.now().toUtc(),
        ));
        checked++;
        final updated = ArchiveFixityRun(
          id: run.id,
          status: ArchiveJobStatus.running,
          startedAt: run.startedAt,
          total: total,
          checked: checked,
          damaged: damaged,
          repaired: repaired,
          failed: failed,
        );
        database.updateFixityRun(updated);
        onProgress?.call(checked, total);
      }
      final hasRemaining = checked < total;
      final finished = cancelled
          ? ArchiveJobStatus.cancelled
          : hasRemaining
              ? ArchiveJobStatus.running
              : (failed > 0
                  ? ArchiveJobStatus.failed
                  : ArchiveJobStatus.completed);
      final result = ArchiveFixityRun(
        id: run.id,
        status: finished,
        startedAt: run.startedAt,
        finishedAt: hasRemaining || cancelled ? null : DateTime.now().toUtc(),
        total: total,
        checked: checked,
        damaged: damaged,
        repaired: repaired,
        failed: failed,
      );
      database.updateFixityRun(result);
      if (!cancelled && !hasRemaining) {
        final days =
            int.tryParse(database.getSetting('fixity.intervalDays') ?? '') ??
                30;
        database.setSetting(
            'fixity.nextDueAt', '${_nextDue(days).millisecondsSinceEpoch}');
      }
      appendAudit('fixity.finish', 'fixity', run.id, {
        'status': finished.name,
        'checked': checked,
        'damaged': damaged,
        'repaired': repaired,
        'failed': failed,
      });
      return result;
    } catch (error) {
      database.updateFixityRun(ArchiveFixityRun(
        id: run.id,
        status: ArchiveJobStatus.failed,
        startedAt: run.startedAt,
        finishedAt: DateTime.now().toUtc(),
        total: total,
        checked: checked,
        damaged: damaged,
        repaired: repaired,
        failed: failed + 1,
        error: error.toString(),
      ));
      appendAudit(
          'fixity.failed', 'fixity', run.id, {'error': error.toString()});
      rethrow;
    }
  }

  Future<void> addReplica(String name, Directory replicaRoot) async {
    final normalizedName = name.trim();
    if (normalizedName.isEmpty) {
      throw const FormatException('Replica name is required');
    }
    final primary = p.normalize(root.absolute.path);
    final replica = p.normalize(replicaRoot.absolute.path);
    if (p.equals(primary, replica) || p.isWithin(primary, replica)) {
      throw const FormatException('Replica must be outside the archive root');
    }
    if (database.replicas().any((item) => p.equals(
        p.normalize(item.rootPath), p.normalize(replicaRoot.absolute.path)))) {
      throw const FormatException('Replica path is already configured');
    }
    await replicaRoot.create(recursive: true);
    database.insertReplica(ArchiveReplica(
      id: newArchiveId('replica'),
      name: normalizedName,
      rootPath: replicaRoot.absolute.path,
      enabled: true,
      createdAt: DateTime.now().toUtc(),
    ));
    appendAudit('replica.add', 'replica', normalizedName, {'path': replica});
    await replicatePending();
  }

  Future<void> setReplicaEnabled(String id, bool enabled) async {
    database.setReplicaEnabled(id, enabled);
    appendAudit('replica.toggle', 'replica', id, {'enabled': enabled});
    if (enabled) await replicatePending();
  }

  Future<void> removeReplica(String id) async {
    database.deleteReplica(id);
    appendAudit('replica.remove', 'replica', id, const {});
  }

  Future<void> replicatePending({
    bool Function()? shouldCancel,
    void Function(int done, int total)? onProgress,
  }) async {
    final replicas = database.replicas().where((item) => item.enabled).toList();
    if (replicas.isEmpty) return;
    final bitstreams = database.allBitstreams();
    var done = 0;
    for (final replica in replicas) {
      final store = ArchiveObjectStore(Directory(replica.rootPath));
      for (final bitstream in bitstreams) {
        if (shouldCancel?.call() ?? false) {
          throw const ArchiveMaintenanceCancelledException();
        }
        if (await store.verify(bitstream)) {
          done++;
          onProgress?.call(done, bitstreams.length * replicas.length);
          continue;
        }
        if (!await objects.verify(bitstream)) {
          throw StateError(
              'Primary CAS object is not verified: ${bitstream.sha256}');
        }
        await store.put(objects.fileFor(bitstream));
        if (!await store.verify(bitstream)) {
          throw StateError('Replica verification failed: ${bitstream.sha256}');
        }
        done++;
        onProgress?.call(done, bitstreams.length * replicas.length);
      }
    }
    appendAudit('replica.sync', 'organization', 'local', {
      'replicas': replicas.length,
      'objects': bitstreams.length,
    });
  }

  Future<(ArchiveFixityFindingStatus, String)> _repair(
      Bitstream bitstream) async {
    final source = objects.fileFor(bitstream);
    if (await source.exists()) {
      final quarantine = File(pathWithin(
        Directory(p.join(root.path, 'quarantine', 'objects')),
        '${bitstream.sha256}-${DateTime.now().microsecondsSinceEpoch}',
      ));
      await quarantine.parent.create(recursive: true);
      await source.rename(quarantine.path);
      appendAudit('fixity.quarantine', 'bitstream', bitstream.id,
          {'sha256': bitstream.sha256, 'path': quarantine.path});
    }
    for (final replica in database.replicas().where((item) => item.enabled)) {
      final store = ArchiveObjectStore(Directory(replica.rootPath));
      if (!await store.verify(bitstream)) continue;
      final temporary = File(p.join(
        objects.objectsDirectory.path,
        '.${newArchiveId('repair')}',
      ));
      try {
        await copyFileStream(store.fileFor(bitstream), temporary);
        final digest =
            (await sha256.bind(temporary.openRead()).single).toString();
        if (digest != bitstream.sha256 ||
            await temporary.length() != bitstream.size) {
          throw const FormatException('Replica hash changed while repairing');
        }
        await objects.fileFor(bitstream).parent.create(recursive: true);
        await temporary.rename(objects.fileFor(bitstream).path);
        await syncDirectory(objects.fileFor(bitstream).parent);
        if (!await objects.verify(bitstream)) {
          throw const FileSystemException(
              'Repaired object failed verification');
        }
        appendAudit('fixity.repair', 'bitstream', bitstream.id, {
          'sha256': bitstream.sha256,
          'replicaId': replica.id,
        });
        return (
          ArchiveFixityFindingStatus.repaired,
          'Repaired from verified replica ${replica.name}',
        );
      } catch (error) {
        if (await temporary.exists()) await temporary.delete();
        appendAudit('fixity.repair_failed', 'bitstream', bitstream.id,
            {'replicaId': replica.id, 'error': error.toString()});
      }
    }
    return (
      ArchiveFixityFindingStatus.unrepaired,
      'No verified replica contains the expected object',
    );
  }

  DateTime _nextDue(int days) =>
      DateTime.now().toUtc().add(Duration(days: days));
}
