import 'package:flutter/material.dart';

import '../../core/files/archive_mount_service.dart';
import '../../core/files/volume_service.dart';
import '../../core/state/app_state.dart';
import '../../core/sync/sync_center_state.dart';
import '../../core/theme/theme_extension.dart';
import 'volume_manager_dialog.dart';

/// 统一的「打开位置」选择器。
///
/// 解决的问题：挂载盘入口原先藏在浏览页「更多」菜单里，用户挂载后找不到。
/// 这里把主目录、已挂载磁盘、已挂载归档放在同一个可发现的位置，
/// 并提供挂载设备管理入口。
///
/// 视觉语言与「制作启动盘」向导一致：左侧标识栏 + 右侧标题区 / 分隔线 /
/// 滚动内容 / 底部按钮行，卡片用 `panel2 + line` 的扁平双层，不使用发光描边。
class LocationPickerDialog extends StatefulWidget {
  const LocationPickerDialog({
    super.key,
    required this.onOpen,
    this.onManage,
    this.onSync,
    this.onOpenAllSync,
    this.syncFolders = const [],
    this.volumeLoader,
    this.archiveMountLoader,
  });

  final ValueChanged<String> onOpen;
  final VoidCallback? onManage;
  final VoidCallback? onSync;
  final VoidCallback? onOpenAllSync;
  final List<SyncFolder> syncFolders;

  /// 测试缝：避免单测读取真实 lsblk。
  final Future<List<VolumeInfo>> Function()? volumeLoader;
  final List<ArchiveMount> Function()? archiveMountLoader;

  @override
  State<LocationPickerDialog> createState() => _LocationPickerDialogState();
}

