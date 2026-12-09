import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../core/archive/archive_models.dart';
import '../../core/archive/archive_platform.dart';
import '../../core/archive/archive_physical_disposition_service.dart';
import '../../core/picker/file_picker.dart';
import '../../core/picker/file_picker_factory.dart';
import '../../core/picker/text_saver_entry.dart';
import '../../core/state/app_state.dart';
import '../../core/theme/theme_extension.dart';

/// Custody governance for one archival unit. Operators are local attribution
/// records only; this dialog does not integrate with an identity provider.
class ArchiveGovernanceDialog extends StatefulWidget {
  const ArchiveGovernanceDialog({super.key, required this.unitId});

  final String unitId;

  @override
  State<ArchiveGovernanceDialog> createState() =>
      _ArchiveGovernanceDialogState();
}

class _ArchiveGovernanceDialogState extends State<ArchiveGovernanceDialog> {
  final _code = TextEditingController();
  final _policyName = TextEditingController();
  final _years = TextEditingController(text: '10');
  final _eventType = TextEditingController(text: 'closed');
  final _holdReason = TextEditingController();

  List<ArchiveOperator> _operators = const [];
  ArchiveOperator? _operator;
  List<RetentionPolicy> _policies = const [];
  RetentionAssignment? _assignment;
  List<RetentionEvent> _events = const [];
  List<LegalHold> _holds = const [];
  List<GovernanceCandidate> _candidates = const [];
  List<DispositionRequest> _requests = const [];
  List<PhysicalDispositionRecord> _physicalRequests = const [];
  GovernanceReport? _report;
  final Map<String, bool> _certificateResults = {};
  final Map<String, bool> _physicalEvidenceResults = {};

  String? _selectedPolicyId;
  RetentionTrigger _trigger = RetentionTrigger.creation;
  bool _permanent = false;
  DateTime? _assignTriggerDate;
  DateTime? _eventDate;
  bool _includeExecuted = false;
  bool _loaded = false;
  bool _busy = false;
  bool _error = false;
  String _message = '';

  ArchivePlatform get _platform => context.read<AppState>().archivePlatform;
  bool get _canWrite => _platform.currentRole != ArchiveRole.reader;
  bool get _canAdmin => _platform.currentRole == ArchiveRole.admin;
  bool _enabled({bool write = false}) => !_busy && (!write || _canWrite);

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  @override
  void dispose() {
    for (final controller in [
      _code,
      _policyName,
      _years,
      _eventType,
      _holdReason,
    ]) {
      controller.dispose();
    }
    super.dispose();
  }

  void _refresh() {
    if (!mounted) return;
    try {
      final operators = _platform.governanceOperators();
      final policies = _platform.retentionPolicies();
      setState(() {
        _operators = operators;
        _operator = _platform.currentGovernanceOperator();
        _policies = policies;
        _assignment = _platform.retentionAssignmentForUnit(widget.unitId);
        _events = _platform.retentionEventsForUnit(widget.unitId);
        _holds = _platform.legalHoldsForUnit(widget.unitId);
        _candidates = _platform.governanceCandidates();
        _requests = _platform.dispositionRequests(includeExecuted: true);
        _physicalRequests =
            _platform.physicalDispositions(unitId: widget.unitId);
        _report = _platform.governanceReport();
        _selectedPolicyId ??= _assignment?.policyId ??
            (policies.isEmpty ? null : policies.first.id);
        if (!policies.any((item) => item.id == _selectedPolicyId)) {
          _selectedPolicyId = policies.isEmpty ? null : policies.first.id;
        }
        _loaded = true;
      });
    } catch (error) {
      setState(() {
        _loaded = true;
        _error = true;
        _message = '读取治理数据失败：$error';
      });
    }
  }

