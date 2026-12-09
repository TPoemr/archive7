import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/archive/archive_models.dart';
import '../../core/state/app_state.dart';
import '../../core/theme/theme_extension.dart';
import 'archive_audit_dialog.dart';
import 'archive_content_intake_dialog.dart';
import 'archive_governance_dialog.dart';
import 'archive_interop_dialog.dart';
import 'archive_preservation_dialog.dart';

class A7EnterpriseArchiveView extends StatefulWidget {
  const A7EnterpriseArchiveView({super.key});

  @override
  State<A7EnterpriseArchiveView> createState() =>
      _A7EnterpriseArchiveViewState();
}

class _A7EnterpriseArchiveViewState extends State<A7EnterpriseArchiveView> {
  final TextEditingController _search = TextEditingController();
  String _query = '';
  String? _selectedUnitId;
  ArchiveRole? _lastRole;
  Future<List<ArchiveSearchResult>>? _searchFuture;
  Future<ArchiveUnitDetail>? _detailFuture;

  @override
  void initState() {
    super.initState();
    _search.addListener(_onSearch);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final state = context.read<AppState>();
      _selectedUnitId ??= state.archiveFocusUnitId;
      state.initializeArchivePlatform();
    });
  }

  @override
  void dispose() {
    _search.removeListener(_onSearch);
    _search.dispose();
    super.dispose();
  }

  void _onSearch() {
    final query = _search.text.trim();
    if (query == _query) return;
    setState(() {
      _query = query;
      _searchFuture = null;
      _detailFuture = null;
    });
  }

  Future<List<ArchiveSearchResult>> _results(AppState state) {
    final ready = state.archiveReady;
    if (!ready) return Future.value(const []);
    return _searchFuture ??= state.archivePlatform.search(_query);
  }

  Future<ArchiveUnitDetail>? _detail(AppState state) {
    final id = _selectedUnitId;
    if (id == null || !state.archiveReady) return null;
    return _detailFuture ??= state.archivePlatform.getUnitDetail(id);
  }

  void _select(String id) {
    setState(() {
      _selectedUnitId = id;
      _detailFuture = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    if (!state.archiveReady) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (state.archiveError != null) ...[
              Icon(Icons.error_outline, size: 32, color: context.a7.amber),
              const SizedBox(height: 10),
              Text(state.archiveError!,
                  style: TextStyle(fontSize: 12, color: context.a7.amber)),
              const SizedBox(height: 10),
              FilledButton(
                  onPressed: () => state.initializeArchivePlatform(),
                  child: const Text('重试')),
            ] else
              const SizedBox(
                width: 24,
                height: 24,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
          ],
        ),
      );
    }
    return ListenableBuilder(
      listenable: state.archivePlatform,
      builder: (context, _) => _buildReady(context, state),
    );
  }

  Widget _buildReady(BuildContext context, AppState state) {
    final a7 = context.a7;
    final platform = state.archivePlatform;
    if (_lastRole != platform.currentRole) {
      _lastRole = platform.currentRole;
      _searchFuture = null;
      _detailFuture = null;
    }
    final canWrite = platform.currentRole != ArchiveRole.reader;
    return Column(
      children: [
        _header(context, state, canWrite),
        Expanded(
          child: Row(
            children: [
              Expanded(
                flex: 3,
                child: FutureBuilder<List<ArchiveSearchResult>>(
                  future: _results(state),
                  builder: (context, snapshot) {
                    if (snapshot.connectionState != ConnectionState.done) {
                      return const Center(
                          child: CircularProgressIndicator(strokeWidth: 2));
                    }
                    final results =
                        snapshot.data ?? const <ArchiveSearchResult>[];
                    if (results.isEmpty) {
                      return Center(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.inventory_2_outlined,
                                size: 38, color: a7.t4),
                            const SizedBox(height: 10),
                            Text('还没有档案',
                                style: TextStyle(fontSize: 13, color: a7.t2)),
                            const SizedBox(height: 4),
                            Text('从专业归档向导开始第一次入库',
                                style: TextStyle(fontSize: 11, color: a7.t3)),
                          ],
                        ),
                      );
                    }
                    return ListView.builder(
                      padding: const EdgeInsets.all(12),
                      itemCount: results.length,
                      itemBuilder: (context, index) {
                        final result = results[index];
                        final unit = result.unit;
                        return Card(
                          margin: const EdgeInsets.only(bottom: 8),
                          color:
                              _selectedUnitId == unit.id ? a7.soft : a7.panel,
                          child: ListTile(
                            leading:
                                Icon(_levelIcon(unit.level), color: a7.brand),
                            title: Text(unit.title,
                                maxLines: 1, overflow: TextOverflow.ellipsis),
                            subtitle: Text(
                                '${unit.archiveNumber} · ${_accessLabel(unit.accessLevel)}'),
                            trailing: Text('${result.objectCount} 项',
                                style: TextStyle(fontSize: 11, color: a7.t3)),
                            onTap: () => _select(unit.id),
                          ),
                        );
                      },
                    );
                  },
                ),
              ),
              if (MediaQuery.sizeOf(context).width >= 1000)
                SizedBox(
                  width: 330,
                  child: _detailPane(context, state),
                ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _header(BuildContext context, AppState state, bool canWrite) {
    final a7 = context.a7;
    final platform = state.archivePlatform;
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 10),
      decoration: BoxDecoration(
        color: a7.panel,
        border: Border(bottom: BorderSide(color: a7.line)),
      ),
      child: Column(
        children: [
          Row(
            children: [
              Icon(Icons.inventory_2_outlined, size: 18, color: a7.brand),
              const SizedBox(width: 8),
              Text('专业档案',
                  style: TextStyle(
                      fontSize: 14, fontWeight: FontWeight.w700, color: a7.t1)),
              const SizedBox(width: 12),
              Text(
                  '${platform.units.length} 个单元 · ${platform.accessions.length} 个批次',
                  style: TextStyle(fontSize: 11, color: a7.t3)),
              const Spacer(),
              DropdownButton<ArchiveRole>(
                value: platform.currentRole,
                items: [
                  for (final role in ArchiveRole.values)
                    DropdownMenuItem(
                        value: role, child: Text(_roleLabel(role))),
                ],
                onChanged: (role) {
                  if (role != null) platform.setRole(role);
                },
              ),
              const SizedBox(width: 8),
              FilledButton.icon(
                onPressed: canWrite ? () => state.openWizard('专业归档') : null,
                icon: const Icon(Icons.add, size: 16),
                label: const Text('新建归档'),
              ),
            ],
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _search,
            style: TextStyle(fontSize: 12, color: a7.t2),
            decoration: InputDecoration(
              isDense: true,
              hintText: '按档号、题名、责任者、分类或关键词检索',
              prefixIcon: const Icon(Icons.search, size: 16),
              border:
                  OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
            ),
          ),
        ],
      ),
    );
  }

  Widget _detailPane(BuildContext context, AppState state) {
    final a7 = context.a7;
    final future = _detail(state);
    if (future == null) {
      return Container(
        color: a7.panel2,
        child: Center(
            child: Text('选择一个档案单元查看详情',
                style: TextStyle(fontSize: 11.5, color: a7.t3))),
      );
    }
    return FutureBuilder<ArchiveUnitDetail>(
      future: future,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          return const Center(child: CircularProgressIndicator(strokeWidth: 2));
        }
        final detail = snapshot.data;
        if (detail == null) return const SizedBox.shrink();
        final unit = detail.unit;
        final package = detail.packages
            .where((item) => item.type == ArchivePackageType.aip)
            .firstOrNull;
        return Container(
          color: a7.panel2,
          padding: const EdgeInsets.all(14),
          child: ListView(
            children: [
              Text(unit.title,
                  style: TextStyle(
                      fontSize: 15, fontWeight: FontWeight.w700, color: a7.t1)),
              const SizedBox(height: 5),
              Text(unit.archiveNumber,
                  style: TextStyle(fontSize: 11.5, color: a7.brand)),
              const SizedBox(height: 12),
              _kv('访问级别', _accessLabel(unit.accessLevel)),
              _kv(
                  '形成日期',
                  detail.metadata
                          .where((item) => item.key == 'date')
                          .map((item) => item.value)
                          .firstOrNull ??
                      unit.createdAt.toIso8601String().split('T').first),
              _kv('档案层级', _levelLabel(unit.level)),
              _kv('内容对象', '${detail.content.length}'),
              if (detail.metadata.isNotEmpty) ...[
                const SizedBox(height: 10),
                for (final item in detail.metadata) _kv(item.key, item.value),
              ],
              if (unit.description.isNotEmpty) ...[
                const SizedBox(height: 10),
                Text(unit.description,
                    style: TextStyle(fontSize: 11.5, color: a7.t2)),
              ],
              const SizedBox(height: 14),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  OutlinedButton.icon(
                    onPressed: package == null
                        ? null
                        : () => _verify(context, package),
                    icon: const Icon(Icons.fact_check_outlined, size: 15),
                    label: const Text('独立验档'),
                  ),
                  OutlinedButton.icon(
                    onPressed: () => showDialog<void>(
                      context: context,
                      builder: (_) =>
                          ArchivePreservationDialog(unitId: unit.id),
                    ),
                    icon: const Icon(Icons.shield_outlined, size: 15),
                    label: const Text('长期保存'),
                  ),
                  OutlinedButton.icon(
                    onPressed: () => showDialog<void>(
                      context: context,
                      builder: (_) => ArchiveGovernanceDialog(unitId: unit.id),
                    ),
                    icon: const Icon(Icons.gavel_outlined, size: 15),
                    label: const Text('保管治理'),
                  ),
                  OutlinedButton.icon(
                    onPressed: () => showDialog<void>(
                      context: context,
                      builder: (_) => ArchiveAuditDialog(unitId: unit.id),
                    ),
                    icon: const Icon(Icons.fact_check_outlined, size: 15),
                    label: const Text('审计与合规'),
                  ),
                  OutlinedButton.icon(
                    onPressed: () => showDialog<void>(
                      context: context,
                      builder: (_) =>
                          ArchiveContentIntakeDialog(unitId: unit.id),
                    ),
                    icon: const Icon(Icons.input_outlined, size: 15),
                    label: const Text('内容接入与分类'),
                  ),
                  OutlinedButton.icon(
                    onPressed: () => showDialog<void>(
                      context: context,
                      builder: (_) => ArchiveInteropDialog(unitId: unit.id),
                    ),
                    icon: const Icon(Icons.swap_horiz_outlined, size: 15),
                    label: const Text('互操作与利用'),
                  ),
                  OutlinedButton.icon(
                    onPressed:
                        state.archivePlatform.currentRole == ArchiveRole.reader
                            ? null
                            : () => _createDip(context, unit.id),
                    icon: const Icon(Icons.ios_share_outlined, size: 15),
                    label: const Text('生成 DIP'),
                  ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }

  Future<void> _verify(BuildContext context, ArchivePackage package) async {
    try {
      final report = await context
          .read<AppState>()
          .archivePlatform
          .verifyPackage(package.id);
      if (!context.mounted) return;
      await showDialog<void>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text(report.valid ? '验档通过' : '验档失败'),
          content: Text(
              '${report.fileCount} 个文件 · ${AppState.fmtBytes(report.totalBytes)}\n${report.errors.isEmpty ? '所有 SHA-256 校验一致' : report.errors.join('\n')}'),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(dialogContext),
                child: const Text('关闭'))
          ],
        ),
      );
    } catch (error) {
      if (context.mounted) context.read<AppState>().showToast('验档失败：$error');
    }
  }

  Future<void> _createDip(BuildContext context, String unitId) async {
    try {
      final result =
          await context.read<AppState>().archivePlatform.createDip(unitId);
      if (!context.mounted) return;
      context.read<AppState>().showToast('DIP 已生成：${result.package.rootPath}');
    } catch (error) {
      if (context.mounted) {
        context.read<AppState>().showToast('DIP 生成失败：$error');
      }
    }
  }

  Widget _kv(String key, String value) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Row(
          children: [
            SizedBox(
                width: 78,
                child: Text(key,
                    style: TextStyle(fontSize: 10.5, color: context.a7.t3))),
            Expanded(
                child: Text(value,
                    style: TextStyle(fontSize: 11, color: context.a7.t2))),
          ],
        ),
      );

  IconData _levelIcon(ArchivalLevel level) => switch (level) {
        ArchivalLevel.fonds => Icons.account_balance_outlined,
        ArchivalLevel.series => Icons.folder_outlined,
        ArchivalLevel.file => Icons.description_outlined,
        ArchivalLevel.item => Icons.insert_drive_file_outlined,
      };

  String _levelLabel(ArchivalLevel level) => switch (level) {
        ArchivalLevel.fonds => '全宗',
        ArchivalLevel.series => '系列',
        ArchivalLevel.file => '文件',
        ArchivalLevel.item => '件',
      };

  String _accessLabel(AccessLevel level) => switch (level) {
        AccessLevel.internal => '内部',
        AccessLevel.restricted => '受限',
        AccessLevel.confidential => '秘密',
        AccessLevel.public => '公开',
      };

  String _roleLabel(ArchiveRole role) => switch (role) {
        ArchiveRole.admin => '管理员',
        ArchiveRole.archivist => '档案员',
        ArchiveRole.reader => '读者',
      };
}
