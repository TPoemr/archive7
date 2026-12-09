import 'package:flutter/material.dart';

import '../../core/files/file_operations.dart';
import '../../core/theme/theme_extension.dart';

class BatchRenameDialog extends StatefulWidget {
  final List<String> paths;

  const BatchRenameDialog({super.key, required this.paths});

  @override
  State<BatchRenameDialog> createState() => _BatchRenameDialogState();
}

class _BatchRenameDialogState extends State<BatchRenameDialog> {
  final find = TextEditingController();
  final replace = TextEditingController();
  final prefix = TextEditingController();
  final start = TextEditingController(text: '1');
  final padding = TextEditingController(text: '3');
  bool sequential = false;

  BatchRenameConfig get config => BatchRenameConfig(
        find: find.text,
        replace: replace.text,
        prefix: prefix.text,
        sequential: sequential,
        start: int.tryParse(start.text) ?? 1,
        padding: (int.tryParse(padding.text) ?? 3).clamp(1, 10),
      );

  @override
  void initState() {
    super.initState();
    for (final controller in [find, replace, prefix, start, padding]) {
      controller.addListener(() => setState(() {}));
    }
  }

  @override
  void dispose() {
    for (final controller in [find, replace, prefix, start, padding]) {
      controller.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    final preview = [
      for (var i = 0; i < widget.paths.length; i++)
        (
          old: widget.paths[i].replaceAll('\\', '/').split('/').last,
          newName: config.targetFor(widget.paths[i], i),
        ),
    ];
    final duplicates = <String>{};
    final seen = <String>{};
    for (final item in preview) {
      if (!seen.add(item.newName)) duplicates.add(item.newName);
    }
    return AlertDialog(
      backgroundColor: a7.panel,
      title: Text('批量重命名 ${widget.paths.length} 项'),
      content: SizedBox(
        width: 680,
        height: 520,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: 260,
              child: SingleChildScrollView(
                child: Column(
                  children: [
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('按序号重命名'),
                      value: sequential,
                      onChanged: (value) => setState(() => sequential = value),
                    ),
                    if (!sequential) ...[
                      _field(find, '查找文本'),
                      const SizedBox(height: 10),
                      _field(replace, '替换为'),
                    ],
                    const SizedBox(height: 10),
                    _field(prefix, '名称前缀'),
                    if (sequential) ...[
                      const SizedBox(height: 10),
                      Row(
                        children: [
                          Expanded(child: _field(start, '起始序号')),
                          const SizedBox(width: 8),
                          Expanded(child: _field(padding, '位数')),
                        ],
                      ),
                    ],
                    const SizedBox(height: 14),
                    if (duplicates.isNotEmpty)
                      Text(
                        '存在重复名称：${duplicates.join('、')}',
                        style: TextStyle(color: a7.red, fontSize: 11),
                      ),
                  ],
                ),
              ),
            ),
            const SizedBox(width: 18),
            Expanded(
              child: Container(
                decoration: BoxDecoration(
                  color: a7.panel2,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: a7.line),
                ),
                child: ListView.separated(
                  padding: const EdgeInsets.all(10),
                  itemCount: preview.length,
                  separatorBuilder: (_, __) =>
                      Divider(height: 1, color: a7.line2),
                  itemBuilder: (_, index) {
                    final item = preview[index];
                    return ListTile(
                      dense: true,
                      title: Text(
                        item.old,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: Text(
                        item.newName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: duplicates.contains(item.newName)
                              ? a7.red
                              : a7.green,
                        ),
                      ),
                    );
                  },
                ),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed:
              duplicates.isEmpty ? () => Navigator.pop(context, config) : null,
          child: const Text('应用重命名'),
        ),
      ],
    );
  }

  Widget _field(TextEditingController controller, String label) {
    return TextField(
      controller: controller,
      decoration: InputDecoration(
        labelText: label,
        isDense: true,
      ),
    );
  }
}