  Future<void> _run(String label, Future<String> Function() action,
      {bool refresh = true}) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = false;
      _message = label;
    });
    try {
      final result = await action();
      if (!mounted) return;
      if (refresh) _refresh();
      setState(() {
        _error = false;
        _message = result;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _error = true;
        _message = '$label失败：$error';
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _selectOperator(String id) => _run('正在切换本地操作员', () async {
        await _platform.selectGovernanceOperator(id);
        return '当前操作员已切换；后续操作将记录为该本地操作员';
      });

  Future<void> _toggleOperator(ArchiveOperator operator) =>
      _run('正在更新本地操作员', () async {
        await _platform.setGovernanceOperatorActive(
            operator.id, !operator.active);
        return '${operator.name}已${operator.active ? '停用' : '启用'}';
      });

  Future<void> _addOperator() async {
    if (!_canAdmin || _busy) return;
    var operatorName = '';
    var attested = false;
    var role = ArchiveRole.archivist;
    final operator = await showDialog<ArchiveOperator>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: const Text('添加本地操作员'),
          content: SizedBox(
            width: 380,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('仅创建本机治理归属标记，用于审批和审计留痕；'
                      '不是登录账户，也不连接身份平台。'),
                  const SizedBox(height: 12),
                  TextField(
                    key: const ValueKey('operator-name'),
                    autofocus: true,
                    onChanged: (value) => operatorName = value,
                    decoration: const InputDecoration(labelText: '操作员姓名'),
                  ),
                  const SizedBox(height: 12),
                  DropdownButtonFormField<ArchiveRole>(
                    value: role,
                    decoration: const InputDecoration(labelText: '本地角色'),
                    items: [
                      for (final value in [
                        ArchiveRole.admin,
                        ArchiveRole.archivist
                      ])
                        DropdownMenuItem(
                            value: value, child: Text(_roleLabel(value))),
                    ],
                    onChanged: (value) {
                      if (value != null) setDialogState(() => role = value);
                    },
                  ),
                  CheckboxListTile(
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    controlAffinity: ListTileControlAffinity.leading,
                    title: const Text('我确认此操作员对应另一名实际操作员',
                        style: TextStyle(fontSize: 11.5)),
                    value: attested,
                    onChanged: (value) =>
                        setDialogState(() => attested = value == true),
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(dialogContext),
                child: const Text('取消')),
            FilledButton(
              onPressed: attested
                  ? () => Navigator.pop(
                      dialogContext,
                      ArchiveOperator(
                        id: '',
                        name: operatorName.trim(),
                        role: role,
                        active: true,
                        createdAt: DateTime.now(),
                      ))
                  : null,
              child: const Text('添加'),
            ),
          ],
        ),
      ),
    );
    if (operator == null || operator.name.isEmpty || !mounted) return;
    await _run('正在添加本地操作员', () async {
      await _platform.createGovernanceOperator(operator.name, operator.role);
      return '本地操作员已添加：${operator.name}（非身份平台账户）';
    });
  }

  Future<void> _createPolicy() => _run('正在创建期限策略', () async {
        final years = _permanent ? 0 : int.parse(_years.text.trim());
        final policy = await _platform.createRetentionPolicy(
          code: _code.text,
          name: _policyName.text,
          trigger: _permanent ? RetentionTrigger.permanent : _trigger,
          years: years,
          permanent: _permanent,
        );
        setState(() => _selectedPolicyId = policy.id);
        return '期限策略已创建：${policy.name}';
      });

  Future<void> _assignPolicy() => _run('正在分配期限策略', () async {
        final id = _selectedPolicyId;
        if (id == null) throw const FormatException('请先选择期限策略');
        final assignment = await _platform.assignRetentionPolicy(
          widget.unitId,
          id,
          triggerDate: _assignTriggerDate,
        );
        return '期限策略已分配；状态：${_retentionLabel(assignment.status)}';
      });

  Future<void> _recordEvent() => _run('正在记录期限事件', () async {
        final event = await _platform.recordRetentionEvent(
          widget.unitId,
          _eventType.text,
          _eventDate ?? DateTime.now(),
        );
        return '期限事件已记录：${event.eventType}';
      });

  Future<void> _createHold() => _run('正在创建 Legal Hold', () async {
        final hold =
            await _platform.createLegalHold(widget.unitId, _holdReason.text);
        setState(() => _holdReason.clear());
        return 'Legal Hold 已生效：${hold.reason}';
      });

  Future<void> _releaseHold(LegalHold hold) async {
    final reason = await _askText('解除 Legal Hold', '请填写解除原因', 'release-hold');
    if (reason == null || reason.trim().isEmpty || !mounted) return;
    await _run('正在解除 Legal Hold', () async {
      await _platform.releaseLegalHold(hold.id, reason);
      return 'Legal Hold 已解除；处置资格将按当前期限重新计算';
    });
  }

  Future<void> _requestDisposition(GovernanceCandidate candidate) async {
    if (!candidate.eligible) return;
    await _run('正在申请处置', () async {
      final request = await _platform.requestDisposition(candidate.unit.id);
      return '处置申请已提交：${_dispositionLabel(request.status)}';
    });
  }

  Future<void> _approve(DispositionRequest request) => _run('正在审批处置', () async {
        final result = await _platform.approveDisposition(request.id);
        return '审批已记录：${_dispositionLabel(result.status)}';
      });

  Future<void> _reject(DispositionRequest request) async {
    final reason = await _askText('驳回处置申请', '请填写驳回原因', 'reject');
    if (reason == null || reason.trim().isEmpty || !mounted) return;
    await _run('正在驳回处置申请', () async {
      final result = await _platform.rejectDisposition(request.id, reason);
      return '处置申请已驳回：${_dispositionLabel(result.status)}';
    });
  }

  Future<void> _execute(DispositionRequest request) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('确认逻辑封存'),
        content: const Text('执行后将撤销该档案的主动访问并生成处置证书。\n\n'
            '这是逻辑封存，不会删除或修改档案字节；原始文件与 CAS '
            '内容继续保留。此操作需要双人审批。'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('确认逻辑封存')),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await _run('正在执行逻辑封存', () async {
      final result = await _platform.executeDisposition(request.id);
      return '逻辑封存完成，证书 ${result.certificatePath} 已生成；档案字节未删除';
    });
  }

  Future<void> _verifyCertificate(DispositionRequest request) =>
      _run('正在验证处置证书', () async {
        final valid = await _platform.verifyDispositionCertificate(request.id);
        if (mounted) _certificateResults[request.id] = valid;
        return valid ? '证书校验通过：${request.id}' : '证书校验失败：${request.id}';
      }, refresh: false);

  Future<void> _exportReport() => _run('正在导出治理报告', () async {
        final report = _report;
        if (report == null) throw StateError('治理报告尚未就绪');
        final content = const JsonEncoder.withIndent('  ').convert({
          'unitId': widget.unitId,
          'operatorAttribution': 'local-only',
          'report': report.toJson(),
        });
        final saver = TextSaverFactory.instance;
        if (!saver.supported) {
          await Clipboard.setData(ClipboardData(text: content));
          return '当前环境不支持写盘，治理 JSON 已复制到剪贴板';
        }
        final picked = await FilePickerFactory.instance.pick(
          PickerRequest(
            title: '导出治理报告 JSON',
            extensions: const ['json'],
            suggestedName: 'archive-governance-${widget.unitId}.json',
            confirmLabel: '保存',
          ),
          PickerMode.save,
        );
        if (!mounted) return '已取消导出';
        if (picked.isEmpty || picked.single.path.isEmpty) return '已取消导出';
        final result = await saver.save(picked.single.path, content);
        if (!result.ok) throw StateError(result.message);
        return '治理报告已导出：${result.path}';
      }, refresh: false);

  Future<String?> _askText(String title, String hint, String tag) async {
    var text = '';
    final result = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(title),
        content: TextField(
          key: ValueKey('$tag-reason'),
          autofocus: true,
          onChanged: (value) => text = value,
          minLines: 2,
          maxLines: 4,
          decoration: InputDecoration(hintText: hint),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('取消')),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, text.trim()),
            child: const Text('确认'),
          ),
        ],
      ),
    );
    return result;
  }

  Future<DateTime?> _pickDate(DateTime? initial) => showDatePicker(
        context: context,
        initialDate: initial ?? DateTime.now(),
        firstDate: DateTime(1900),
        lastDate: DateTime(2100),
        helpText: '选择日期',
      );

  Future<void> _requestPhysical() async {
    if (!_canAdmin || _busy) return;
    var reason = '';
    var days = 7;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: const Text('申请物理处置'),
          content: SizedBox(
            width: 460,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('物理处置会先建立加密恢复包和销毁证据，再进入恢复窗口。'
                      '窗口到期后仅删除应用管理的 CAS、副本和包副本；'
                      '外部备份/导出与介质安全擦除不在应用控制范围内。'),
                  const SizedBox(height: 12),
                  TextField(
                    key: const ValueKey('physical-reason'),
                    minLines: 2,
                    maxLines: 4,
                    onChanged: (value) => reason = value,
                    decoration: const InputDecoration(labelText: '处置原因'),
                  ),
                  TextField(
                    key: const ValueKey('physical-recovery-days'),
                    keyboardType: TextInputType.number,
                    onChanged: (value) => days = int.tryParse(value) ?? 0,
                    decoration: const InputDecoration(
                        labelText: '恢复窗口天数（1–30）', hintText: '7'),
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('取消')),
            FilledButton(
                onPressed: reason.trim().isNotEmpty && days >= 1 && days <= 30
                    ? () => Navigator.pop(context, true)
                    : null,
                child: const Text('提交申请')),
          ],
        ),
      ),
    );
    if (confirmed != true || !mounted) return;
    await _run('正在申请物理处置', () async {
      final result = await _platform.requestPhysicalDisposition(
        widget.unitId,
        reason,
        recoveryDays: days,
      );
      return '物理处置申请已提交：${result.id}';
    });
  }

  Future<void> _approvePhysical(PhysicalDispositionRecord record) =>
      _run('正在审批物理处置', () async {
        final result = await _platform.approvePhysicalDisposition(record.id);
        return '物理处置审批已记录：${_physicalLabel(result.status)}';
      });

  Future<void> _rejectPhysical(PhysicalDispositionRecord record) async {
    final reason = await _askText('驳回物理处置', '请填写驳回原因', 'physical-reject');
    if (reason == null || !mounted) return;
    await _run('正在驳回物理处置', () async {
      final result =
          await _platform.rejectPhysicalDisposition(record.id, reason);
      return '物理处置申请已驳回：${_physicalLabel(result.status)}';
    });
  }

  Future<void> _preparePhysical(PhysicalDispositionRecord record) =>
      _run('正在建立恢复包与销毁证据', () async {
        final result = await _platform.preparePhysicalDisposition(record.id);
        return '恢复窗口已开始：${_fmtDate(result.purgeAfter!)}';
      });

  Future<void> _recoverPhysical(PhysicalDispositionRecord record) =>
      _run('正在恢复物理处置', () async {
        final result = await _platform.recoverPhysicalDisposition(record.id);
        return '物理处置已恢复：${_physicalLabel(result.status)}';
      });

  Future<void> _purgePhysical(PhysicalDispositionRecord record) async {
    var unitId = '';
    var phrase = '';
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('永久删除确认'),
        content: SizedBox(
          width: 480,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('此操作将删除应用管理的档案字节、内容记录、副本和包副本，'
                    '并销毁加密恢复包及其密钥。\n\n'
                    '单元墓碑、元数据和销毁证据会保留。外部备份/导出无法远程召回，'
                    '文件删除不等同于 SSD/文件系统介质安全擦除。'),
                const SizedBox(height: 12),
                TextField(
                  key: const ValueKey('physical-confirm-unit'),
                  onChanged: (value) => unitId = value.trim(),
                  decoration: const InputDecoration(labelText: '输入档案单元 ID'),
                ),
                TextField(
                  key: const ValueKey('physical-confirm-phrase'),
                  onChanged: (value) => phrase = value,
                  decoration: const InputDecoration(
                      labelText:
                          '输入 ${ArchivePhysicalDispositionService.requiredConfirmationPhrase}'),
                ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: context.a7.red),
            onPressed: unitId == record.unitId &&
                    phrase ==
                        ArchivePhysicalDispositionService
                            .requiredConfirmationPhrase
                ? () => Navigator.pop(context, true)
                : null,
            child: const Text('确认永久删除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await _run('正在执行永久删除', () async {
      final result = await _platform.purgePhysicalDisposition(
        record.id,
        confirmationUnitId: unitId,
        confirmationPhrase: phrase,
      );
      return '物理处置已完成：${_physicalLabel(result.status)}';
    });
  }

  Future<void> _verifyPhysicalEvidence(PhysicalDispositionRecord record) =>
      _run('正在验证销毁证据', () async {
        final valid =
            await _platform.verifyPhysicalDispositionEvidence(record.id);
        if (mounted) _physicalEvidenceResults[record.id] = valid;
        return valid ? '销毁证据校验通过' : '销毁证据校验失败';
      }, refresh: false);

  @override
  Widget build(BuildContext context) {
    context.watch<AppState>();
    final a7 = context.a7;
    final screen = MediaQuery.sizeOf(context);
    final width = math.max(280.0, math.min(900.0, screen.width - 96));
    final height = math.max(360.0, math.min(700.0, screen.height - 96));
    return AlertDialog(
      backgroundColor: a7.panel,
      contentPadding: const EdgeInsets.all(18),
      content: SizedBox(
        width: width,
        height: height,
        child: DefaultTabController(
          length: 5,
          child: Column(
            children: [
              Row(
                children: [
                  Icon(Icons.gavel_outlined, color: a7.brand),
                  const SizedBox(width: 8),
                  Text('保管治理',
                      style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                          color: a7.t1)),
                  const Spacer(),
                  IconButton(
                      tooltip: '刷新',
                      onPressed: _busy ? null : _refresh,
                      icon: const Icon(Icons.refresh)),
                  IconButton(
                      tooltip: '关闭',
                      onPressed: () => Navigator.pop(context),
                      icon: const Icon(Icons.close)),
                ],
              ),
              const SizedBox(height: 8),
              _operatorBar(),
              if (_busy) const LinearProgressIndicator(minHeight: 2),
              if (_message.isNotEmpty) ...[
                const SizedBox(height: 8),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: _error ? a7.redSoft : a7.panel2,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Row(
                    children: [
                      Icon(_error ? Icons.error_outline : Icons.info_outline,
                          size: 16, color: _error ? a7.red : a7.t3),
                      const SizedBox(width: 8),
                      Expanded(
                          child: Text(_message,
                              style: TextStyle(
                                  fontSize: 11.5,
                                  color: _error ? a7.red : a7.t2))),
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 10),
              TabBar(
                isScrollable: true,
                labelColor: a7.brand,
                unselectedLabelColor: a7.t3,
                tabs: const [
                  Tab(text: '期限策略'),
                  Tab(text: 'Legal Hold'),
                  Tab(text: '处置审批'),
                  Tab(text: '物理处置'),
                  Tab(text: '治理报告'),
                ],
              ),
              const SizedBox(height: 8),
              Expanded(
                child: !_loaded
                    ? const Center(child: CircularProgressIndicator())
                    : TabBarView(children: [
                        _retentionTab(),
                        _holdsTab(),
                        _dispositionTab(),
                        _physicalTab(),
                        _reportTab(),
                      ]),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _operatorBar() => LayoutBuilder(
        builder: (context, constraints) {
          final selector = DropdownButtonHideUnderline(
            child: DropdownButton<String>(
              key: const ValueKey('operator-selector'),
              value: _operator?.id,
              isExpanded: true,
              hint: const Text('无可用本地操作员'),
              items: [
                for (final operator in _operators
                    .where((item) => item.active)
                    .where((item) =>
                        item.id == _operator?.id ||
                        _canAdmin ||
                        item.role != ArchiveRole.admin))
                  DropdownMenuItem(
                    value: operator.id,
                    child: Text(
                        '${operator.name} · ${_roleLabel(operator.role)}',
                        overflow: TextOverflow.ellipsis),
                  ),
              ],
              onChanged: _enabled(write: true)
                  ? (id) {
                      if (id != null) _selectOperator(id);
                    }
                  : null,
            ),
          );
          final add = OutlinedButton.icon(
            key: const ValueKey('add-operator'),
            onPressed: _canAdmin && !_busy ? _addOperator : null,
            icon: const Icon(Icons.person_add_alt_outlined, size: 16),
            label: const Text('添加本地操作员'),
          );
          return Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: context.a7.panel2,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (constraints.maxWidth < 590) ...[
                  selector,
                  const SizedBox(height: 6),
                  add,
                ] else
                  Row(children: [
                    Icon(Icons.badge_outlined, size: 17, color: context.a7.t3),
                    const SizedBox(width: 8),
                    Expanded(child: selector),
                    const SizedBox(width: 12),
                    add,
                  ]),
                const SizedBox(height: 5),
                Text(
                    '本地治理操作员 · 仅用于本机审批归属与审计留痕，'
                    '不等同于登录身份或统一身份平台。',
                    style: TextStyle(fontSize: 10.5, color: context.a7.t3)),
                ExpansionTile(
                  tilePadding: EdgeInsets.zero,
                  childrenPadding: const EdgeInsets.only(bottom: 4),
                  title: Text('本地操作员管理',
                      style: TextStyle(fontSize: 11.5, color: context.a7.t2)),
                  subtitle: Text(
                      '${_operators.where((item) => item.active).length}/'
                      '${_operators.length} 启用',
                      style: TextStyle(fontSize: 10, color: context.a7.t3)),
                  children: [
                    for (final operator in _operators)
                      SwitchListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        value: operator.active,
                        onChanged: _canAdmin && !_busy
                            ? (_) => _toggleOperator(operator)
                            : null,
                        title: Text(
                            '${operator.name} · ${_roleLabel(operator.role)}',
                            style: TextStyle(
                                fontSize: 11.5, color: context.a7.t1)),
                        subtitle: operator.id == _operator?.id
                            ? const Text('当前操作员',
                                style: TextStyle(fontSize: 10))
                            : null,
                      ),
                  ],
                ),
              ],
            ),
          );
        },
      );

  Widget _retentionTab() {
    final assignment = _assignment;
    final policy = assignment == null
        ? null
        : _policies.where((item) => item.id == assignment.policyId).firstOrNull;
    return ListView(
      padding: const EdgeInsets.only(bottom: 16),
      children: [
        _sectionTitle('当前期限'),
        _panel(Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          _kv('期限策略',
              policy == null ? '尚未分配' : '${policy.code} · ${policy.name}'),
          _kv('到期日',
              assignment?.dueAt == null ? '未确定' : _fmtDate(assignment!.dueAt!)),
          _kv('状态',
              assignment == null ? '未分配' : _retentionLabel(assignment.status)),
          if (assignment != null) ...[
            _kv(
                '触发日期',
                assignment.triggerDate == null
                    ? '尚未触发'
                    : _fmtDate(assignment.triggerDate!)),
            _kv('分配记录',
                '${assignment.assignedBy} · ${_fmtDate(assignment.assignedAt)}'),
          ],
        ])),
        const SizedBox(height: 12),
        _sectionTitle('分配策略'),
        if (_policies.isEmpty)
          _empty('尚无期限策略，请先创建。')
        else
          DropdownButtonFormField<String>(
            key: const ValueKey('policy-selector'),
            value: _selectedPolicyId,
            decoration: const InputDecoration(labelText: '选择期限策略'),
            items: [
              for (final item in _policies)
                DropdownMenuItem(
                    value: item.id,
                    child: Text('${item.code} · ${item.name}',
                        overflow: TextOverflow.ellipsis)),
            ],
            onChanged: _enabled(write: true)
                ? (value) => setState(() => _selectedPolicyId = value)
                : null,
          ),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            OutlinedButton.icon(
              key: const ValueKey('assign-policy'),
              onPressed: _enabled(write: true) && _selectedPolicyId != null
                  ? _assignPolicy
                  : null,
              icon: const Icon(Icons.event_available_outlined, size: 16),
              label: const Text('分配所选策略'),
            ),
            OutlinedButton(
              onPressed: _enabled(write: true)
                  ? () async {
                      final value = await _pickDate(_assignTriggerDate);
                      if (value != null && mounted) {
                        setState(() => _assignTriggerDate = value);
                      }
                    }
                  : null,
              child: Text(_assignTriggerDate == null
                  ? '触发日期（可选）'
                  : '触发：${_fmtDate(_assignTriggerDate!)}'),
            ),
            if (_assignTriggerDate != null)
              TextButton(
                  onPressed: _enabled(write: true)
                      ? () => setState(() => _assignTriggerDate = null)
                      : null,
                  child: const Text('清除')),
          ],
        ),
        const SizedBox(height: 12),
        ExpansionTile(
          key: const ValueKey('new-policy'),
          tilePadding: EdgeInsets.zero,
          title: Text('新建期限策略',
              style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: context.a7.t1)),
          subtitle: const Text('创建后自动选中，可立即分配'),
          childrenPadding: const EdgeInsets.only(bottom: 10),
          children: [
            TextField(
              key: const ValueKey('policy-code'),
              controller: _code,
              enabled: _enabled(write: true),
              decoration: const InputDecoration(labelText: '策略编码'),
            ),
            const SizedBox(height: 8),
            TextField(
              key: const ValueKey('policy-name'),
              controller: _policyName,
              enabled: _enabled(write: true),
              decoration: const InputDecoration(labelText: '策略名称'),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 16,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                SizedBox(
                  width: 130,
                  child: TextField(
                    controller: _years,
                    enabled: _enabled(write: true) && !_permanent,
                    keyboardType: TextInputType.number,
                    decoration: const InputDecoration(labelText: '保管年限'),
                  ),
                ),
                SizedBox(
                  width: 190,
                  child: DropdownButtonFormField<RetentionTrigger>(
                    value: _permanent ? RetentionTrigger.permanent : _trigger,
                    decoration: const InputDecoration(labelText: '触发方式'),
                    items: [
                      for (final value in RetentionTrigger.values)
                        DropdownMenuItem(
                          value: value,
                          enabled:
                              value != RetentionTrigger.permanent || _permanent,
                          child: Text(_triggerLabel(value)),
                        ),
                    ],
                    onChanged: _enabled(write: true)
                        ? (value) => setState(() {
                              if (value == null) return;
                              _permanent = value == RetentionTrigger.permanent;
                              if (!_permanent) _trigger = value;
                            })
                        : null,
                  ),
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('永久保管'),
                  value: _permanent,
                  onChanged: _enabled(write: true)
                      ? (value) => setState(() => _permanent = value)
                      : null,
                ),
              ],
            ),
            FilledButton.icon(
              key: const ValueKey('create-policy'),
              onPressed: _enabled(write: true) ? _createPolicy : null,
              icon: const Icon(Icons.add, size: 16),
              label: const Text('创建策略'),
            ),
          ],
        ),
        const SizedBox(height: 12),
        _sectionTitle('记录期限事件'),
        _panel(Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          TextField(
            key: const ValueKey('retention-event-type'),
            controller: _eventType,
            enabled: _enabled(write: true),
            decoration: const InputDecoration(
                labelText: '事件类型', hintText: '例如 closed / transfer'),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              OutlinedButton(
                onPressed: _enabled(write: true)
                    ? () async {
                        final value = await _pickDate(_eventDate);
                        if (value != null && mounted) {
                          setState(() => _eventDate = value);
                        }
                      }
                    : null,
                child:
                    Text(_eventDate == null ? '事件发生日期' : _fmtDate(_eventDate!)),
              ),
              FilledButton.icon(
                key: const ValueKey('record-retention-event'),
                onPressed: _enabled(write: true) ? _recordEvent : null,
                icon: const Icon(Icons.history_toggle_off_outlined, size: 16),
                label: const Text('记录触发事件'),
              ),
            ],
          ),
        ])),
        if (_events.isNotEmpty) ...[
          const SizedBox(height: 12),
          _sectionTitle('期限事件记录'),
          for (final event in _events)
            ListTile(
              dense: true,
              leading: const Icon(Icons.timeline_outlined, size: 17),
              title: Text(event.eventType),
              subtitle: Text('${_fmtDate(event.occurredAt)} · ${event.actor}\n'
                  '${event.detailsJson}'),
            ),
        ],
      ],
    );
  }

  Widget _holdsTab() {
    final active = _holds.where((hold) => hold.active).toList();
    final history = _holds.where((hold) => !hold.active).toList();
    return ListView(
      padding: const EdgeInsets.only(bottom: 16),
      children: [
        Container(
          padding: const EdgeInsets.all(11),
          decoration: BoxDecoration(
            color: context.a7.amberSoft,
            borderRadius: BorderRadius.circular(8),
          ),
          child: Text(
              'Legal Hold 会立即阻断处置申请与执行；解除后必须重新'
              '确认期限与审批状态。',
              style: TextStyle(fontSize: 11.5, color: context.a7.t2)),
        ),
        const SizedBox(height: 12),
        TextField(
          key: const ValueKey('hold-reason'),
          controller: _holdReason,
          enabled: _enabled(write: true),
          minLines: 2,
          maxLines: 4,
          decoration: const InputDecoration(
              labelText: '留置原因', hintText: '例如：诉讼、审计或调查中'),
        ),
        const SizedBox(height: 8),
        FilledButton.icon(
          key: const ValueKey('create-hold'),
          onPressed: _enabled(write: true) ? _createHold : null,
          icon: const Icon(Icons.gavel_outlined, size: 16),
          label: const Text('创建 Legal Hold'),
        ),
        const SizedBox(height: 14),
        _sectionTitle('有效留置（${active.length}）'),
        if (active.isEmpty) _empty('当前没有有效 Legal Hold。'),
        for (final hold in active) _holdCard(hold),
        const SizedBox(height: 12),
        _sectionTitle('历史留置（${history.length}）'),
        if (history.isEmpty) _empty('暂无历史留置记录。'),
        for (final hold in history) _holdCard(hold),
      ],
    );
  }

  Widget _holdCard(LegalHold hold) => Card(
        color: context.a7.panel2,
        child: ListTile(
          isThreeLine: true,
          leading: Icon(
              hold.active ? Icons.lock_outline : Icons.lock_open_outlined,
              size: 18,
              color: hold.active ? context.a7.amber : context.a7.t3),
          title: Text(hold.reason),
          subtitle: Text('${hold.active ? '有效' : '已解除'} · ${hold.createdBy}\n'
              '创建：${_fmtDate(hold.createdAt)}'
              '${hold.releasedAt == null ? '' : '\n解除：${_fmtDate(hold.releasedAt!)} · ${hold.releasedBy}\n原因：${hold.releaseReason ?? '—'}'}'),
          trailing: hold.active
              ? TextButton(
                  key: ValueKey('release-hold-${hold.id}'),
                  onPressed:
                      _enabled(write: true) ? () => _releaseHold(hold) : null,
                  child: const Text('解除'),
                )
              : null,
        ),
      );

  Widget _dispositionTab() {
    final current = _candidates
        .where((candidate) => candidate.unit.id == widget.unitId)
        .firstOrNull;
    final requests = _requests
        .where((request) =>
            _includeExecuted || request.status != DispositionStatus.executed)
        .toList();
    return ListView(
      padding: const EdgeInsets.only(bottom: 16),
      children: [
        _sectionTitle('处置候选与阻断'),
        if (current == null)
          _panel(const Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('当前档案不是处置候选。'),
                SizedBox(height: 4),
                Text('可能尚未分配非永久策略、期限未届满，或已逻辑封存。',
                    style: TextStyle(fontSize: 11)),
              ]))
        else
          _panel(
              Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Expanded(child: Text(current.unit.title)),
              _statusChip(current.eligible ? '可申请' : '已阻断',
                  current.eligible ? context.a7.green : context.a7.amber),
            ]),
            const SizedBox(height: 6),
            Text(
                '到期：${_fmtDate(current.assignment.dueAt ?? DateTime.now())} · '
                '${current.policy.name}',
                style: TextStyle(fontSize: 11, color: context.a7.t3)),
            if (current.activeHolds.isNotEmpty)
              Text('有效 Legal Hold：${current.activeHolds.length}',
                  style: TextStyle(fontSize: 11.5, color: context.a7.amber)),
            for (final blocker in current.blockers)
              Text('· ${_blockerLabel(blocker)}',
                  style: TextStyle(fontSize: 11.5, color: context.a7.amber)),
            const SizedBox(height: 8),
            FilledButton.icon(
              key: const ValueKey('request-disposition'),
              onPressed: _enabled(write: true) && current.eligible
                  ? () => _requestDisposition(current)
                  : null,
              icon: const Icon(Icons.assignment_outlined, size: 16),
              label: const Text('申请处置'),
            ),
          ])),
        if (_candidates.length > 1) ...[
          const SizedBox(height: 10),
          for (final candidate in _candidates)
            if (candidate.unit.id != widget.unitId)
              ListTile(
                dense: true,
                leading: Icon(
                    candidate.eligible
                        ? Icons.check_circle_outline
                        : Icons.block_outlined,
                    size: 17),
                title: Text(candidate.unit.title),
                subtitle: Text(candidate.eligible
                    ? '可申请处置'
                    : candidate.blockers.map(_blockerLabel).join('；')),
              ),
        ],
        const SizedBox(height: 14),
        _sectionTitle('处置申请（${requests.length}）'),
        SwitchListTile(
          key: const ValueKey('include-executed'),
          contentPadding: EdgeInsets.zero,
          dense: true,
          title: const Text('包含已执行', style: TextStyle(fontSize: 11.5)),
          value: _includeExecuted,
          onChanged: _busy
              ? null
              : (value) => setState(() => _includeExecuted = value),
        ),
        if (requests.isEmpty) _empty('暂无处置申请。'),
        for (final request in requests) _requestCard(request),
      ],
    );
  }

  Widget _requestCard(DispositionRequest request) {
    final operator = _operator;
    final canApprove = request.status == DispositionStatus.requested ||
        request.status == DispositionStatus.partiallyApproved;
    final alreadyApproved = request.approval1By == operator?.id ||
        request.approval2By == operator?.id;
    final secondApproval = request.approval1By != null;
    final approvalAllowed = canApprove &&
        operator != null &&
        operator.id != request.requestedBy &&
        !alreadyApproved &&
        (!secondApproval || operator.role == ArchiveRole.admin);
    return Card(
      color: context.a7.panel2,
      child: Padding(
        padding: const EdgeInsets.all(10),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Expanded(
                child: Text(request.id,
                    style: TextStyle(fontSize: 11, color: context.a7.t2))),
            _statusChip(_dispositionLabel(request.status), context.a7.brand),
          ]),
          const SizedBox(height: 6),
          _kv('档案', request.unitId),
          _kv('到期', _fmtDate(request.dueAt)),
          _kv('申请',
              '${_operatorLabel(request.requestedBy)} · ${_fmtDate(request.requestedAt)}'),
          if (request.approval1By != null)
            _kv('一审',
                '${_operatorLabel(request.approval1By)} · ${_fmtDate(request.approval1At!)}'),
          if (request.approval2By != null)
            _kv('二审',
                '${_operatorLabel(request.approval2By)} · ${_fmtDate(request.approval2At!)}'),
          if (request.executedAt != null)
            _kv('执行',
                '${request.executedBy} · ${_fmtDate(request.executedAt!)}'),
          if (canApprove && !approvalAllowed)
            Text(
                operator?.id == request.requestedBy
                    ? '申请人不能审批自己的处置申请'
                    : alreadyApproved
                        ? '当前操作员已审批'
                        : secondApproval
                            ? '二审必须由管理员操作'
                            : '请选择可审批的本地操作员',
                style: TextStyle(fontSize: 10.5, color: context.a7.t3)),
          if (request.status == DispositionStatus.approved)
            Text('已完成双人审批；执行须由非申请人的管理员确认。',
                style: TextStyle(fontSize: 10.5, color: context.a7.t3)),
          const SizedBox(height: 6),
          Wrap(
            spacing: 4,
            runSpacing: 4,
            children: [
              if (approvalAllowed)
                TextButton.icon(
                  key: ValueKey('approve-${request.id}'),
                  onPressed:
                      _enabled(write: true) ? () => _approve(request) : null,
                  icon: const Icon(Icons.verified_user_outlined, size: 15),
                  label: Text(secondApproval ? '二审批准' : '一审批准'),
                ),
              if (request.status == DispositionStatus.requested ||
                  request.status == DispositionStatus.partiallyApproved ||
                  request.status == DispositionStatus.approved)
                TextButton.icon(
                  key: ValueKey('reject-${request.id}'),
                  onPressed:
                      _enabled(write: true) ? () => _reject(request) : null,
                  icon: const Icon(Icons.cancel_outlined, size: 15),
                  label: const Text('驳回'),
                ),
              if (request.status == DispositionStatus.approved)
                FilledButton.icon(
                  key: ValueKey('execute-${request.id}'),
                  onPressed: _enabled(write: true) &&
                          operator?.role == ArchiveRole.admin &&
                          operator?.id != request.requestedBy
                      ? () => _execute(request)
                      : null,
                  icon: const Icon(Icons.archive_outlined, size: 15),
                  label: const Text('执行逻辑封存'),
                ),
              if (request.certificatePath != null)
                TextButton.icon(
                  onPressed:
                      _enabled() ? () => _verifyCertificate(request) : null,
                  icon: const Icon(Icons.fact_check_outlined, size: 15),
                  label: Text(_certificateResults[request.id] == true
                      ? '证书有效'
                      : '验证证书'),
                ),
            ],
          ),
          if (request.certificateSha256 != null)
            Text('SHA-256：${request.certificateSha256}',
                style: TextStyle(fontSize: 9.5, color: context.a7.t3)),
        ]),
      ),
    );
  }

  Widget _physicalTab() => ListView(
        padding: const EdgeInsets.only(bottom: 16),
        children: [
          _sectionTitle('物理处置'),
          _panel(Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('物理处置与逻辑封存分离：双管理员审批后建立加密恢复包，'
                  '恢复窗口内可恢复；到期后删除应用管理的字节并销毁恢复密钥。'
                  '外部备份、已导出副本和介质安全擦除不在应用控制范围内。'),
              const SizedBox(height: 10),
              FilledButton.icon(
                key: const ValueKey('request-physical'),
                onPressed: _enabled(write: true) && _canAdmin
                    ? _requestPhysical
                    : null,
                icon: const Icon(Icons.delete_forever_outlined),
                label: const Text('申请物理处置'),
              ),
            ],
          )),
          const SizedBox(height: 14),
          _sectionTitle('物理处置记录（${_physicalRequests.length}）'),
          if (_physicalRequests.isEmpty) _empty('暂无物理处置记录。'),
          for (final record in _physicalRequests) _physicalCard(record),
        ],
      );

  Widget _physicalCard(PhysicalDispositionRecord record) {
    final canAct = _enabled(write: true) && _canAdmin;
    final approvalAllowed = canAct &&
        (record.status == PhysicalDispositionStatus.requested ||
            record.status == PhysicalDispositionStatus.partiallyApproved) &&
        _operator?.id != record.requestedBy &&
        _operator?.id != record.approval1By &&
        _operator?.id != record.approval2By;
    final canReject = canAct &&
        (record.status == PhysicalDispositionStatus.requested ||
            record.status == PhysicalDispositionStatus.partiallyApproved ||
            (record.status == PhysicalDispositionStatus.failed &&
                record.recoveryPath == null)) &&
        !record.contentPurged;
    return Card(
      color: context.a7.panel2,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                Chip(label: Text(_physicalLabel(record.status))),
                Text(record.id,
                    style: const TextStyle(fontWeight: FontWeight.w600)),
              ],
            ),
            _kv('原因', record.reason),
            _kv('恢复窗口', '${record.recoveryDays} 天'),
            if (record.purgeAfter != null)
              _kv('可执行删除', _fmtDate(record.purgeAfter!)),
            if (record.recoverySha256 != null)
              _kv('恢复包 SHA-256', record.recoverySha256!),
            if (record.evidenceSha256 != null)
              _kv('证据 SHA-256', record.evidenceSha256!),
            if (record.error.isNotEmpty)
              Text(record.error,
                  style: TextStyle(fontSize: 11, color: context.a7.red)),
            if (_physicalEvidenceResults[record.id] != null)
              Text(_physicalEvidenceResults[record.id]!
                  ? '销毁证据：校验通过'
                  : '销毁证据：校验失败'),
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                if (approvalAllowed)
                  OutlinedButton.icon(
                    key: ValueKey('physical-approve-${record.id}'),
                    onPressed: () => _approvePhysical(record),
                    icon: const Icon(Icons.verified_user_outlined, size: 15),
                    label: const Text('批准'),
                  ),
                if (canReject)
                  OutlinedButton.icon(
                    key: ValueKey('physical-reject-${record.id}'),
                    onPressed: () => _rejectPhysical(record),
                    icon: const Icon(Icons.cancel_outlined, size: 15),
                    label: const Text('驳回'),
                  ),
                if (canAct &&
                    (record.status == PhysicalDispositionStatus.approved ||
                        (record.status == PhysicalDispositionStatus.failed &&
                            record.recoveryPath == null)) &&
                    !record.contentPurged)
                  FilledButton.icon(
                    key: ValueKey('physical-prepare-${record.id}'),
                    onPressed: () => _preparePhysical(record),
                    icon: const Icon(Icons.lock_outline, size: 15),
                    label: const Text('建立恢复窗口'),
                  ),
                if (canAct &&
                    (record.status ==
                            PhysicalDispositionStatus.recoveryWindow ||
                        (record.status == PhysicalDispositionStatus.failed &&
                            !record.contentPurged)))
                  OutlinedButton.icon(
                    key: ValueKey('physical-recover-${record.id}'),
                    onPressed: () => _recoverPhysical(record),
                    icon: const Icon(Icons.restore_outlined, size: 15),
                    label: const Text('恢复'),
                  ),
                if (canAct &&
                    (record.status ==
                            PhysicalDispositionStatus.recoveryWindow ||
                        record.status == PhysicalDispositionStatus.purging ||
                        (record.status == PhysicalDispositionStatus.failed &&
                            record.contentPurged)))
                  FilledButton.icon(
                    key: ValueKey('physical-purge-${record.id}'),
                    style:
                        FilledButton.styleFrom(backgroundColor: context.a7.red),
                    onPressed:
                        record.purgeAfter?.isAfter(DateTime.now()) == true
                            ? null
                            : () => _purgePhysical(record),
                    icon: const Icon(Icons.delete_forever_outlined, size: 15),
                    label: const Text('永久删除'),
                  ),
                if (record.evidencePath != null)
                  OutlinedButton.icon(
                    key: ValueKey('physical-evidence-${record.id}'),
                    onPressed: _enabled()
                        ? () => _verifyPhysicalEvidence(record)
                        : null,
                    icon: const Icon(Icons.fact_check_outlined, size: 15),
                    label: const Text('校验销毁证据'),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _reportTab() {
    final report = _report;
    if (report == null) return _empty('治理报告不可用。');
    final executed = _requests
        .where((request) => request.status == DispositionStatus.executed)
        .toList();
    return ListView(
      padding: const EdgeInsets.only(bottom: 16),
      children: [
        _sectionTitle('治理概览'),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            _metric('期限策略', report.policyCount),
            _metric('已分配档案', report.assignedUnits),
            _metric('有效 Hold', report.activeHolds),
            _metric('可处置候选', report.eligibleCandidates),
            _metric('待审批', report.pendingApprovals),
            _metric('已逻辑封存', report.executedDispositions),
          ],
        ),
        const SizedBox(height: 12),
        _panel(Row(children: [
          Icon(
              report.auditChainValid
                  ? Icons.verified_outlined
                  : Icons.dangerous_outlined,
              color:
                  report.auditChainValid ? context.a7.green : context.a7.red),
          const SizedBox(width: 10),
          Expanded(
            child:
                Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('审计链${report.auditChainValid ? '完整' : '校验失败'}',
                  style: TextStyle(
                      fontWeight: FontWeight.w600, color: context.a7.t1)),
              Text('生成时间：${report.generatedAt.toIso8601String()}',
                  style: TextStyle(fontSize: 10.5, color: context.a7.t3)),
            ]),
          ),
        ])),
        const SizedBox(height: 14),
        _sectionTitle('处置证书校验'),
        if (executed.isEmpty) _empty('尚无已执行处置证书。'),
        for (final request in executed)
          ListTile(
            dense: true,
            leading: const Icon(Icons.fact_check_outlined, size: 17),
            title: Text(request.id),
            subtitle: Text(_certificateResults[request.id] == true
                ? '校验通过'
                : _certificateResults[request.id] == false
                    ? '校验失败'
                    : '等待校验'),
            trailing: TextButton(
              key: ValueKey('verify-certificate-${request.id}'),
              onPressed: _enabled() ? () => _verifyCertificate(request) : null,
              child: const Text('验证证书'),
            ),
          ),
        const SizedBox(height: 12),
        FilledButton.icon(
          key: const ValueKey('export-report'),
          onPressed: _enabled() ? _exportReport : null,
          icon: const Icon(Icons.download_outlined, size: 16),
          label: const Text('导出治理 JSON'),
        ),
        const SizedBox(height: 8),
        Text('报告包含汇总计数与审计链状态；操作员信息仅作本地归属标记。',
            style: TextStyle(fontSize: 10.5, color: context.a7.t3)),
      ],
    );
  }

  Widget _metric(String label, int value) => SizedBox(
        width: 132,
        child: Container(
          padding: const EdgeInsets.all(11),
          decoration: BoxDecoration(
            color: context.a7.panel2,
            borderRadius: BorderRadius.circular(8),
          ),
          child:
              Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('$value',
                style: TextStyle(
                    fontSize: 20,
                    fontWeight: FontWeight.w700,
                    color: context.a7.t1)),
            const SizedBox(height: 3),
            Text(label, style: TextStyle(fontSize: 10.5, color: context.a7.t3)),
          ]),
        ),
      );

  Widget _panel(Widget child) => Container(
        width: double.infinity,
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: context.a7.panel2,
          borderRadius: BorderRadius.circular(8),
        ),
        child: child,
      );

  Widget _sectionTitle(String title) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Text(title,
            style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                color: context.a7.t1)),
      );

  Widget _kv(String key, String value) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 3),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
                width: 78,
                child: Text(key,
                    style: TextStyle(fontSize: 10.5, color: context.a7.t3))),
            Expanded(
                child: Text(value,
                    style: TextStyle(fontSize: 10.5, color: context.a7.t2))),
          ],
        ),
      );

  Widget _statusChip(String label, Color color) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.13),
          borderRadius: BorderRadius.circular(20),
        ),
        child: Text(label,
            style: TextStyle(
                fontSize: 10, color: color, fontWeight: FontWeight.w600)),
      );

  Widget _empty(String text) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 12),
        child:
            Text(text, style: TextStyle(fontSize: 11.5, color: context.a7.t3)),
      );

  String _fmtDate(DateTime value) {
    final date = value.toLocal();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${date.year}-${two(date.month)}-${two(date.day)}';
  }

  String _operatorLabel(String? id) =>
      _operators
          .where((operator) => operator.id == id)
          .map((operator) => operator.name)
          .firstOrNull ??
      id ??
      '—';

  String _roleLabel(ArchiveRole role) => switch (role) {
        ArchiveRole.admin => '管理员',
        ArchiveRole.archivist => '档案员',
        ArchiveRole.reader => '读者',
      };

  String _triggerLabel(RetentionTrigger trigger) => switch (trigger) {
        RetentionTrigger.creation => '创建时触发',
        RetentionTrigger.closure => '关闭时触发',
        RetentionTrigger.event => '事件触发',
        RetentionTrigger.permanent => '永久保管',
      };

  String _retentionLabel(RetentionStatus status) => switch (status) {
        RetentionStatus.pendingTrigger => '等待触发',
        RetentionStatus.retained => '保管中',
        RetentionStatus.eligible => '已到期',
        RetentionStatus.onHold => '留置中',
        RetentionStatus.disposed => '已逻辑封存',
      };

  String _physicalLabel(PhysicalDispositionStatus status) => switch (status) {
        PhysicalDispositionStatus.requested => '已申请',
        PhysicalDispositionStatus.partiallyApproved => '已一审',
        PhysicalDispositionStatus.approved => '已双批',
        PhysicalDispositionStatus.recoveryWindow => '恢复窗口',
        PhysicalDispositionStatus.purging => '删除中',
        PhysicalDispositionStatus.purged => '已永久删除',
        PhysicalDispositionStatus.recovered => '已恢复',
        PhysicalDispositionStatus.rejected => '已驳回',
        PhysicalDispositionStatus.failed => '失败',
      };

  String _dispositionLabel(DispositionStatus status) => switch (status) {
        DispositionStatus.requested => '待一审',
        DispositionStatus.partiallyApproved => '待二审',
        DispositionStatus.approved => '已双人批准',
        DispositionStatus.executed => '已逻辑封存',
        DispositionStatus.rejected => '已驳回',
      };

  String _blockerLabel(String blocker) => switch (blocker) {
        'Active legal hold' => '存在有效 Legal Hold',
        'Retention trigger has not occurred' => '尚未发生期限触发事件',
        'Retention period has not expired' => '保管期限尚未届满',
        _ => blocker,
      };
}
