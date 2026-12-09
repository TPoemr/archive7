import 'dart:io';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/picker/file_picker.dart';
import '../../core/picker/file_picker_factory.dart';
import '../../core/files/archive_mount_service.dart';
import '../../core/files/archive_version_service.dart';
import '../../core/files/system_open_service.dart';
import '../../core/files/tool_installer_service.dart';
import '../../core/state/app_state.dart';
import '../../core/state/models.dart';
import '../../core/update/release_config.dart';
import '../../core/theme/theme_extension.dart';
import '../../engine/archive_engine.dart';
import '../../engine/archive_format_capabilities.dart';
import '../../core/search/bundled_tool_resolver.dart';
import '../icons/a7_icons.dart';
import '../widgets/archive_entry_preview_dialog.dart';
import 'archive_version_diff_dialog.dart';
import 'file_compare_dialog.dart';

class ArchiveEditorDialog extends StatefulWidget {
  final ArchiveFile archive;

  const ArchiveEditorDialog({super.key, required this.archive});

  @override
  State<ArchiveEditorDialog> createState() => _ArchiveEditorDialogState();
}

class _ArchiveEditorDialogState extends State<ArchiveEditorDialog> {
  List<ArchiveEntry>? _entries;
  final Set<String> _deleted = {};
  final Map<String, String> _renames = {};
  final List<String> _added = [];
  bool _updateOriginal = false;
  bool _encryptNames = false;
  bool _saving = false;
  String? _loadError;
  int _wimImageIndex = 1;
  List<int>? _wimIndexes;
  final TextEditingController _password = TextEditingController();

  @override
  void initState() {
    super.initState();
    _load();
    _loadWimImages();
  }

  Future<void> _loadWimImages() async {
    if (widget.archive.ext.toLowerCase() != 'wim') return;
    final tool = BundledToolResolver.execute('wimlib-imagex');
    if (tool == null) return;
    try {
      final result = await Process.run(
        tool,
        ['info', '--xml', widget.archive.fullPath],
        environment: BundledToolResolver.processEnvironment(),
      );
      final indexes = RegExp(r'<IMAGE INDEX="(\d+)"')
          .allMatches('${result.stdout}')
          .map((match) => int.parse(match.group(1)!))
          .toSet()
          .toList()
        ..sort();
      if (mounted && indexes.isNotEmpty) {
        setState(() {
          _wimIndexes = indexes;
          if (!indexes.contains(_wimImageIndex)) _wimImageIndex = indexes.first;
        });
      }
    } catch (_) {}
  }

  @override
  void dispose() {
    _password.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    if (mounted) setState(() => _loadError = null);
    final result = await context.read<AppState>().service.listInsideChecked(
          widget.archive.fullPath,
          password: _password.text.isEmpty ? null : _password.text,
        );
    if (mounted) {
      setState(() {
        _entries = result.data;
        _loadError = result.error;
      });
      if (result.failed) {
        context.read<AppState>().showToast(result.error!);
      }
    }
  }

