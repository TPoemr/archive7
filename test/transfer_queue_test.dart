import 'dart:async';
import 'dart:io';

import 'package:archive7/core/files/file_operations.dart';
import 'package:archive7/core/files/file_undo_history.dart';
import 'package:archive7/core/files/transfer_queue.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('复制与移动按项完成并发布真实总进度', () async {
    final root = Directory.systemTemp.createTempSync('a7-transfer-queue-');
    addTearDown(() => root.deleteSync(recursive: true));
    final source = Directory('${root.path}/source')..createSync();
    final target = Directory('${root.path}/target')..createSync();
    final a = File('${source.path}/a.txt')..writeAsStringSync('a');
    final b = File('${source.path}/b.txt')..writeAsStringSync('b');
    var refreshes = 0;
    final queue = TransferQueue(onChanged: () async => refreshes++);
    addTearDown(queue.dispose);

    await queue.enqueue([a.path, b.path], target.path, move: false);

    expect(queue.jobs.map((job) => job.status),
        everyElement(TransferStatus.completed));
    expect(File('${target.path}/a.txt').readAsStringSync(), 'a');
    expect(File('${target.path}/b.txt').readAsStringSync(), 'b');
    expect(queue.progress, 1);
    expect(refreshes, 2);

    final moved = Directory('${root.path}/moved')..createSync();
    await queue.enqueue([a.path], moved.path, move: true);
    expect(a.existsSync(), isFalse);
    expect(File('${moved.path}/a.txt').readAsStringSync(), 'a');
  });

  test('单项失败不阻断后续项目并保留错误', () async {
    final root = Directory.systemTemp.createTempSync('a7-transfer-fail-');
    addTearDown(() => root.deleteSync(recursive: true));
    final source = Directory('${root.path}/source')..createSync();
    final target = Directory('${root.path}/target')..createSync();
    final good = File('${source.path}/good.txt')..writeAsStringSync('good');
    final queue = TransferQueue();
    addTearDown(queue.dispose);

    await queue.enqueue(
      ['${source.path}/missing.txt', good.path],
      target.path,
      move: false,
    );

    expect(queue.jobs.first.status, TransferStatus.failed);
    expect(queue.jobs.first.error, isNotEmpty);
    expect(queue.jobs.last.status, TransferStatus.completed);
    expect(File('${target.path}/good.txt').readAsStringSync(), 'good');
  });

  test('取消剩余项目只影响排队项，当前项完成后停止', () async {
    final root = Directory.systemTemp.createTempSync('a7-transfer-cancel-');
    addTearDown(() => root.deleteSync(recursive: true));
    final source = Directory('${root.path}/source')..createSync();
    final target = Directory('${root.path}/target')..createSync();
    final files = List.generate(
      3,
      (i) => File('${source.path}/$i.txt')..writeAsStringSync('$i'),
    );
    final gate = Completer<void>();
    final started = Completer<void>();
    var calls = 0;
    final queue = TransferQueue(
      executor: (source, destination,
          {required move, required conflictPolicy}) async {
        calls++;
        if (calls == 1) {
          started.complete();
          await gate.future;
        }
        return FileOperationResult(targets: [destination]);
      },
    );
    addTearDown(queue.dispose);

    final transfer = queue.enqueue(
        files.map((file) => file.path).toList(), target.path,
        move: false);
    await started.future;
    queue.cancelPending();
    gate.complete();
    await transfer;

    expect(calls, 1);
    expect(queue.jobs.map((job) => job.status), [
      TransferStatus.completed,
      TransferStatus.cancelled,
      TransferStatus.cancelled,
    ]);
    expect(queue.progress, 1);
  });

  test('撤销记录失败不会把已成功传输改标失败', () async {
    final root = Directory.systemTemp.createTempSync('a7-transfer-undo-');
    addTearDown(() => root.deleteSync(recursive: true));
    final source = File('${root.path}/source.txt')..writeAsStringSync('source');
    final target = Directory('${root.path}/target')..createSync();
    final queue = TransferQueue(undo: _FailingUndoHistory());
    addTearDown(queue.dispose);

    await queue.enqueue([source.path], target.path, move: false);

    expect(queue.jobs.single.status, TransferStatus.completed);
    expect(queue.jobs.single.undoError, isNotEmpty);
    expect(File('${target.path}/source.txt').readAsStringSync(), 'source');
  });

  test('执行部分失败会尽力回滚本次修改', () async {
    final root = Directory.systemTemp.createTempSync('a7-transfer-rollback-');
    addTearDown(() => root.deleteSync(recursive: true));
    final source = File('${root.path}/source.txt')..writeAsStringSync('source');
    final target = Directory('${root.path}/target')..createSync();
    final queue = TransferQueue(
      executor: (_, destination,
          {required move, required conflictPolicy}) async {
        File('$destination/source.txt').writeAsStringSync('partial');
        throw const FileSystemException('partial failure');
      },
    );
    addTearDown(queue.dispose);

    await queue.enqueue([source.path], target.path, move: false);

    expect(queue.jobs.single.status, TransferStatus.failed);
    expect(File('${target.path}/source.txt').existsSync(), isFalse);
    expect(source.readAsStringSync(), 'source');
  });
}

class _FailingUndoHistory extends FileUndoHistory {
  _FailingUndoHistory() : super(persist: false);

  @override
  Future<void> recordSnapshots({
    required String label,
    required FileSnapshotSet before,
    required List<String> affectedPaths,
  }) async {
    throw StateError('undo unavailable');
  }
}
