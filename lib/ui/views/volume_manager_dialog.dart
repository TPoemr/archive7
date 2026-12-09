import 'package:flutter/material.dart';

import '../../core/files/system_open_service.dart';
import '../../core/files/volume_service.dart';
import '../../core/theme/theme_extension.dart';

class VolumeManagerDialog extends StatefulWidget {
  const VolumeManagerDialog({
    super.key,
    this.onOpenInApp,
    this.loader,
  });

  /// 用户在应用内打开挂载点；由调用方负责跳转到浏览页。
  final ValueChanged<String>? onOpenInApp;

  /// 测试缝：替换真实的 `lsblk` 枚举。
  final Future<List<VolumeInfo>> Function()? loader;

  @override
  State<VolumeManagerDialog> createState() => _VolumeManagerDialogState();
}

class _VolumeManagerDialogState extends State<VolumeManagerDialog> {
  List<VolumeInfo>? volumes;
  String? error;
  bool busy = false;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<void> _refresh() async {
    final items = await (widget.loader ?? VolumeService.list)();
    if (mounted) setState(() => volumes = items);
  }

  Future<void> _toggle(VolumeInfo volume) async {
    setState(() {
      busy = true;
      error = null;
    });
    try {
      if (volume.mounted) {
        await VolumeService.unmount(volume.device);
      } else {
        await VolumeService.mount(volume.device);
      }
      await _refresh();
    } catch (e) {
      if (mounted) setState(() => error = '$e');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    return AlertDialog(
      backgroundColor: a7.panel,
      title: const Text('挂载设备管理'),
      content: SizedBox(
        width: 760,
        height: 480,
        child: Column(
          children: [
            if (error != null)
              Container(
                width: double.infinity,
                margin: const EdgeInsets.only(bottom: 8),
                padding: const EdgeInsets.all(8),
                color: a7.redSoft,
                child: Text(error!, style: TextStyle(color: a7.red)),
              ),
            Expanded(
              child: volumes == null
                  ? const Center(child: CircularProgressIndicator())
                  : ListView.separated(
                      itemCount: volumes!.length,
                      separatorBuilder: (_, __) =>
                          Divider(height: 1, color: a7.line2),
                      itemBuilder: (_, index) {
                        final volume = volumes![index];
                        return ListTile(
                          leading: Icon(
                            volume.removable
                                ? Icons.usb
                                : Icons.storage_outlined,
                            color: volume.mounted ? a7.green : a7.t4,
                          ),
                          title: Text(
                            volume.label?.isNotEmpty == true
                                ? volume.label!
                                : volume.device,
                          ),
                          subtitle: Text(
                            '${volume.device} · ${volume.fsType ?? '未知'}'
                            '${volume.mounted ? '\n${volume.mountPoint}' : ''}',
                          ),
                          isThreeLine: volume.mounted,
                          trailing: Wrap(
                            spacing: 4,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              if (volume.mounted)
                                for (final mp in volume.mountPoint == null
                                    ? const <String>[]
                                    : [volume.mountPoint!])
                                  IconButton(
                                    tooltip: '在应用中打开：$mp',
                                    icon: const Icon(Icons.folder_open),
                                    color: a7.brand,
                                    onPressed: () {
                                      Navigator.pop(context);
                                      widget.onOpenInApp?.call(mp);
                                    },
                                  ),
                              if (volume.mounted)
                                for (final mp in volume.mountPoint == null
                                    ? const <String>[]
                                    : [volume.mountPoint!])
                                  IconButton(
                                    tooltip: '在文件管理器中打开：$mp',
                                    icon: const Icon(Icons.open_in_new),
                                    color: a7.t2,
                                    onPressed: () => SystemOpenService.open(mp),
                                  ),
                              FilledButton(
                                onPressed: busy ? null : () => _toggle(volume),
                                child: Text(volume.mounted ? '卸载' : '挂载'),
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
          onPressed: busy ? null : _refresh,
          child: const Text('刷新'),
        ),
        TextButton(
          onPressed: busy ? null : () => Navigator.pop(context),
          child: const Text('关闭'),
        ),
      ],
    );
  }
}
