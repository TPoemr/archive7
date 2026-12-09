import 'dart:convert';

import 'package:flutter/material.dart';

import '../../core/files/file_permission_service.dart';
import '../../core/theme/theme_extension.dart';

class FilePermissionsDialog extends StatefulWidget {
  final List<String> paths;

  const FilePermissionsDialog({super.key, required this.paths});

  @override
  State<FilePermissionsDialog> createState() => _FilePermissionsDialogState();
}

class _FilePermissionsDialogState extends State<FilePermissionsDialog> {
  late final Future<List<FilePermissionSnapshot>> _future =
      Future.wait(widget.paths.map(FilePermissionService.inspect));
  final mode = TextEditingController();
  final owner = TextEditingController();
  final group = TextEditingController();
  final acl = TextEditingController();
  final xattrs = TextEditingController();
  bool saving = false;
  String? error;

  @override
  void initState() {
    super.initState();
    _future.then((items) {
      if (!mounted || items.isEmpty) return;
      mode.text = items.first.mode;
      owner.text = items.first.owner;
      group.text = items.first.group;
      acl.text = items.first.acl;
      xattrs.text = items.first.xattrs.entries
          .map((entry) => '${entry.key}=${entry.value}')
          .join('\n');
      setState(() {});
    });
  }

  @override
  void dispose() {
    mode.dispose();
    owner.dispose();
    group.dispose();
    acl.dispose();
    xattrs.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    setState(() {
      saving = true;
      error = null;
    });
    try {
      final attrs = <String, String>{};
      for (final line in const LineSplitter().convert(xattrs.text)) {
        final index = line.indexOf('=');
        if (index <= 0) continue;
        attrs[line.substring(0, index).trim()] =
            line.substring(index + 1).trim();
      }
      await FilePermissionService.apply(
        paths: widget.paths,
        mode: mode.text,
        owner: owner.text,
        group: group.text,
        acl: widget.paths.length == 1 ? acl.text : null,
        xattrs: attrs,
      );
      if (mounted) Navigator.pop(context, true);
    } catch (e) {
      if (mounted) {
        setState(() {
          saving = false;
          error = '$e';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    return AlertDialog(
      backgroundColor: a7.panel,
      title: Text('权限与元数据 · ${widget.paths.length} 项'),
      content: SizedBox(
        width: 720,
        height: 620,
        child: FutureBuilder<List<FilePermissionSnapshot>>(
          future: _future,
          builder: (context, snapshot) {
            if (snapshot.connectionState != ConnectionState.done) {
              return const Center(child: CircularProgressIndicator());
            }
            if (snapshot.hasError) {
              return Center(
                child: Text(
                  '${snapshot.error}',
                  style: TextStyle(color: a7.red),
                ),
              );
            }
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(child: _field(mode, '权限模式，例如 750')),
                    const SizedBox(width: 8),
                    Expanded(child: _field(owner, '所有者')),
                    const SizedBox(width: 8),
                    Expanded(child: _field(group, '用户组')),
                  ],
                ),
                const SizedBox(height: 12),
                Expanded(
                  child: Row(
                    children: [
                      Expanded(
                        child: _multiline(
                          acl,
                          'ACL（仅单项编辑）',
                          widget.paths.length == 1,
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: _multiline(
                          xattrs,
                          '扩展属性 user.*，每行 key=value',
                          true,
                        ),
                      ),
                    ],
                  ),
                ),
                if (error != null) ...[
                  const SizedBox(height: 8),
                  Text(error!, style: TextStyle(color: a7.red, fontSize: 11)),
                ],
              ],
            );
          },
        ),
      ),
      actions: [
        TextButton(
          onPressed: saving ? null : () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: saving ? null : _save,
          child: Text(saving ? '正在应用…' : '应用权限'),
        ),
      ],
    );
  }

  Widget _field(TextEditingController controller, String label) {
    return TextField(
      controller: controller,
      decoration: InputDecoration(labelText: label, isDense: true),
    );
  }

  Widget _multiline(
    TextEditingController controller,
    String label,
    bool enabled,
  ) {
    return TextField(
      controller: controller,
      enabled: enabled,
      expands: true,
      maxLines: null,
      minLines: null,
      textAlignVertical: TextAlignVertical.top,
      style: const TextStyle(fontFamily: 'JetBrains Mono', fontSize: 11),
      decoration: InputDecoration(
        labelText: label,
        alignLabelWithHint: true,
        border: const OutlineInputBorder(),
      ),
    );
  }
}
