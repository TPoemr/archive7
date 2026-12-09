import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/archive/archive_audit_export_service.dart';
import '../../core/archive/archive_models.dart';
import '../../core/archive/archive_platform.dart';
import '../../core/picker/file_picker.dart';
import '../../core/picker/file_picker_factory.dart';
import '../../core/state/app_state.dart';
import '../../core/theme/theme_extension.dart';

/// Audit evidence, external anchoring and internal compliance reporting for an
/// archival unit. HTTPS credentials are ephemeral and are never persisted here.
class ArchiveAuditDialog extends StatefulWidget {
  const ArchiveAuditDialog({super.key, required this.unitId});

  final String unitId;

  @override
  State<ArchiveAuditDialog> createState() => _ArchiveAuditDialogState();
}

class _ArchiveAuditDialogState extends State<ArchiveAuditDialog> {
  final _anchorUrl = TextEditingController();
  final _anchorToken = TextEditingController();
  final _trustedPublicKey = TextEditingController();

  String? get _pinnedPublicKey {
    final value = _trustedPublicKey.text.trim();
    return value.isEmpty ? null : value;
  }

  Map<String, Object?> _chain = const {};
  Map<String, String> _keyStatus = const {};
  Map<String, Object?> _preview = const {};
  String? _keyError;
  String? _previewError;
  ArchiveOperator? _operator;
  List<AuditExportRecord> _exports = const [];
  List<AuditAnchorRecord> _anchors = const [];
  List<ComplianceReportRecord> _reports = const [];
  final Map<String, bool> _anchorResults = {};
  final Map<String, bool> _reportResults = {};
  AuditVerificationResult? _auditVerification;

  bool _loaded = false;
  bool _busy = false;
  bool _error = false;
  String _message = '';

  ArchivePlatform get _platform => context.read<AppState>().archivePlatform;
  bool get _canAdmin => _platform.currentRole == ArchiveRole.admin;
  bool _enabled({bool admin = false}) => !_busy && (!admin || _canAdmin);

  @override
  void initState() {
    super.initState();
    unawaited(_refresh());
  }

  @override
  void dispose() {
    _anchorUrl.dispose();
    _anchorToken.dispose();
    _trustedPublicKey.dispose();
    super.dispose();
  }