  Future<void> _rename(ArchiveEntry entry) async {
    final controller = TextEditingController(
      text: _renames[entry.path] ?? entry.path,
    );
    final value = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('重命名或移动条目'),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(
            labelText: '归档内完整路径',
            hintText: 'folder/new-name.txt',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, controller.text.trim()),
            child: const Text('确定'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (value == null || value.isEmpty || !mounted) return;
    setState(() => _renames[entry.path] = value);
  }

  Future<void> _add({required bool directory}) async {
    final picked = await FilePickerFactory.instance.pick(
      PickerRequest(
        title: directory ? '选择要加入归档的文件夹' : '选择要加入归档的文件',
      ),
      directory ? PickerMode.directory : PickerMode.file,
    );
    if (!mounted || picked.isEmpty) return;
    setState(() {
      _added.addAll(picked.map((e) => e.path).where((e) => e.isNotEmpty));
    });
  }

  Future<void> _save() async {
    if (_saving) return;
    final base = ArchiveFormatCapabilities.forPath(widget.archive.fullPath);
    final caps = base.withToolAvailability(
      base.requiredTool == null ||
          BundledToolResolver.execute(base.requiredTool!) != null,
    );
    if (!caps.canEdit && !caps.canReplacePayload) {
      context.read<AppState>().showToast(caps.editStrategy);
      return;
    }
    if (caps.canReplacePayload &&
        (_added.length != 1 || _deleted.isNotEmpty || _renames.isNotEmpty)) {
      context.read<AppState>().showToast(
            '单流归档只能替换一个负载；如需多文件请使用 TAR.GZ 或 7z',
          );
      return;
    }
    setState(() => _saving = true);
    final st = context.read<AppState>();
    final lowerName = widget.archive.fullName.toLowerCase();
    final actualSuffix = [
      '.tar.gz',
      '.tar.bz2',
      '.tar.xz',
      '.tar.zst',
      '.tar.zstd',
      '.tgz',
      '.tbz2',
      '.txz',
      '.${widget.archive.ext}',
    ].firstWhere(lowerName.endsWith, orElse: () => '.${widget.archive.ext}');
    final stem = lowerName.endsWith(actualSuffix)
        ? widget.archive.fullName.substring(
            0,
            widget.archive.fullName.length - actualSuffix.length,
          )
        : widget.archive.fullName;
    final output = '${widget.archive.path}/$stem.edited$actualSuffix';
    final result = await st.service.editArchive(
      ArchiveEditRequest(
        archivePath: widget.archive.fullPath,
        addPaths: _added,
        deleteEntries: _deleted.toList(),
        renames: _renames,
        outputPath: output,
        updateOriginal: _updateOriginal,
        password: _password.text.isEmpty ? null : _password.text,
        encryptContent:
            _password.text.isNotEmpty && widget.archive.kind == 'archive',
        encryptNames: _encryptNames && widget.archive.ext.toLowerCase() == '7z',
        imageIndex:
            widget.archive.ext.toLowerCase() == 'wim' ? _wimImageIndex : null,
      ),
    );
    if (!mounted) return;
    setState(() => _saving = false);
    st.showToast(result.message);
    if (result.success) {
      Navigator.pop(context);
    }
  }

  Future<void> _mountZip() async {
    final st = context.read<AppState>();
    try {
      final isMounted = ArchiveMountService.mounted.any(
        (item) => item.archivePath == widget.archive.fullPath,
      );
      if (isMounted) {
        await ArchiveMountService.unmount(widget.archive.fullPath);
        st.showToast('已卸载 ZIP');
        if (mounted) setState(() {});
        return;
      }
      // 事前检查能力并给出可操作的原因，而不是等 mount() 抛底层异常。
      final reason = ArchiveMountService.unavailableReason;
      if (reason.isNotEmpty) {
        st.showToast(reason);
        return;
      }
      final mount = await ArchiveMountService.mount(widget.archive.fullPath);
      st.showToast('已挂载到 ${mount.mountPath}');
      await SystemOpenService.open(mount.mountPath);
      if (mounted) setState(() {});
    } catch (e) {
      st.showToast('挂载失败：$e');
    }
  }

  Future<void> _showVersions() async {
    final st = context.read<AppState>();
    final versions = await ArchiveVersionService.list(widget.archive.fullPath);
    if (!mounted) return;
    final selected = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('归档编辑历史'),
        content: SizedBox(
          width: 620,
          height: 380,
          child: versions.isEmpty
              ? const Center(child: Text('暂无编辑历史版本'))
              : ListView.separated(
                  itemCount: versions.length,
                  separatorBuilder: (_, __) => const Divider(height: 1),
                  itemBuilder: (_, index) {
                    final version = versions[index];
                    return ListTile(
                      leading: const Icon(Icons.history),
                      title: Text(version.path.split('/').last),
                      subtitle: Text(
                        '${version.modified} · ${AppState.fmtBytes(version.bytes)}'
                        '${version.operation.isEmpty ? '' : ' · ${version.operation}'}'
                        '${version.note.isEmpty ? '' : '\n${version.note}'}'
                        '${version.groupId.isEmpty ? '' : '\n事务 ${version.groupId.substring(0, version.groupId.length.clamp(0, 8).toInt())}'}',
                      ),
                      isThreeLine: version.note.isNotEmpty,
                      trailing: Wrap(
                        children: [
                          TextButton(
                            onPressed: () => showDialog<void>(
                              context: ctx,
                              builder: (_) => FileCompareDialog(
                                left: widget.archive.fullPath,
                                right: version.path,
                              ),
                            ),
                            child: const Text('字节比较'),
                          ),
                          TextButton(
                            onPressed: () => showDialog<void>(
                              context: ctx,
                              builder: (_) => ArchiveVersionDiffDialog(
                                currentPath: widget.archive.fullPath,
                                previousPath: version.path,
                                versionLabel: version.path.split('/').last,
                                password: _password.text.isEmpty
                                    ? null
                                    : _password.text,
                              ),
                            ),
                            child: const Text('条目差异'),
                          ),
                          TextButton(
                            onPressed: () async {
                              final controller =
                                  TextEditingController(text: version.note);
                              final note = await showDialog<String>(
                                context: ctx,
                                builder: (noteCtx) => AlertDialog(
                                  title: const Text('版本备注'),
                                  content: TextField(
                                    controller: controller,
                                    autofocus: true,
                                    maxLines: 3,
                                    decoration: const InputDecoration(
                                      hintText: '例如：删除旧版安装包',
                                    ),
                                  ),
                                  actions: [
                                    TextButton(
                                      onPressed: () => Navigator.pop(noteCtx),
                                      child: const Text('取消'),
                                    ),
                                    FilledButton(
                                      onPressed: () => Navigator.pop(
                                          noteCtx, controller.text),
                                      child: const Text('保存'),
                                    ),
                                  ],
                                ),
                              );
                              controller.dispose();
                              if (note != null) {
                                await ArchiveVersionService.annotate(
                                  version.path,
                                  note,
                                );
                                if (ctx.mounted) Navigator.pop(ctx);
                              }
                            },
                            child: const Text('备注'),
                          ),
                          TextButton(
                            onPressed: () => Navigator.pop(ctx, version.path),
                            child: const Text('恢复'),
                          ),
                        ],
                      ),
                    );
                  },
                ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
    if (selected == null) return;
    try {
      await ArchiveVersionService.restore(widget.archive.fullPath, selected);
      if (!mounted) return;
      st.showToast('已恢复历史版本，当前版本也已保留为备份');
      Navigator.pop(context);
    } catch (e) {
      if (!mounted) return;
      st.showToast('恢复失败：$e');
    }
  }

  Future<void> _installRequiredTool(String tool) async {
    final st = context.read<AppState>();
    try {
      // 传入发布公钥：若存在签名摘要清单则优先采用，否则回落到内置摘要表。
      const key = ReleaseConfig.publicKeyHex;
      if (tool == 'rar') {
        await ToolInstallerService.installRar(publicKeyHex: key);
      } else {
        await ToolInstallerService.installOptional(tool, publicKeyHex: key);
      }
      st.showToast('$tool 安装完成（已校验 SHA-256）');
      if (mounted) setState(() {});
    } catch (e) {
      st.showToast('$tool 安装失败：$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    final base = ArchiveFormatCapabilities.forPath(widget.archive.fullPath);
    final caps = base.withToolAvailability(
      base.requiredTool == null ||
          BundledToolResolver.execute(base.requiredTool!) != null,
    );
    final canSave = caps.canEdit ||
        (caps.canReplacePayload &&
            _added.length == 1 &&
            _deleted.isEmpty &&
            _renames.isEmpty);
    final zipMounted = ArchiveMountService.mounted.any(
      (item) => item.archivePath == widget.archive.fullPath,
    );
    final entries = _entries
        ?.where((e) => !_deleted.contains(e.path) && !e.isDirectory)
        .toList();
    return Dialog(
      backgroundColor: Colors.transparent,
      child: Container(
        width: 760,
        constraints: const BoxConstraints(maxHeight: 700),
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: a7.panel,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: a7.line),
        ),
        child: Column(
          children: [
            Row(
              children: [
                A7Icon(A7Icons.archive, size: 18, color: a7.brand),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '编辑 ${widget.archive.fullName}',
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                      color: a7.t1,
                      fontFamily: 'Inter',
                    ),
                  ),
                ),
                IconButton(
                  tooltip: '编辑历史',
                  onPressed: _showVersions,
                  icon: const Icon(Icons.history, size: 18),
                ),
                if (caps.canMount)
                  IconButton(
                    tooltip: zipMounted ? '卸载 ZIP 文件系统' : '挂载为可写文件系统',
                    onPressed: _mountZip,
                    icon: Icon(
                      zipMounted
                          ? Icons.eject_outlined
                          : Icons.install_desktop_outlined,
                      size: 18,
                    ),
                  ),
                IconButton(
                  onPressed: () => Navigator.pop(context),
                  icon: const Icon(Icons.close),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: a7.panel2,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: a7.line2),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Text(
                        '.${caps.extension.toUpperCase()} 格式能力',
                        style: TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w700,
                          color: a7.t2,
                        ),
                      ),
                      const Spacer(),
                      Text(
                        caps.editStrategy,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 9.5, color: a7.t4),
                      ),
                    ],
                  ),
                  const SizedBox(height: 7),
                  Wrap(
                    spacing: 6,
                    runSpacing: 5,
                    children: [
                      _capTag(a7, '添加', caps.canAdd),
                      _capTag(a7, '删除', caps.canDelete),
                      _capTag(a7, '重命名/移动', caps.canRename),
                      _capTag(a7, '保留元数据', caps.preservesUntouchedMetadata),
                      _capTag(a7, '内容加密', caps.encryptContent),
                      _capTag(a7, '文件名加密', caps.encryptNames),
                      _capTag(a7, '分卷', caps.volumes),
                      _capTag(a7, '恢复记录', caps.recoveryRecord),
                      if (caps.canReplacePayload) _capTag(a7, '替换单流负载', true),
                      if (caps.canMount) _capTag(a7, 'FUSE 挂载', true),
                    ],
                  ),
                  if (caps.metadataNote.isNotEmpty) ...[
                    const SizedBox(height: 7),
                    Text(
                      caps.metadataNote,
                      style: TextStyle(fontSize: 9.5, color: a7.t4),
                    ),
                  ],
                  if (base.requiredTool != null &&
                      BundledToolResolver.execute(base.requiredTool!) ==
                          null) ...[
                    const SizedBox(height: 8),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: OutlinedButton.icon(
                        onPressed: () =>
                            _installRequiredTool(base.requiredTool!),
                        icon: const Icon(Icons.download, size: 15),
                        label: Text('安装 ${base.requiredTool} 后端'),
                      ),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 8),
            if (_wimIndexes != null) ...[
              Row(
                children: [
                  Text('WIM 镜像', style: TextStyle(fontSize: 11, color: a7.t3)),
                  const SizedBox(width: 10),
                  DropdownButton<int>(
                    value: _wimImageIndex,
                    dropdownColor: a7.panel,
                    items: [
                      for (final index in _wimIndexes!)
                        DropdownMenuItem(
                          value: index,
                          child: Text('镜像 $index'),
                        ),
                    ],
                    onChanged: (value) {
                      if (value != null) {
                        setState(() => _wimImageIndex = value);
                      }
                    },
                  ),
                ],
              ),
              const SizedBox(height: 6),
            ],
            Row(
              children: [
                FilledButton.icon(
                  onPressed: () => _add(directory: false),
                  icon: const Icon(Icons.add, size: 16),
                  label: const Text('添加文件'),
                ),
                const SizedBox(width: 8),
                OutlinedButton.icon(
                  onPressed: () => _add(directory: true),
                  icon: const Icon(Icons.create_new_folder_outlined, size: 16),
                  label: const Text('添加文件夹'),
                ),
                const Spacer(),
                Text(
                    '${_deleted.length} 删除 · ${_renames.length} 移动/改名 · ${_added.length} 新增',
                    style: TextStyle(fontSize: 10.5, color: a7.t3)),
              ],
            ),
            const SizedBox(height: 10),
            Expanded(
              child: entries == null
                  ? const Center(child: CircularProgressIndicator())
                  : _loadError != null
                      ? Center(
                          child: Padding(
                            padding: const EdgeInsets.all(24),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(Icons.lock_outline,
                                    size: 34, color: a7.amber),
                                const SizedBox(height: 10),
                                Text(
                                  '无法读取归档内容：$_loadError',
                                  textAlign: TextAlign.center,
                                  style: TextStyle(
                                    color: a7.t2,
                                    fontSize: 11,
                                  ),
                                ),
                                const SizedBox(height: 12),
                                FilledButton.icon(
                                  onPressed: _load,
                                  icon: const Icon(Icons.refresh, size: 16),
                                  label: const Text('用当前密码重新读取'),
                                ),
                              ],
                            ),
                          ),
                        )
                      : ListView.builder(
                          itemCount: entries.length,
                          itemBuilder: (_, i) {
                            final e = entries[i];
                            final renamed = _renames[e.path];
                            return ListTile(
                              dense: true,
                              leading: Icon(
                                e.isDirectory
                                    ? Icons.folder_outlined
                                    : Icons.insert_drive_file_outlined,
                                size: 18,
                              ),
                              title: Text(
                                renamed ?? e.path,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              subtitle: Text(AppState.fmtBytes(e.size)),
                              trailing: Wrap(
                                children: [
                                  if (!e.isDirectory)
                                    IconButton(
                                      tooltip: '预览该条目',
                                      onPressed: () => showDialog<void>(
                                        context: context,
                                        builder: (_) =>
                                            ArchiveEntryPreviewDialog(
                                          archivePath: widget.archive.fullPath,
                                          entryPath: e.path,
                                          entryName: renamed ?? e.path,
                                          password: _password.text.isEmpty
                                              ? null
                                              : _password.text,
                                        ),
                                      ),
                                      icon: const Icon(
                                          Icons.visibility_outlined,
                                          size: 17),
                                    ),
                                  IconButton(
                                    tooltip: '重命名或移动',
                                    onPressed: () => _rename(e),
                                    icon: const Icon(Icons.edit_outlined,
                                        size: 17),
                                  ),
                                  IconButton(
                                    tooltip: '删除',
                                    onPressed: () =>
                                        setState(() => _deleted.add(e.path)),
                                    icon: const Icon(Icons.delete_outline,
                                        size: 17),
                                  ),
                                ],
                              ),
                            );
                          },
                        ),
            ),
            if (_added.isNotEmpty)
              Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  '将新增：${_added.map((e) => e.split('/').last).join('、')}',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 10.5, color: a7.green),
                ),
              ),
            const SizedBox(height: 8),
            TextField(
              controller: _password,
              obscureText: true,
              decoration: const InputDecoration(
                isDense: true,
                labelText: '归档密码（仅加密归档或更新加密副本时填写）',
              ),
            ),
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                onPressed: _load,
                icon: const Icon(Icons.refresh, size: 15),
                label: const Text('用当前密码重新读取归档'),
              ),
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('更新原归档（自动保留 .a7backup 备份）'),
              value: _updateOriginal,
              onChanged: (v) => setState(() => _updateOriginal = v),
            ),
            if (_password.text.isNotEmpty &&
                widget.archive.ext.toLowerCase() == '7z')
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                dense: true,
                title: const Text('同时加密归档内文件名'),
                value: _encryptNames,
                onChanged: (v) => setState(() => _encryptNames = v ?? false),
              ),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: const Text('取消'),
                ),
                const SizedBox(width: 8),
                FilledButton(
                  onPressed: _saving || !canSave ? null : _save,
                  child: Text(_saving ? '正在保存…' : '保存编辑结果'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _capTag(dynamic a7, String label, bool enabled) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
      decoration: BoxDecoration(
        color: enabled ? a7.greenSoft : a7.soft,
        borderRadius: BorderRadius.circular(5),
      ),
      child: Text(
        '$label ${enabled ? '✓' : '—'}',
        style: TextStyle(
          fontSize: 9.5,
          fontWeight: FontWeight.w600,
          color: enabled ? a7.green : a7.t4,
        ),
      ),
    );
  }
}