class _LocationPickerDialogState extends State<LocationPickerDialog> {
  List<VolumeInfo> _volumes = const [];
  List<ArchiveMount> _archives = const [];
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final volumes = await (widget.volumeLoader ?? VolumeService.list)();
      final archives =
          (widget.archiveMountLoader ?? () => ArchiveMountService.mounted)();
      if (!mounted) return;
      setState(() {
        _volumes = volumes;
        _archives = archives;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '$e';
        _loading = false;
      });
    }
  }

  void _open(String path) {
    Navigator.pop(context);
    widget.onOpen(path);
  }

  Future<void> _manage() async {
    final manage = widget.onManage;
    if (manage != null) {
      Navigator.pop(context);
      manage();
    } else {
      await showDialog<void>(
        context: context,
        builder: (_) => const VolumeManagerDialog(),
      );
      if (mounted) await _load();
    }
  }

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    // 只展示用户可进入的数据卷：隐藏根分区 /boot /EFI 与虚拟内存盘，
    // 否则挂载盘列表会被系统卷淹没，反而不利于找到 U 盘。
    const systemMounts = {'/', '/boot', '/boot/efi', '/efi'};
    final mountedVolumes = _volumes
        .where((v) =>
            v.mounted &&
            !systemMounts.contains(v.mountPoint) &&
            !RegExp(r'^/dev/(zram|ram|loop)').hasMatch(v.device))
        .toList()
      ..sort((a, b) {
        if (a.removable != b.removable) return a.removable ? -1 : 1;
        return (a.mountPoint ?? '').compareTo(b.mountPoint ?? '');
      });
    return Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.all(24),
      child: Container(
        width: 800,
        height: 700,
        decoration: BoxDecoration(
          color: a7.panel,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: a7.line),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _sideBar(a7,
                volumeCount: mountedVolumes.length,
                archiveCount: _archives.length),
            VerticalDivider(width: 1, color: a7.line),
            Expanded(child: _mainArea(a7, mountedVolumes, widget.syncFolders)),
          ],
        ),
      ),
    );
  }

  /// 左侧标识栏：图标 + 名称 + 统计 + 底部说明。
  Widget _sideBar(
    A7Theme a7, {
    required int volumeCount,
    required int archiveCount,
  }) {
    return Container(
      width: 232,
      padding: const EdgeInsets.fromLTRB(18, 20, 14, 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 34,
                height: 34,
                decoration: BoxDecoration(
                  color: a7.soft,
                  borderRadius: BorderRadius.circular(9),
                  border: Border.all(color: a7.brand.withValues(alpha: 0.35)),
                ),
                child: Icon(Icons.storage_outlined, size: 18, color: a7.brand),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('本地磁盘',
                        style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w800,
                            color: a7.t1)),
                    Text('打开位置 · 本机',
                        style: TextStyle(fontSize: 10.5, color: a7.t3)),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 22),
          Container(
            padding: const EdgeInsets.fromLTRB(12, 11, 12, 11),
            decoration: BoxDecoration(
              color: a7.panel2,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: a7.line),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _stat(a7, '可进入数据卷', volumeCount),
                const SizedBox(height: 9),
                _stat(a7, '已挂载归档', archiveCount),
              ],
            ),
          ),
          const SizedBox(height: 14),
          Text('已隐藏系统卷与虚拟盘\n只列出可进入的数据卷',
              style: TextStyle(fontSize: 10.5, color: a7.t4, height: 1.5)),
          const Spacer(),
          Text('选择位置仅用于打开目录\n不会修改任何文件',
              style: TextStyle(fontSize: 10.5, color: a7.t4, height: 1.5)),
        ],
      ),
    );
  }

  Widget _stat(A7Theme a7, String label, int value) {
    return Row(
      children: [
        Expanded(
          child: Text(label, style: TextStyle(fontSize: 11.5, color: a7.t3)),
        ),
        Text('$value',
            style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w700,
                color: value > 0 ? a7.t1 : a7.t4)),
      ],
    );
  }

  /// 右侧：标题区 + 分隔线 + 滚动内容 + 底部按钮行。
  Widget _mainArea(
    A7Theme a7,
    List<VolumeInfo> mountedVolumes,
    List<SyncFolder> syncFolders,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 20, 16, 0),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('打开位置',
                        style: TextStyle(
                            fontSize: 17,
                            fontWeight: FontWeight.w800,
                            color: a7.t1)),
                    const SizedBox(height: 4),
                    Text('进入本机目录，或打开已挂载的磁盘与归档',
                        style: TextStyle(fontSize: 12, color: a7.t3)),
                  ],
                ),
              ),
              IconButton(
                tooltip: '关闭',
                onPressed: () => Navigator.pop(context),
                icon: Icon(Icons.close, size: 18, color: a7.t3),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 6, 24, 0),
          child: Divider(height: 1, color: a7.line),
        ),
        Expanded(
          child: _loading
              ? const Center(child: CircularProgressIndicator())
              : SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(24, 14, 24, 16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (_error != null) _errorBanner(a7),
                      _section(a7, '快捷位置'),
                      if (widget.onSync != null)
                        _row(
                          a7,
                          icon: Icons.sync_outlined,
                          tint: a7.brand,
                          soft: a7.soft,
                          title: '同步中心',
                          subtitle: '管理同步模式、设备与共享设置',
                          path: '',
                          action: true,
                          onTap: () {
                            Navigator.pop(context);
                            widget.onSync!();
                          },
                        ),
                      if (widget.onOpenAllSync != null)
                        _row(
                          a7,
                          icon: Icons.folder_special_outlined,
                          tint: a7.brand,
                          soft: a7.soft,
                          title: '全部同步文件',
                          subtitle: '在文件浏览中查看所有同步目录的文件',
                          path: '',
                          action: true,
                          onTap: () {
                            Navigator.pop(context);
                            widget.onOpenAllSync!();
                          },
                        ),
                      for (final folder in syncFolders)
                        _row(
                          a7,
                          icon: Icons.folder_outlined,
                          tint: a7.cyan,
                          soft: a7.cyanSoft,
                          title: folder.name,
                          subtitle: folder.localPath,
                          path: folder.localPath,
                          action: true,
                        ),
                      _row(
                        a7,
                        icon: Icons.home_outlined,
                        tint: a7.brand,
                        soft: a7.soft,
                        title: '主目录',
                        subtitle: AppState.defaultBrowseDirectory,
                        path: AppState.defaultBrowseDirectory,
                      ),
                      _row(
                        a7,
                        icon: Icons.folder_outlined,
                        tint: a7.brand,
                        soft: a7.soft,
                        title: '根目录',
                        subtitle: '/',
                        path: '/',
                      ),
                      _section(a7, '已挂载磁盘'),
                      Padding(
                        padding: const EdgeInsets.fromLTRB(2, 0, 2, 6),
                        child: Text(
                          '已隐藏系统卷（/、/boot、EFI）与虚拟盘；仅列出可进入的数据卷。',
                          style: TextStyle(fontSize: 10.5, color: a7.t4),
                        ),
                      ),
                      if (mountedVolumes.isEmpty)
                        _empty(
                          a7,
                          '当前没有已挂载的磁盘。可点击底部「挂载设备管理」挂载 U 盘或分区。',
                        )
                      else
                        for (final v in mountedVolumes)
                          _row(
                            a7,
                            icon: v.removable
                                ? Icons.usb
                                : Icons.storage_outlined,
                            tint: a7.green,
                            soft: a7.greenSoft,
                            title: (v.label?.isNotEmpty == true
                                    ? v.label!
                                    : v.device) +
                                (v.removable ? '（可移动）' : ''),
                            subtitle: '${v.device} · ${v.fsType ?? '未知文件系统'} · '
                                '${v.mountPoint ?? ''}',
                            path: v.mountPoint ?? '',
                            action: true,
                          ),
                      _section(a7, '已挂载归档'),
                      if (_archives.isEmpty)
                        _empty(a7, '当前没有已挂载归档。')
                      else
                        for (final m in _archives)
                          _row(
                            a7,
                            icon: Icons.folder_special_outlined,
                            tint: a7.cyan,
                            soft: a7.cyanSoft,
                            title: m.archivePath.split('/').last,
                            subtitle: m.mountPath,
                            path: m.mountPath,
                            action: true,
                          ),
                    ],
                  ),
                ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 0, 24, 0),
          child: Divider(height: 1, color: a7.line),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 16),
          child: Row(
            children: [
              OutlinedButton.icon(
                onPressed: _manage,
                icon: const Icon(Icons.usb, size: 15),
                label: const Text('挂载设备管理…'),
                style: OutlinedButton.styleFrom(
                  foregroundColor: a7.t2,
                  side: BorderSide(color: a7.line),
                  padding:
                      const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                  shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(999)),
                  textStyle: const TextStyle(
                      fontSize: 12, fontWeight: FontWeight.w600),
                ),
              ),
              const Spacer(),
              TextButton(
                onPressed: () => Navigator.pop(context),
                style: TextButton.styleFrom(
                  foregroundColor: a7.t3,
                  textStyle: const TextStyle(
                      fontSize: 12, fontWeight: FontWeight.w600),
                ),
                child: const Text('关闭'),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _errorBanner(A7Theme a7) => Container(
        width: double.infinity,
        margin: const EdgeInsets.only(bottom: 8),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
        decoration: BoxDecoration(
          color: a7.amberSoft,
          borderRadius: BorderRadius.circular(9),
        ),
        child: Text('读取挂载信息失败：$_error',
            style: TextStyle(fontSize: 11.5, color: a7.amber)),
      );

  Widget _section(A7Theme a7, String text) => Padding(
        padding: const EdgeInsets.fromLTRB(2, 12, 2, 6),
        child: Text(
          text,
          style: TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w700,
            color: a7.t3,
            letterSpacing: 0.4,
          ),
        ),
      );

  Widget _empty(A7Theme a7, String text) => Padding(
        padding: const EdgeInsets.fromLTRB(2, 2, 2, 4),
        child: Row(
          children: [
            Icon(Icons.info_outline, size: 14, color: a7.t4),
            const SizedBox(width: 8),
            Expanded(
              child: Text(text,
                  style: TextStyle(fontSize: 11.5, color: a7.t3, height: 1.4)),
            ),
          ],
        ),
      );

  /// 一行可选位置：图标方块 + 标题/副标题 + 尾部提示。
  ///
  /// `action` 为 true 时右侧显示「打开」按钮（可挂载实体的主操作），
  /// 否则显示箭头（表示进入目录）。
  Widget _row(
    A7Theme a7, {
    required IconData icon,
    required Color tint,
    required Color soft,
    required String title,
    required String subtitle,
    required String path,
    bool action = false,
    VoidCallback? onTap,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        color: a7.panel2,
        borderRadius: BorderRadius.circular(10),
        child: InkWell(
          borderRadius: BorderRadius.circular(10),
          onTap: onTap ?? () => _open(path),
          child: Container(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: a7.line),
            ),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
            child: Row(
              children: [
                Container(
                  width: 32,
                  height: 32,
                  decoration: BoxDecoration(
                    color: soft,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Icon(icon, size: 17, color: tint),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                              color: a7.t1)),
                      const SizedBox(height: 2),
                      Text(
                        subtitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                            fontSize: 10.5,
                            color: a7.t3,
                            fontFamily: 'monospace'),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 10),
                if (action)
                  FilledButton(
                    onPressed: onTap ?? () => _open(path),
                    style: FilledButton.styleFrom(
                      backgroundColor: a7.brand.withValues(alpha: 0.14),
                      foregroundColor: a7.brand,
                      elevation: 0,
                      minimumSize: const Size(64, 30),
                      padding: const EdgeInsets.symmetric(horizontal: 18),
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(999)),
                      textStyle: const TextStyle(
                          fontSize: 11.5, fontWeight: FontWeight.w700),
                    ),
                    child: const Text('打开'),
                  )
                else
                  Icon(Icons.chevron_right, size: 16, color: a7.t4),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
