import 'package:flutter/material.dart';

import '../../core/files/archive_mount_service.dart';
import '../../core/files/system_open_service.dart';
import '../../core/theme/theme_extension.dart';

class ArchiveMountsDialog extends StatefulWidget {
  const ArchiveMountsDialog({super.key});

  @override
  State<ArchiveMountsDialog> createState() => _ArchiveMountsDialogState();
}

class _ArchiveMountsDialogState extends State<ArchiveMountsDialog> {
  String? error;
  final _pathCtrl = TextEditingController();
  final _pwCtrl = TextEditingController();
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    ArchiveMountService.onStatus = (path, err) {
      if (!mounted) return;
      setState(() => error = err);
    };
  }

  @override
  void dispose() {
    ArchiveMountService.onStatus = null;
    _pathCtrl.dispose();
    _pwCtrl.dispose();
    super.dispose();
  }

  Future<void> _mount() async {
    final path = _pathCtrl.text.trim();
    if (path.isEmpty) {
      setState(() => error = '请输入归档路径');
      return;
    }
    setState(() {
      _busy = true;
      error = null;
    });
    try {
      await ArchiveMountService.mount(
        path,
        password: _pwCtrl.text.isEmpty ? null : _pwCtrl.text,
      );
      _pathCtrl.clear();
      _pwCtrl.clear();
    } catch (e) {
      error = '$e';
    }
    if (mounted) setState(() => _busy = false);
  }

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    final mounts = ArchiveMountService.mounted;
    return AlertDialog(
      backgroundColor: a7.panel,
      title: const Text('归档挂载管理'),
      content: SizedBox(
        width: 760,
        height: 480,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (error != null)
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(8),
                color: a7.redSoft,
                child: Text(error!, style: TextStyle(color: a7.red)),
              ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _pathCtrl,
                    decoration: const InputDecoration(
                      isDense: true,
                      hintText: '归档路径（ZIP / 7z / TAR 系 / WIM）',
                    ),
                    style: TextStyle(fontSize: 12, color: a7.t1),
                  ),
                ),
                const SizedBox(width: 8),
                SizedBox(
                  width: 140,
                  child: TextField(
                    controller: _pwCtrl,
                    obscureText: true,
                    decoration: const InputDecoration(
                      isDense: true,
                      hintText: '密码（如加密）',
                    ),
                    style: TextStyle(fontSize: 12, color: a7.t1),
                  ),
                ),
                const SizedBox(width: 8),
                FilledButton(
                  onPressed: _busy ? null : _mount,
                  child: Text(_busy ? '挂载中…' : '挂载'),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              'ZIP 为 fuse-zip 内核级实时写回；7z/TAR/WIM 为工作区模式：'
              '修改后防抖 2.5s 整包写回（写回前自动备份进版本仓库）。',
              style: TextStyle(fontSize: 10.5, height: 1.5, color: a7.t4),
            ),
            const SizedBox(height: 10),
            Expanded(
              child: mounts.isEmpty
                  ? const Center(child: Text('当前没有已挂载归档'))
                  : ListView.separated(
                      itemCount: mounts.length,
                      separatorBuilder: (_, __) =>
                          Divider(height: 1, color: a7.line2),
                      itemBuilder: (_, index) {
                        final mount = mounts[index];
                        final err =
                            ArchiveMountService.errorOf(mount.archivePath);
                        return ListTile(
                          leading: Icon(
                            mount.mode == 'fuse'
                                ? Icons.folder_special_outlined
                                : Icons.sync_outlined,
                            color: err != null ? a7.red : a7.green,
                          ),
                          title: Text(mount.archivePath.split('/').last),
                          subtitle: Text(
                            '${mount.mode == 'fuse' ? 'FUSE 内核级' : '工作区·防抖写回'}'
                            ' · ${mount.mountPath}'
                            '${err != null ? '\n$err' : ''}',
                            maxLines: 3,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 10.5,
                              color: err != null ? a7.red : a7.t3,
                            ),
                          ),
                          isThreeLine: err != null,
                          trailing: Wrap(
                            children: [
                              IconButton(
                                tooltip: '在文件管理器中打开',
                                onPressed: () =>
                                    SystemOpenService.open(mount.mountPath),
                                icon: const Icon(Icons.open_in_new),
                              ),
                              IconButton(
                                tooltip: '卸载',
                                onPressed: () async {
                                  try {
                                    await ArchiveMountService.unmount(
                                      mount.archivePath,
                                    );
                                    if (mounted) setState(() {});
                                  } catch (e) {
                                    if (mounted) setState(() => error = '$e');
                                  }
                                },
                                icon: const Icon(Icons.eject),
                              ),
                            ],
                          ),
                        );
                      },
                    ),
            ),
          ],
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
}