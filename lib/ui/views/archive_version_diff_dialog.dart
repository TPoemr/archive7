import 'package:flutter/material.dart';

import '../../core/files/archive_version_diff_service.dart';
import '../../core/state/app_state.dart';
import '../../core/theme/theme_extension.dart';
import '../icons/a7_icons.dart';

class ArchiveVersionDiffDialog extends StatefulWidget {
  const ArchiveVersionDiffDialog({
    super.key,
    required this.currentPath,
    required this.previousPath,
    required this.versionLabel,
    this.password,
  });

  final String currentPath;
  final String previousPath;
  final String versionLabel;
  final String? password;

  @override
  State<ArchiveVersionDiffDialog> createState() =>
      _ArchiveVersionDiffDialogState();
}

class _ArchiveVersionDiffDialogState extends State<ArchiveVersionDiffDialog> {
  late Future<ArchiveContentDiff> _future;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  void _reload() {
    _future = ArchiveVersionDiffService.compare(
      currentPath: widget.currentPath,
      previousPath: widget.previousPath,
      password: widget.password,
    );
  }

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    return AlertDialog(
      backgroundColor: a7.panel,
      title: Row(
        children: [
          A7Icon(A7Icons.trend, size: 17, color: a7.brand),
          const SizedBox(width: 8),
          Expanded(child: Text('内容差异 · ${widget.versionLabel}')),
        ],
      ),
      content: SizedBox(
        width: 760,
        height: 520,
        child: FutureBuilder<ArchiveContentDiff>(
          future: _future,
          builder: (context, snap) {
            if (snap.connectionState == ConnectionState.waiting) {
              return const Center(
                child: SizedBox(
                  width: 24,
                  height: 24,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              );
            }
            if (snap.hasError) {
              return Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Text(
                    '${snap.error}',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: a7.amber),
                  ),
                  const SizedBox(height: 12),
                  FilledButton(
                    onPressed: () => setState(_reload),
                    child: const Text('重试'),
                  ),
                ],
              );
            }
            final diff = snap.data!;
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: a7.panel2,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: a7.line),
                  ),
                  child: Wrap(
                    spacing: 18,
                    runSpacing: 8,
                    children: [
                      _summary('新增', diff.addedCount, a7.green),
                      _summary('删除', diff.removedCount, a7.red),
                      _summary('修改', diff.modifiedCount, a7.amber),
                      _summary('无法确认', diff.uncertainCount, a7.t3),
                      Text(
                        '${diff.beforeCount} 条 · '
                        '${AppState.fmtBytes(diff.beforeBytes)}  →  '
                        '${diff.afterCount} 条 · '
                        '${AppState.fmtBytes(diff.afterBytes)}',
                        style: TextStyle(
                          fontSize: 11,
                          color: a7.t3,
                          fontFamily: 'Inter',
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 12),
                if (diff.changes.isEmpty)
                  Expanded(
                    child: Center(
                      child: Text(
                        '条目路径、大小和 CRC 均未发现差异。',
                        style: TextStyle(color: a7.t3),
                      ),
                    ),
                  )
                else
                  Expanded(
                    child: ListView.separated(
                      itemCount: diff.changes.length,
                      separatorBuilder: (_, __) =>
                          Divider(height: 1, color: a7.line2),
                      itemBuilder: (context, index) {
                        final change = diff.changes[index];
                        final (label, color) = switch (change.kind) {
                          ArchiveEntryChangeKind.added => ('新增', a7.green),
                          ArchiveEntryChangeKind.removed => ('删除', a7.red),
                          ArchiveEntryChangeKind.modified => ('修改', a7.amber),
                          ArchiveEntryChangeKind.uncertain => ('无法确认', a7.t3),
                        };
                        final before = change.before;
                        final after = change.after;
                        return Padding(
                          padding: const EdgeInsets.symmetric(vertical: 7),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              SizedBox(
                                width: 64,
                                child: Text(
                                  label,
                                  style: TextStyle(
                                    color: color,
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                              ),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      change.path,
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        color: a7.t2,
                                        fontFamily: 'JetBrains Mono',
                                      ),
                                    ),
                                    if (before != null || after != null)
                                      Text(
                                        '${before == null ? '—' : '${before.size} B / ${before.crc ?? "—"}'}'
                                        '  →  '
                                        '${after == null ? '—' : '${after.size} B / ${after.crc ?? "—"}'}',
                                        style: TextStyle(
                                          fontSize: 10,
                                          color: a7.t4,
                                          fontFamily: 'JetBrains Mono',
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        );
                      },
                    ),
                  ),
                const SizedBox(height: 8),
                Text(
                  '比较依据：条目路径、大小、CRC。缺失 CRC 且大小相同的条目标为“无法确认”。',
                  style: TextStyle(fontSize: 10, color: a7.t4),
                ),
              ],
            );
          },
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('关闭'),
        ),
      ],
    );
  }

  Widget _summary(String label, int value, Color color) {
    return Text(
      '$label $value',
      style: TextStyle(
        fontSize: 11.5,
        fontWeight: FontWeight.w700,
        color: color,
        fontFamily: 'Inter',
      ),
    );
  }
}