  Future<void> _refresh() async {
    if (!mounted) return;
    final platform = _platform;
    try {
      final chain = platform.auditChainSummary();
      final exports = platform.auditExports();
      final anchors = platform.auditAnchors();
      final reports = platform.complianceReports();
      final operator = platform.currentGovernanceOperator();

      Map<String, String> keyStatus = const {};
      String? keyError;
      try {
        keyStatus = await platform.auditKeyStatus();
      } catch (error) {
        keyError = '签名密钥状态不可用：$error';
      }

      Map<String, Object?> preview = const {};
      String? previewError;
      try {
        preview = await platform.compliancePreview();
      } catch (error) {
        previewError = '合规预览不可用：$error';
      }
      if (!mounted) return;
      setState(() {
        _chain = chain;
        _keyStatus = keyStatus;
        _keyError = keyError;
        _preview = preview;
        _previewError = previewError;
        _operator = operator;
        _exports = exports;
        _anchors = anchors;
        _reports = reports;
        _loaded = true;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _loaded = true;
        _error = true;
        _message = '读取审计与合规数据失败：$error';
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
      if (refresh) await _refresh();
      if (!mounted) return;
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

  Future<Directory?> _pickDirectory(String title) async {
    final picked = await FilePickerFactory.instance.pick(
      PickerRequest(title: title, confirmLabel: '选择'),
      PickerMode.directory,
    );
    if (picked.isEmpty || picked.single.path.isEmpty) return null;
    return Directory(picked.single.path);
  }

  Future<File?> _pickAnchorFile() async {
    final picked = await FilePickerFactory.instance.pick(
      const PickerRequest(
        title: '选择或创建外部审计锚点 JSONL',
        extensions: ['jsonl'],
        suggestedName: 'archive7-audit-anchor.jsonl',
        confirmLabel: '保存',
      ),
      PickerMode.save,
    );
    if (picked.isEmpty || picked.single.path.isEmpty) return null;
    return File(picked.single.path);
  }

  Future<void> _exportAudit() async {
    if (!_canAdmin || _busy) return;
    final platform = _platform;
    final parent = await _pickDirectory('选择审计包输出父目录（档案库之外）');
    if (!mounted) return;
    if (parent == null) return;
    await _run('正在导出并签名审计包', () async {
      final result = await platform.exportAuditPackage(parent);
      return '签名审计包已生成：${result.directory.path}\n'
          '密钥：${result.keyId} · 事件：${result.record.eventCount}';
    });
  }

  Future<void> _verifyAuditDirectory(Directory? directory) async {
    if (directory == null || _busy) return;
    final platform = _platform;
    await _run('正在验证审计包', () async {
      final pinned = _pinnedPublicKey;
      final result = await platform.verifyAuditPackage(
        directory,
        trustedPublicKey: pinned,
      );
      if (mounted) _auditVerification = result;
      final details =
          result.errors.isEmpty ? '' : '\n${result.errors.join('；')}';
      final authenticity =
          result.authenticated ? '身份已由外部固定公钥确认' : '仅包内一致性有效，未确认签发身份';
      return '审计包校验${result.valid ? '通过' : '失败'}'
          '${result.chainLength == null ? '' : ' · 事件：${result.eventCount}'}'
          '\n$authenticity$details';
    }, refresh: false);
  }

  Future<void> _verifyChosenAudit() async {
    if (_busy) return;
    final directory = await _pickDirectory('选择要验证的审计包目录');
    if (!mounted) return;
    await _verifyAuditDirectory(directory);
  }

  Future<void> _verifyExport(AuditExportRecord record) =>
      _verifyAuditDirectory(Directory(record.rootPath));

  Future<void> _anchorFile() async {
    if (!_canAdmin || _busy) return;
    final platform = _platform;
    final file = await _pickAnchorFile();
    if (!mounted) return;
    if (file == null) return;
    await _run('正在创建文件外部锚点', () async {
      final result = await platform.anchorAuditChainFile(file);
      return '文件锚点已创建：${result.id}\n${result.targetUri}';
    });
  }

  Future<void> _anchorHttps() async {
    if (!_canAdmin || _busy) return;
    final platform = _platform;
    final url = _anchorUrl.text.trim();
    final uri = Uri.tryParse(url);
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasFragment) {
      setState(() {
        _error = true;
        _message = '请输入不含凭据或片段的 HTTPS 锚点地址';
      });
      return;
    }
    final token = _anchorToken.text;
    _anchorToken.clear();
    await _run('正在创建 HTTPS 外部锚点', () async {
      final result = await platform.anchorAuditChainHttps(
        url,
        token.isEmpty ? null : token,
      );
      return 'HTTPS 锚点已创建：${result.id}\n${result.targetUri}';
    });
  }

  Future<String?> _askAnchorToken() {
    var token = '';
    return showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('验证 HTTPS 锚点'),
        content: TextField(
          key: const ValueKey('anchor-verify-token'),
          autofocus: true,
          obscureText: true,
          enableSuggestions: false,
          autocorrect: false,
          onChanged: (value) => token = value,
          decoration: const InputDecoration(
            labelText: '访问令牌（可选，仅本次使用）',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, token),
            child: const Text('验证'),
          ),
        ],
      ),
    );
  }

  Future<void> _verifyAnchor(AuditAnchorRecord anchor) async {
    if (_busy) return;
    final platform = _platform;
    final token = anchor.targetType == AuditAnchorType.https
        ? await _askAnchorToken()
        : null;
    if (!mounted ||
        (anchor.targetType == AuditAnchorType.https && token == null)) {
      return;
    }
    await _run('正在验证外部锚点', () async {
      final valid = await platform.verifyAuditAnchor(
        anchor.id,
        token: token == null || token.isEmpty ? null : token,
      );
      if (mounted) _anchorResults[anchor.id] = valid;
      return valid ? '外部锚点校验通过：${anchor.id}' : '外部锚点校验失败：${anchor.id}';
    });
  }

