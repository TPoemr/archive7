import 'dart:io';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/archive/archive_backup_service.dart';
import '../../core/archive/archive_models.dart';
import '../../core/archive/archive_platform.dart';
import '../../core/picker/file_picker.dart';
import '../../core/picker/file_picker_factory.dart';
import '../../core/state/app_state.dart';
import '../../core/theme/theme_extension.dart';

class ArchivePreservationDialog extends StatefulWidget {
  const ArchivePreservationDialog({super.key, required this.unitId});

  final String unitId;

  @override
  State<ArchivePreservationDialog> createState() =>
      _ArchivePreservationDialogState();
}

class _ArchivePreservationDialogState extends State<ArchivePreservationDialog> {
  final _name = TextEditingController();
  bool _busy = false;
  String _message = '';
  ArchiveUnitDetail? _detail;
  ArchiveMaintenanceStatus? _maintenance;

  ArchivePlatform get _platform => context.read<AppState>().archivePlatform;
  bool get _canWrite => _platform.currentRole != ArchiveRole.reader;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  Future<void> _refresh() async {
    try {
      final detail = await _platform.getUnitDetail(widget.unitId);
      final maintenance = await _platform.maintenanceStatus();
      if (!mounted) return;
      setState(() {
        _detail = detail;
        _maintenance = maintenance;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() => _message = '读取保存状态失败：$error');
    }
  }

  Future<void> _run(
    String label,
    Future<String> Function() action, {
    bool refresh = true,
  }) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _message = label;
    });
    try {
      final result = await action();
      if (refresh) await _refresh();
      if (!mounted) return;
      setState(() => _message = result);
    } catch (error) {
      if (!mounted) return;
      setState(() => _message = '$label失败：$error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _progress(ArchiveProgress progress) {
    if (!mounted) return;
    setState(() => _message = progress.message);
  }

  void _backupProgress(ArchiveBackupProgress progress) {
    if (!mounted) return;
    setState(() => _message =
        '${progress.phase} · ${progress.completedFiles}/${progress.totalFiles} 个文件');
  }

  Future<void> _generate() => _run('正在生成保存与访问表示', () async {
        final report = await _platform.generateRepresentations(
          widget.unitId,
          onProgress: _progress,
        );
        return '${report.title}完成：${report.detailsJson}';
      });

  Future<void> _fixity() => _run('正在执行全库验档', () async {
        final run = await _platform.runFixity(
          force: true,
          onProgress: (done, total) {
            if (mounted) setState(() => _message = '验档 $done/$total');
          },
        );
        return '验档${run.status.name}：检查 ${run.checked}，损坏 ${run.damaged}，'
            '修复 ${run.repaired}，未修复 ${run.failed}';
      });

  Future<void> _replicate() => _run('正在同步第二副本', () async {
        await _platform.replicatePending(onProgress: (done, total) {
          if (mounted) setState(() => _message = '副本同步 $done/$total');
        });
        return '副本同步完成';
      });

  Future<void> _addReplica() async {
    final name = await _askName();
    if (name == null || !mounted) return;
    final picked = await FilePickerFactory.instance.pick(
      const PickerRequest(title: '选择档案库之外的副本目录'),
      PickerMode.directory,
    );
    if (picked.isEmpty || !mounted) return;
    await _run('正在建立第二副本', () async {
      await _platform.addReplica(name, Directory(picked.single.path));
      return '第二副本已建立并完成首次校验：${picked.single.path}';
    });
  }

  Future<String?> _askName() => showDialog<String>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('第二副本名称'),
          content: TextField(
            controller: _name,
            autofocus: true,
            decoration: const InputDecoration(hintText: '例如：移动硬盘／NAS 副本'),
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('取消')),
            FilledButton(
                onPressed: () => Navigator.pop(context, _name.text.trim()),
                child: const Text('继续')),
          ],
        ),
      );

  Future<void> _toggleReplica(ArchiveReplica replica) =>
      _run('正在切换副本状态', () async {
        await _platform.setReplicaEnabled(replica.id, !replica.enabled);
        return '副本已${replica.enabled ? '停用' : '启用'}';
      });

  Future<void> _removeReplica(ArchiveReplica replica) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('移除副本配置'),
        content: const Text('只移除配置，不删除副本目录中的文件。'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('移除')),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await _run('正在移除副本配置', () async {
      await _platform.removeReplica(replica.id);
      return '副本配置已移除';
    });
  }

  Future<void> _backup() async {
    final picked = await FilePickerFactory.instance.pick(
      const PickerRequest(title: '选择备份父目录'),
      PickerMode.directory,
    );
    if (picked.isEmpty || !mounted) return;
    await _run('正在创建一致性备份', () async {
      final result = await _platform.createArchiveBackup(
        Directory(picked.single.path),
        progress: _backupProgress,
      );
      return '备份完成：${result.bundlePath}（${result.fileCount} 个文件，'
          '${AppState.fmtBytes(result.totalBytes)}）';
    });
  }

  Future<void> _restore() async {
    final bundle = await FilePickerFactory.instance.pick(
      const PickerRequest(title: '选择备份包目录'),
      PickerMode.directory,
    );
    if (bundle.isEmpty || !mounted) return;
    final parent = await FilePickerFactory.instance.pick(
      const PickerRequest(title: '选择恢复目标父目录'),
      PickerMode.directory,
    );
    if (parent.isEmpty || !mounted) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('恢复到新档案库'),
        content: const Text('备份包含未加密的档案内容。恢复会写入一个新目录，'
            '校验通过后切换当前档案库，不覆盖现有数据。'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('恢复并切换')),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    final target = Directory('${parent.single.path}/archive7-restored-'
        '${DateTime.now().millisecondsSinceEpoch}');
    final state = context.read<AppState>();
    await _run('正在校验并恢复备份', () async {
      final result = await _platform.restoreArchiveBackup(
        Directory(bundle.single.path),
        target,
        progress: _backupProgress,
      );
      await state.switchArchiveRoot(result.root);
      if (mounted) Navigator.pop(context);
      return '恢复完成并已切换：${result.rootPath}';
    }, refresh: false);
  }

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    return AlertDialog(
      backgroundColor: a7.panel,
      contentPadding: const EdgeInsets.all(18),
      content: SizedBox(
        width: 820,
        height: 700,
        child: DefaultTabController(
          length: 3,
          child: Column(
            children: [
              Row(
                children: [
                  Icon(Icons.shield_outlined, color: a7.brand),
                  const SizedBox(width: 8),
                  Text('长期保存',
                      style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                          color: a7.t1)),
                  const Spacer(),
                  IconButton(
                      onPressed: _busy ? null : _refresh,
                      icon: const Icon(Icons.refresh)),
                  IconButton(
                      onPressed: () => Navigator.pop(context),
                      icon: const Icon(Icons.close)),
                ],
              ),
              if (_message.isNotEmpty) ...[
                const SizedBox(height: 8),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: a7.panel2,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(_message,
                      style: TextStyle(fontSize: 11.5, color: a7.t2)),
                ),
              ],
              const SizedBox(height: 12),
              TabBar(
                isScrollable: true,
                labelColor: a7.brand,
                unselectedLabelColor: a7.t3,
                tabs: const [
                  Tab(text: '检测与表示'),
                  Tab(text: '验档与副本'),
                  Tab(text: '备份恢复'),
                ],
              ),
              const SizedBox(height: 10),
              Expanded(
                child: TabBarView(children: [
                  _assessmentTab(),
                  _maintenanceTab(),
                  _backupTab(),
                ]),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _assessmentTab() {
    final detail = _detail;
    if (detail == null) {
      return const Center(child: CircularProgressIndicator());
    }
    return ListView(
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            FilledButton.icon(
              onPressed: _canWrite && !_busy ? _generate : null,
              icon: const Icon(Icons.auto_awesome_outlined, size: 16),
              label: const Text('生成／重试表示'),
            ),
          ],
        ),
        const SizedBox(height: 14),
        _sectionTitle('格式与安全检测'),
        for (final object in detail.content) ...[
          Card(
            color: context.a7.panel2,
            child: ListTile(
              title: Text(object.name),
              subtitle: Text('${object.assessment?.formatName ?? '未评估'} · '
                  '${object.assessment?.mime ?? object.mime}\n'
                  '${_trustLabel(object.assessment?.trustState)} · '
                  '${_securityLabel(object.assessment?.securityState)}'),
              trailing: Text(_riskLabel(object.assessment?.risk)),
            ),
          ),
        ],
        const SizedBox(height: 14),
        _sectionTitle('保存与访问表示'),
        for (final representation in detail.representations) ...[
          ListTile(
            dense: true,
            leading: Icon(_roleIcon(representation.role),
                color: context.a7.brand, size: 18),
            title: Text(
                '${_roleLabel(representation.role)} · ${representation.format}'),
            subtitle:
                Text('${_validationLabel(representation.validationState)} · '
                    '${representation.tool ?? '未知工具'}'),
          ),
        ],
        if (detail.reports.isNotEmpty) ...[
          const SizedBox(height: 14),
          _sectionTitle('最近报告'),
          for (final report in detail.reports.take(5))
            ListTile(
              dense: true,
              title: Text(report.title),
              subtitle: Text(
                  '${report.status} · ${report.createdAt.toIso8601String()}'),
            ),
        ],
      ],
    );
  }

  Widget _maintenanceTab() {
    final status = _maintenance;
    return ListView(
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            FilledButton.icon(
              onPressed: _canWrite && !_busy ? _fixity : null,
              icon: const Icon(Icons.fact_check_outlined, size: 16),
              label: const Text('立即全库验档'),
            ),
            OutlinedButton.icon(
              onPressed: _canWrite && !_busy ? _replicate : null,
              icon: const Icon(Icons.sync_outlined, size: 16),
              label: const Text('同步副本'),
            ),
            OutlinedButton.icon(
              onPressed: _canWrite && !_busy ? _addReplica : null,
              icon: const Icon(Icons.create_new_folder_outlined, size: 16),
              label: const Text('添加第二副本'),
            ),
          ],
        ),
        const SizedBox(height: 14),
        if (status != null) ...[
          _sectionTitle('周期验档'),
          DropdownButton<int>(
            value: status.intervalDays,
            items: [
              for (final days
                  in {1, 7, 30, 90, status.intervalDays}.toList()..sort())
                DropdownMenuItem(value: days, child: Text('每 $days 天')),
            ],
            onChanged: _canWrite && !_busy
                ? (value) {
                    if (value != null) {
                      _run('正在保存验档计划', () async {
                        await _platform.configureFixitySchedule(value);
                        return '验档计划已更新为 $value 天';
                      });
                    }
                  }
                : null,
          ),
          _kv('下次执行', status.nextDueAt?.toIso8601String() ?? '未安排'),
          if (status.lastRun != null)
            _kv(
                '最近结果',
                '${status.lastRun!.status.name} · 检查 ${status.lastRun!.checked} · '
                    '修复 ${status.lastRun!.repaired} · 未修复 ${status.lastRun!.failed}'),
          const SizedBox(height: 14),
          _sectionTitle('第二副本'),
          if (status.replicas.isEmpty)
            Text('尚未配置独立副本。同盘 AIP 不等于容灾副本。',
                style: TextStyle(fontSize: 11.5, color: context.a7.t3)),
          for (final replica in status.replicas)
            Card(
              color: context.a7.panel2,
              child: ListTile(
                title: Text(replica.name),
                subtitle: Text(replica.rootPath),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Switch(
                      value: replica.enabled,
                      onChanged: _canWrite && !_busy
                          ? (_) => _toggleReplica(replica)
                          : null,
                    ),
                    IconButton(
                        tooltip: '移除配置',
                        onPressed: _canWrite && !_busy
                            ? () => _removeReplica(replica)
                            : null,
                        icon: const Icon(Icons.delete_outline, size: 18)),
                  ],
                ),
              ),
            ),
        ],
      ],
    );
  }

  Widget _backupTab() {
    final root = context.read<AppState>().archiveRootPath ?? '';
    return ListView(
      children: [
        Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: context.a7.amberSoft,
            borderRadius: BorderRadius.circular(8),
          ),
          child: Text(
              '备份包含 SQLite、CAS 对象、AIP/DIP 和隔离件，内容不加密。'
              '请将备份放到档案库之外的安全介质。恢复只写入新目录。',
              style: TextStyle(fontSize: 11.5, color: context.a7.t2)),
        ),
        const SizedBox(height: 12),
        _kv('当前档案库', root),
        const SizedBox(height: 14),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            FilledButton.icon(
              onPressed: _canWrite && !_busy ? _backup : null,
              icon: const Icon(Icons.backup_outlined, size: 16),
              label: const Text('创建一致性备份'),
            ),
            OutlinedButton.icon(
              onPressed: _canWrite && !_busy ? _restore : null,
              icon: const Icon(Icons.restore_outlined, size: 16),
              label: const Text('校验并恢复'),
            ),
          ],
        ),
      ],
    );
  }

  Widget _sectionTitle(String title) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Text(title,
            style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                color: context.a7.t1)),
      );

  Widget _kv(String key, String value) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
                width: 82,
                child: Text(key,
                    style: TextStyle(fontSize: 11, color: context.a7.t3))),
            Expanded(
                child: Text(value,
                    style: TextStyle(fontSize: 11, color: context.a7.t2))),
          ],
        ),
      );

  IconData _roleIcon(RepresentationRole role) => switch (role) {
        RepresentationRole.original => Icons.lock_outline,
        RepresentationRole.preservation => Icons.archive_outlined,
        RepresentationRole.access => Icons.visibility_outlined,
        RepresentationRole.thumbnail => Icons.image_outlined,
      };

  String _roleLabel(RepresentationRole role) => switch (role) {
        RepresentationRole.original => '原生',
        RepresentationRole.preservation => '保存',
        RepresentationRole.access => '访问',
        RepresentationRole.thumbnail => '缩略图',
      };

  String _trustLabel(ArchiveTrustState? state) => switch (state) {
        ArchiveTrustState.verified => '检测完成',
        ArchiveTrustState.degraded => '部分检测未完成',
        ArchiveTrustState.blocked => '已阻断',
        ArchiveTrustState.legacyUnassessed || null => '历史未评估',
      };

  String _securityLabel(ArchiveSecurityState? state) => switch (state) {
        ArchiveSecurityState.clean => 'ClamAV 未发现威胁',
        ArchiveSecurityState.infected => '发现威胁',
        ArchiveSecurityState.failed => '安全检测失败',
        ArchiveSecurityState.notScanned || null => '未执行病毒扫描',
      };

  String _riskLabel(ArchiveRiskLevel? risk) => switch (risk) {
        ArchiveRiskLevel.low => '低风险',
        ArchiveRiskLevel.medium => '中风险',
        ArchiveRiskLevel.high => '高风险',
        ArchiveRiskLevel.unknown || null => '未知',
      };

  String _validationLabel(ArchiveValidationState state) => switch (state) {
        ArchiveValidationState.notRequired => '原生保留／无需转换',
        ArchiveValidationState.generatedUnvalidated => '已生成，未独立验证',
        ArchiveValidationState.validated => '已验证',
        ArchiveValidationState.failed => '验证失败',
        ArchiveValidationState.legacyUnassessed => '历史未评估',
      };
}
