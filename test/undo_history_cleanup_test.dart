import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:archive7/core/files/file_undo_history.dart';
import 'package:archive7/core/state/app_paths.dart';

void main() {
  late Directory tmp;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('a7_undo_cleanup_');
    AppPaths.overrideDataDir = tmp.path;
  });

  tearDown(() {
    AppPaths.overrideDataDir = null;
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  FileUndoEntry entry(
    String label, {
    DateTime? createdAt,
    Future<void> Function()? dispose,
  }) {
    return FileUndoEntry(
      label: label,
      undo: () async {},
      redo: () async {},
      dispose: dispose,
      createdAt: createdAt,
      persisted: {
        'label': label,
        if (createdAt != null) 'createdAt': createdAt.toIso8601String(),
      },
    );
  }

  test('枚举事务、单条删除释放快照并经重启读回', () async {
    final history = FileUndoHistory();
    var disposed = 0;
    history.record(entry(
      '旧事务',
      createdAt: DateTime.now().subtract(const Duration(days: 1)),
      dispose: () async => disposed++,
    ));
    history.record(entry('新事务', createdAt: DateTime.now()));

    expect(history.undoEntries.length, 2);
    expect(history.undoEntries.last.label, '新事务');
    expect(history.undoEntries.last.createdAt, isNotNull);

    await history.removeUndoAt(0);
    expect(history.undoEntries.length, 1);
    expect(history.undoEntries.single.label, '新事务');
    expect(disposed, 1);

    final reopened = FileUndoHistory();
    await reopened.loadPersistent();
    expect(reopened.undoEntries.length, 1);
    expect(reopened.undoEntries.single.label, '新事务');
    expect(reopened.undoEntries.single.createdAt, isNotNull);
  });

  test('按数量清理只保留最近 N 条', () async {
    final history = FileUndoHistory();
    for (var i = 0; i < 5; i++) {
      history.record(entry('事务$i', createdAt: DateTime.now()));
    }
    final removed = await history.prune(keepLast: 2);
    expect(removed, 3);
    expect(history.undoEntries.map((e) => e.label), ['事务3', '事务4']);
  });

  test('按时间清理丢弃旧条目，保守保留无时间戳的旧条目', () async {
    final history = FileUndoHistory();
    history.record(entry(
      '过期',
      createdAt: DateTime.now().subtract(const Duration(days: 10)),
    ));
    history.record(entry('新鲜', createdAt: DateTime.now()));
    history.record(entry('旧版本无时间戳'));

    final removed = await history.prune(maxAge: const Duration(days: 7));
    expect(removed, 1);
    expect(history.undoEntries.map((e) => e.label), ['新鲜', '旧版本无时间戳']);
  });

  test('修改上限后立即裁剪历史', () async {
    final history = FileUndoHistory(maxEntries: 10);
    for (var i = 0; i < 8; i++) {
      history.record(entry('事务$i', createdAt: DateTime.now()));
    }
    history.maxEntries = 3;
    final removed = await history.trimToMaxEntries();
    expect(removed, 5);
    expect(history.undoEntries.length, 3);
    expect(history.undoEntries.first.label, '事务5');
  });

  test('条目时间戳写入 manifest 并可跨重启读回', () async {
    final history = FileUndoHistory();
    final created = DateTime.now();
    history.record(entry('带时间戳', createdAt: created));
    await Future<void>.delayed(const Duration(milliseconds: 100));

    final manifest = File('${AppPaths.ensureDataDir()}/file-undo/history.json');
    expect(manifest.existsSync(), isTrue);
    expect(await manifest.readAsString(), contains(created.toIso8601String()));

    final reopened = FileUndoHistory();
    await reopened.loadPersistent();
    expect(reopened.undoEntries.length, 1);
    expect(reopened.undoEntries.single.label, '带时间戳');
    expect(reopened.undoEntries.single.createdAt, isNotNull);
  });
}