  Future<void> _generateCompliance() async {
    if (!_canAdmin || _busy) return;
    final platform = _platform;
    final parent = await _pickDirectory('选择合规报告输出父目录（档案库之外）');
    if (!mounted) return;
    if (parent == null) return;
    await _run('正在生成并签名合规报告', () async {
      final result = await platform.generateComplianceReport(parent);
      return '合规报告已生成：${result.directory.path}\n'
          'SHA-256：${result.reportSha256}';
    });
  }

  Future<void> _verifyComplianceDirectory(Directory? directory) async {
    if (directory == null || _busy) return;
    final platform = _platform;
    await _run('正在验证合规报告', () async {
      final pinned = _pinnedPublicKey;
      final valid = await platform.verifyComplianceReport(
        directory,
        trustedPublicKey: pinned,
      );
      return valid
          ? '合规报告校验通过${pinned == null ? '（仅包内一致性）' : '（固定公钥匹配）'}'
          : '合规报告校验失败';
    }, refresh: false);
  }

  Future<void> _verifyChosenCompliance() async {
    if (_busy) return;
    final directory = await _pickDirectory('选择要验证的合规报告目录');
    if (!mounted) return;
    await _verifyComplianceDirectory(directory);
  }

  Future<void> _verifyReport(ComplianceReportRecord report) async {
    if (_busy) return;
    final platform = _platform;
    await _run('正在验证合规报告', () async {
      final valid = await platform.verifyComplianceReport(
        Directory(report.rootPath),
        trustedPublicKey: _pinnedPublicKey,
      );
      if (mounted) {
        setState(() => _reportResults[report.id] = valid);
      }
      return valid
          ? '合规报告校验通过${_pinnedPublicKey == null ? '（仅包内一致性）' : '（固定公钥匹配）'}'
          : '合规报告校验失败';
    }, refresh: false);
  }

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
          length: 3,
          child: Column(
            children: [
              Row(
                children: [
                  Icon(Icons.fact_check_outlined, color: a7.brand),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text('审计与合规',
                        style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w700,
                            color: a7.t1)),
                  ),
                  IconButton(
                    tooltip: '刷新',
                    onPressed: _busy ? null : _refresh,
                    icon: const Icon(Icons.refresh),
                  ),
                  IconButton(
                    tooltip: '关闭',
                    onPressed: () => Navigator.pop(context),
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              _contextBar(),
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
                                color: _error ? a7.red : a7.t2)),
                      ),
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
                  Tab(text: '审计链与签名'),
                  Tab(text: '外部锚点'),
                  Tab(text: '合规与保留证明'),
                ],
              ),
              const SizedBox(height: 8),
              Expanded(
                child: !_loaded
                    ? const Center(child: CircularProgressIndicator())
                    : TabBarView(children: [
                        _auditTab(),
                        _anchorsTab(),
                        _complianceTab(),
                      ]),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _contextBar() => Container(
        width: double.infinity,
        padding: const EdgeInsets.all(9),
        decoration: BoxDecoration(
          color: context.a7.panel2,
          borderRadius: BorderRadius.circular(8),
        ),
        child: Row(
          children: [
            Icon(Icons.badge_outlined, size: 16, color: context.a7.t3),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                '${_roleLabel(_platform.currentRole)} · '
                '${_operator?.name ?? '无本地操作员'} · 单元 ${widget.unitId}',
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 10.5, color: context.a7.t2),
              ),
            ),
            if (!_canAdmin)
              Text('只读：可验证，不可签名或生成',
                  style: TextStyle(fontSize: 10, color: context.a7.t3)),
          ],
        ),
      );

  Widget _auditTab() => ListView(
        padding: const EdgeInsets.only(bottom: 16),
        children: [
          _sectionTitle('审计链完整性'),
          _panel(Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(
                    _chain['valid'] == true
                        ? Icons.verified_outlined
                        : Icons.dangerous_outlined,
                    color: _chain['valid'] == true
                        ? context.a7.green
                        : context.a7.red,
                  ),
                  const SizedBox(width: 10),
                  Text(_chain['valid'] == true ? '审计链完整' : '审计链校验失败',
                      style: TextStyle(
                          fontWeight: FontWeight.w600, color: context.a7.t1)),
                ],
              ),
              const SizedBox(height: 8),
              _kv('链头', _text(_chain['head']),
                  valueKey: const ValueKey('audit-chain-head')),
              _kv('链长度', '${_chain['length'] ?? 0}',
                  valueKey: const ValueKey('audit-chain-length')),
              _kv('档案单元', widget.unitId),
            ],
          )),
          const SizedBox(height: 12),
          _sectionTitle('签名密钥'),
          _panel(Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (_keyError != null)
                Text(_keyError!,
                    style: TextStyle(fontSize: 11, color: context.a7.amber))
              else ...[
                _kv(
                    '密钥 ID',
                    _keyStatus['keyId']?.isNotEmpty == true
                        ? _keyStatus['keyId']!
                        : '不可用',
                    valueKey: const ValueKey('audit-key-id')),
                _kv('公钥指纹', _fingerprint(_keyStatus['publicKey'] ?? ''),
                    valueKey: const ValueKey('audit-key-fingerprint')),
                _kv(
                    '公钥',
                    _keyStatus['publicKey']?.isNotEmpty == true
                        ? _keyStatus['publicKey']!
                        : '不可用',
                    valueKey: const ValueKey('audit-public-key')),
              ],
              const SizedBox(height: 8),
              _trustedKeyField(),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  FilledButton.icon(
                    key: const ValueKey('export-audit-package'),
                    onPressed: _enabled(admin: true) ? _exportAudit : null,
                    icon: const Icon(Icons.lock_clock_outlined, size: 16),
                    label: const Text('导出签名审计包'),
                  ),
                  OutlinedButton.icon(
                    key: const ValueKey('verify-audit-package'),
                    onPressed: _enabled() ? _verifyChosenAudit : null,
                    icon: const Icon(Icons.folder_open_outlined, size: 16),
                    label: const Text('验证所选审计包'),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Text(
                  '导出父目录必须位于档案库之外；未填固定公钥时，'
                  '验证只证明包内一致性，不能证明签发身份。',
                  style: TextStyle(fontSize: 10.5, color: context.a7.t3)),
            ],
          )),
          if (_auditVerification != null) ...[
            const SizedBox(height: 12),
            _sectionTitle('最近验证结果'),
            _verificationPanel(
              valid: _auditVerification!.valid,
              title: _auditVerification!.authenticated
                  ? '审计包完整且签发身份已确认'
                  : _auditVerification!.valid
                      ? '审计包内部一致（身份未固定）'
                      : '审计包无效',
              details: [
                if (_auditVerification!.chainLength != null)
                  '链长度：${_auditVerification!.chainLength}',
                if (_auditVerification!.eventCount != null)
                  '事件数：${_auditVerification!.eventCount}',
                if (_auditVerification!.chainHead != null)
                  '链头：${_auditVerification!.chainHead}',
                ..._auditVerification!.errors,
              ],
            ),
          ],
          const SizedBox(height: 14),
          _sectionTitle('导出历史（${_exports.length}）'),
          if (_exports.isEmpty) _empty('暂无签名审计包导出记录。'),
          for (final record in _exports.take(20)) _exportCard(record),
        ],
      );

  Widget _exportCard(AuditExportRecord record) => Card(
        color: context.a7.panel2,
        child: Padding(
          padding: const EdgeInsets.all(10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(record.id,
                        style: TextStyle(fontSize: 11, color: context.a7.t2)),
                  ),
                  _statusChip('已签名', context.a7.green),
                ],
              ),
              _kv('生成时间', _fmtDate(record.createdAt)),
              _kv('事件 / 链长', '${record.eventCount} / ${record.chainLength}'),
              _kv('目录', record.rootPath),
              _kv('清单 SHA-256', record.manifestSha256),
              Align(
                alignment: Alignment.centerRight,
                child: TextButton.icon(
                  key: ValueKey('verify-export-${record.id}'),
                  onPressed: _enabled() ? () => _verifyExport(record) : null,
                  icon: const Icon(Icons.verified_outlined, size: 15),
                  label: const Text('验证此包'),
                ),
              ),
            ],
          ),
        ),
      );

  Widget _anchorsTab() => ListView(
        padding: const EdgeInsets.only(bottom: 16),
        children: [
          _sectionTitle('创建外部锚点'),
          _panel(Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                  '将当前审计链头签名后写入外部 JSONL，或提交到 HTTPS '
                  '锚点服务。令牌仅用于本次请求，不写入记录或设置。',
                  style: TextStyle(fontSize: 11, color: context.a7.t2)),
              const SizedBox(height: 10),
              TextField(
                key: const ValueKey('anchor-url'),
                controller: _anchorUrl,
                enabled: _enabled(admin: true),
                keyboardType: TextInputType.url,
                decoration: const InputDecoration(labelText: 'HTTPS 锚点地址'),
              ),
              const SizedBox(height: 8),
              TextField(
                key: const ValueKey('anchor-token'),
                controller: _anchorToken,
                enabled: _enabled(admin: true),
                obscureText: true,
                enableSuggestions: false,
                autocorrect: false,
                decoration: const InputDecoration(labelText: '访问令牌（可选，不保存）'),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  OutlinedButton.icon(
                    key: const ValueKey('anchor-file'),
                    onPressed: _enabled(admin: true) ? _anchorFile : null,
                    icon: const Icon(Icons.save_outlined, size: 16),
                    label: const Text('选择 / 创建 JSONL 文件'),
                  ),
                  FilledButton.icon(
                    key: const ValueKey('anchor-https'),
                    onPressed: _enabled(admin: true) ? _anchorHttps : null,
                    icon: const Icon(Icons.cloud_upload_outlined, size: 16),
                    label: const Text('提交 HTTPS 锚点'),
                  ),
                ],
              ),
            ],
          )),
          const SizedBox(height: 14),
          _sectionTitle('外部锚点（${_anchors.length}）'),
          if (_anchors.isEmpty) _empty('暂无外部锚点记录。'),
          for (final anchor in _anchors.take(20)) _anchorCard(anchor),
        ],
      );

  Widget _anchorCard(AuditAnchorRecord anchor) {
    final result = _anchorResults[anchor.id];
    return Card(
      color: context.a7.panel2,
      child: Padding(
        padding: const EdgeInsets.all(10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                    anchor.targetType == AuditAnchorType.https
                        ? Icons.cloud_outlined
                        : Icons.description_outlined,
                    size: 17),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(anchor.id,
                      style: TextStyle(fontSize: 11, color: context.a7.t2)),
                ),
                _statusChip(_anchorStatus(anchor.status), context.a7.t3),
              ],
            ),
            _kv(
                '类型',
                anchor.targetType == AuditAnchorType.https
                    ? 'HTTPS'
                    : 'JSONL 文件'),
            _kv('目标', anchor.targetUri),
            _kv('链头 / 长度', '${anchor.chainHead} / ${anchor.chainLength}'),
            _kv('锚定时间', _fmtDate(anchor.anchoredAt)),
            _kv('回执 SHA-256', anchor.receiptSha256),
            if (result != null)
              Text(result ? '最近验证：通过' : '最近验证：失败',
                  style: TextStyle(
                      fontSize: 11,
                      color: result ? context.a7.green : context.a7.red)),
            Align(
              alignment: Alignment.centerRight,
              child: TextButton.icon(
                key: ValueKey('verify-anchor-${anchor.id}'),
                onPressed: _enabled() ? () => _verifyAnchor(anchor) : null,
                icon: const Icon(Icons.verified_outlined, size: 15),
                label: const Text('验证锚点'),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _complianceTab() => ListView(
        padding: const EdgeInsets.only(bottom: 16),
        children: [
          _sectionTitle('合规预览'),
          if (_previewError != null)
            _panel(Text(_previewError!,
                style: TextStyle(fontSize: 11, color: context.a7.amber)))
          else if (_preview.isEmpty)
            _empty('合规预览尚不可用。')
          else ...[
            _panel(Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(_text(_preview['generatedAt']),
                    style: TextStyle(fontSize: 10.5, color: context.a7.t3)),
                const SizedBox(height: 6),
                Text('内部运营证据，不是法律认证或独立合规鉴证。',
                    style: TextStyle(fontSize: 11, color: context.a7.t2)),
              ],
            )),
            const SizedBox(height: 8),
            _previewGrid(),
          ],
          const SizedBox(height: 12),
          _trustedKeyField(),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              FilledButton.icon(
                key: const ValueKey('generate-compliance-report'),
                onPressed: _enabled(admin: true) ? _generateCompliance : null,
                icon: const Icon(Icons.lock_outline, size: 16),
                label: const Text('生成签名合规报告'),
              ),
              OutlinedButton.icon(
                key: const ValueKey('verify-compliance-report'),
                onPressed: _enabled() ? _verifyChosenCompliance : null,
                icon: const Icon(Icons.folder_open_outlined, size: 16),
                label: const Text('验证所选报告'),
              ),
            ],
          ),
          const SizedBox(height: 14),
          _sectionTitle('合规报告（${_reports.length}）'),
          if (_reports.isEmpty) _empty('暂无合规与保留证明报告。'),
          for (final report in _reports.take(20)) _reportCard(report),
        ],
      );

  Widget _previewGrid() {
    final retention = _map(_preview['retentionProof']);
    final governance = _map(_preview['governance']);
    final preservation = _map(_preview['preservation']);
    final lastFixity = _map(preservation['lastFixity']);
    final dip = _map(_preview['dipAccess']);
    final interop = _map(_preview['interoperability']);
    return Column(
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            _metric('期限策略', _int(governance['policyCount'])),
            _metric('已分配单元', _int(governance['assignedUnits'])),
            _metric('有效 Hold', _int(governance['activeHolds'])),
            _metric('待审批', _int(governance['pendingApprovals'])),
          ],
        ),
        const SizedBox(height: 8),
        _panel(Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _previewHeading('保留证明'),
            _kv('保留分配', '${_list(retention['assignments']).length}'),
            _kv('有效留置',
                '${_list(retention['holds']).where((item) => _map(item)['active'] == true).length}'),
            _kv('处置记录', '${_list(retention['dispositions']).length}'),
            _previewHeading('治理'),
            _kv('可处置候选', '${_int(governance['eligibleCandidates'])}'),
            _kv('已逻辑封存', '${_int(governance['executedDispositions'])}'),
            _previewHeading('保全与修复'),
            _kv('修复周期', '${_int(preservation['fixityIntervalDays'])} 天'),
            _kv('最近修复',
                lastFixity.isEmpty ? '尚无记录' : _text(lastFixity['status'])),
            _kv('副本',
                '${_int(preservation['enabledReplicaCount'])} / ${_int(preservation['replicaCount'])} 启用'),
            _previewHeading('DIP 与互操作'),
            _kv('DIP 申请', '${_int(dip['requestCount'])}'),
            _kv('标准包', '${_int(interop['packageCount'])}'),
          ],
        )),
      ],
    );
  }

  Widget _reportCard(ComplianceReportRecord report) {
    final result = _reportResults[report.id];
    return Card(
      color: context.a7.panel2,
      child: Padding(
        padding: const EdgeInsets.all(10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(report.id,
                      style: TextStyle(fontSize: 11, color: context.a7.t2)),
                ),
                _statusChip('已签名', context.a7.green),
              ],
            ),
            _kv('生成时间', _fmtDate(report.createdAt)),
            _kv('目录', report.rootPath),
            _kv('报告 SHA-256', report.reportSha256),
            _kv('链头', report.chainHead),
            if (result != null)
              Text(result ? '最近验证：通过' : '最近验证：失败',
                  style: TextStyle(
                      fontSize: 11,
                      color: result ? context.a7.green : context.a7.red)),
            Align(
              alignment: Alignment.centerRight,
              child: TextButton.icon(
                key: ValueKey('verify-report-${report.id}'),
                onPressed: _enabled() ? () => _verifyReport(report) : null,
                icon: const Icon(Icons.verified_outlined, size: 15),
                label: const Text('验证报告'),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _verificationPanel({
    required bool valid,
    required String title,
    required List<String> details,
  }) =>
      _panel(Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(valid ? Icons.check_circle_outline : Icons.error_outline,
                  size: 18, color: valid ? context.a7.green : context.a7.red),
              const SizedBox(width: 8),
              Text(title,
                  style: TextStyle(
                      fontWeight: FontWeight.w600,
                      color: valid ? context.a7.green : context.a7.red)),
            ],
          ),
          for (final detail in details)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(detail,
                  style: TextStyle(fontSize: 10.5, color: context.a7.t2)),
            ),
        ],
      ));

  Widget _previewHeading(String title) => Padding(
        padding: const EdgeInsets.only(top: 8, bottom: 3),
        child: Text(title,
            style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
                color: context.a7.t1)),
      );

  Widget _metric(String label, int value) => SizedBox(
        width: 132,
        child: Container(
          padding: const EdgeInsets.all(11),
          decoration: BoxDecoration(
            color: context.a7.panel2,
            borderRadius: BorderRadius.circular(8),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('$value',
                  style: TextStyle(
                      fontSize: 20,
                      fontWeight: FontWeight.w700,
                      color: context.a7.t1)),
              const SizedBox(height: 3),
              Text(label,
                  style: TextStyle(fontSize: 10.5, color: context.a7.t3)),
            ],
          ),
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

  Widget _kv(String key, String value, {Key? valueKey}) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 3),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: 86,
              child: Text(key,
                  style: TextStyle(fontSize: 10.5, color: context.a7.t3)),
            ),
            Expanded(
              child: Text(value,
                  key: valueKey,
                  style: TextStyle(fontSize: 10.5, color: context.a7.t2)),
            ),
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

  Map<String, Object?> _map(Object? value) =>
      value is Map ? Map<String, Object?>.from(value) : const {};

  List<Object?> _list(Object? value) => value is List ? value : const [];

  int _int(Object? value) => value is int ? value : 0;

  String _text(Object? value) => value == null ? '—' : value.toString();

  Widget _trustedKeyField() => TextField(
        key: const ValueKey('audit-trusted-public-key'),
        controller: _trustedPublicKey,
        enabled: _enabled(),
        minLines: 1,
        maxLines: 2,
        decoration: const InputDecoration(
          labelText: '外部固定公钥（可选，64 位十六进制）',
          helperText: '从可信渠道另行保存；留空仅验证包内一致性',
          border: OutlineInputBorder(),
          isDense: true,
        ),
      );

  String _fingerprint(String publicKey) => publicKey.isEmpty
      ? '不可用'
      : sha256.convert(utf8.encode(publicKey)).toString();

  String _fmtDate(DateTime value) {
    final date = value.toLocal();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${date.year}-${two(date.month)}-${two(date.day)} '
        '${two(date.hour)}:${two(date.minute)}';
  }

  String _roleLabel(ArchiveRole role) => switch (role) {
        ArchiveRole.admin => '管理员',
        ArchiveRole.archivist => '档案员',
        ArchiveRole.reader => '读者',
      };

  String _anchorStatus(AuditRecordStatus status) => switch (status) {
        AuditRecordStatus.completed => '已锚定',
        AuditRecordStatus.verified => '已验证',
        AuditRecordStatus.failed => '验证失败',
      };
}
