import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../core/archive/archive_models.dart';
import '../../core/archive/archive_platform.dart';
import '../../core/archive/archive_professional_index_service.dart';
import '../../core/archive/archive_standards_models.dart';
import '../../core/picker/file_picker.dart';
import '../../core/picker/file_picker_factory.dart';
import '../../core/picker/text_saver_entry.dart';
import '../../core/state/app_state.dart';
import '../../core/theme/theme_extension.dart';

class ArchiveInteropDialog extends StatefulWidget {
  const ArchiveInteropDialog({super.key, required this.unitId});

  final String unitId;

  @override
  State<ArchiveInteropDialog> createState() => _ArchiveInteropDialogState();
}

class _ArchiveInteropDialogState extends State<ArchiveInteropDialog> {
  final _reason = TextEditingController();
  final _watermark = TextEditingController(text: 'INTERNAL USE ONLY');
  final _search = TextEditingController();
  StandardPackageType _packageType = StandardPackageType.aip;
  DateTime? _expiresAt;
  bool _busy = false;
  bool _loaded = false;
  String _message = '';
  String? _accessionId;
  List<DipAccessRequest> _requests = const [];
  List<InteroperabilityPackage> _packages = const [];
  List<ArchiveSearchResult> _hits = const [];
  ContentIndexRun? _indexRun;
  StandardPackageValidationResult? _validation;

  ArchivePlatform get _platform => context.read<AppState>().archivePlatform;
  bool get _canWrite => _platform.currentRole != ArchiveRole.reader;
  bool _enabled({bool write = false}) => !_busy && (!write || _canWrite);

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  @override
  void dispose() {
    _reason.dispose();
    _watermark.dispose();
    _search.dispose();
    super.dispose();
  }

  Future<void> _refresh() async {
    try {
      final detail = await _platform.getUnitDetail(widget.unitId);
      final requests = _platform.dipAccessRequests(
          unitId: widget.unitId, includeClosed: true);
      final packages = _platform.interoperabilityPackages();
      if (!mounted) return;
      setState(() {
        _accessionId = detail.unit.accessionId;
        _requests = requests;
        _packages = packages;
        _loaded = true;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _loaded = true;
        _message = '读取互操作状态失败：$error';
      });
    }
  }

  Future<void> _run(String label, Future<String> Function() action,
      {bool refresh = true}) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _message = label;
    });
    try {
      final result = await action();
      if (!mounted) return;
      if (refresh) await _refresh();
      setState(() => _message = result);
    } catch (error) {
      if (!mounted) return;
      setState(() => _message = '$label失败：$error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _exportEad() => _run('正在导出 EAD', () async {
        final accession = _accessionId;
        if (accession == null) throw StateError('档案批次尚未就绪');
        final xml = _platform.exportEadDescription(accession);
        final saver = TextSaverFactory.instance;
        if (!saver.supported) {
          await Clipboard.setData(ClipboardData(text: xml));
          return 'EAD XML 已复制到剪贴板';
        }
        final picked = await FilePickerFactory.instance.pick(
          PickerRequest(
            title: '导出 EAD2002 XML',
            extensions: const ['xml'],
            suggestedName: 'archive7-$accession.xml',
          ),
          PickerMode.save,
        );
        if (picked.isEmpty) return '已取消导出';
        final saved = await saver.save(picked.single.path, xml);
        if (!saved.ok) throw StateError(saved.message);
        return 'EAD 已导出：${saved.path}';
      }, refresh: false);

  Future<void> _exportPackage() async {
    final parent = await FilePickerFactory.instance.pick(
      const PickerRequest(title: '选择标准包输出父目录'),
      PickerMode.directory,
    );
    if (parent.isEmpty || !mounted) return;
    await _run('正在导出标准 SIP/AIP', () async {
      final accession = _accessionId;
      if (accession == null) throw StateError('档案批次尚未就绪');
      final result = await _platform.exportStandardPackage(
          accession, _packageType, Directory(parent.single.path));
      if (mounted) setState(() => _validation = result.validation);
      return '标准包已生成：${result.record.rootPath}';
    });
  }

  Future<void> _validateOnly() async {
    final bundle = await FilePickerFactory.instance.pick(
      const PickerRequest(title: '选择要进行 XSD/PREMIS 形式化校验的标准包'),
      PickerMode.directory,
    );
    if (bundle.isEmpty || !mounted) return;
    await _run('正在执行 XSD/PREMIS 形式化校验', () async {
      final validation = await _platform.validateStandardPackage(
        Directory(bundle.single.path),
        _packageType,
      );
      if (mounted) setState(() => _validation = validation);
      return validation.formalValid
          ? '形式化校验通过：EAD2002 / METS 1.12.1 / PREMIS 2.0 / BagIt 0.97'
          : validation.schemaValidated
              ? '形式化校验失败：${validation.schemaErrors.join(';')}'
              : '结构校验完成，但 XSD 校验未执行：${validation.schemaWarnings.join(';')}';
    }, refresh: false);
  }

  Future<void> _importPackage() async {
    final bundle = await FilePickerFactory.instance.pick(
      const PickerRequest(title: '选择标准 SIP/AIP 包目录'),
      PickerMode.directory,
    );
    if (bundle.isEmpty || !mounted) return;
    await _run('正在校验并导入标准包', () async {
      final directory = Directory(bundle.single.path);
      final validation =
          await _platform.validateStandardPackage(directory, _packageType);
      if (mounted) setState(() => _validation = validation);
      if (!validation.valid) {
        throw StateError(validation.errors.join('; '));
      }
      if (!mounted) return '已取消导入';
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('确认导入标准包'),
          content: Text('将创建新的档案批次，保留原档号、层级与对象哈希。\n'
              '${validation.fileCount} 个文件 · ${AppState.fmtBytes(validation.totalBytes)}'),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('取消')),
            FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: const Text('导入')),
          ],
        ),
      );
      if (confirmed != true) return '已取消导入';
      final result = await _platform.importStandardPackage(
          directory, _packageType, 'repository-local');
      return '导入完成：${result.units.length} 个单元 · ${result.objects.length} 个对象';
    });
  }

  Future<void> _index() => _run('正在建立全文/OCR 索引', () async {
        final run = await _platform.indexProfessionalContent(
          widget.unitId,
          onProgress: (progress) {
            if (mounted) {
              setState(
                  () => _message = '内容索引 ${progress.done}/${progress.total}');
            }
          },
        );
        setState(() => _indexRun = run);
        return '索引完成：新增 ${run.indexed}，未变化 ${run.unchanged}，'
            '跳过 ${run.skipped}，失败 ${run.failed}';
      });

  Future<void> _searchContent() async {
    final query = _search.text.trim();
    if (query.isEmpty) return;
    await _run('正在检索档案内容', () async {
      final hits = await _platform.searchProfessionalContent(query);
      setState(() => _hits = hits);
      return '找到 ${hits.length} 个档案单元';
    }, refresh: false);
  }

  Future<void> _requestAccess() => _run('正在提交利用申请', () async {
        final request = await _platform.requestDipAccess(
          widget.unitId,
          _reason.text,
          watermark: _watermark.text,
          expiresAt: _expiresAt,
        );
        return '利用申请已提交：${request.id}';
      });

  Future<void> _approve(DipAccessRequest request) => _run('正在审批利用申请', () async {
        await _platform.approveDipAccess(request.id);
        return '利用申请已批准';
      });

  Future<void> _reject(DipAccessRequest request) async {
    final reason = await _askText('驳回利用申请', '请填写驳回原因');
    if (reason == null || reason.trim().isEmpty || !mounted) return;
    await _run('正在驳回利用申请', () async {
      await _platform.rejectDipAccess(request.id, reason);
      return '利用申请已驳回';
    });
  }

  Future<void> _revoke(DipAccessRequest request) => _run('正在撤销利用授权', () async {
        await _platform.revokeDipAccess(request.id);
        return '利用授权已撤销';
      });

  Future<void> _createDip(DipAccessRequest request) =>
      _run('正在生成受控 DIP', () async {
        final result = await _platform.createDip(widget.unitId,
            accessRequestId: request.id);
        return 'DIP 已生成：${result.package.rootPath}';
      });

  Future<String?> _askText(String title, String hint) async {
    var text = '';
    final result = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: TextField(
          autofocus: true,
          onChanged: (value) => text = value,
          decoration: InputDecoration(hintText: hint),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context), child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(context, text.trim()),
              child: const Text('确认')),
        ],
      ),
    );
    return result;
  }

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    return AlertDialog(
      backgroundColor: a7.panel,
      contentPadding: const EdgeInsets.all(18),
      content: SizedBox(
        width: 860,
        height: 720,
        child: DefaultTabController(
          length: 3,
          child: Column(
            children: [
              Row(
                children: [
                  Icon(Icons.swap_horiz_outlined, color: a7.brand),
                  const SizedBox(width: 8),
                  Text('互操作与内容利用',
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
              if (_busy) const LinearProgressIndicator(minHeight: 2),
              if (_message.isNotEmpty)
                Container(
                  width: double.infinity,
                  margin: const EdgeInsets.only(top: 8),
                  padding: const EdgeInsets.all(10),
                  color: a7.panel2,
                  child: Text(_message,
                      style: TextStyle(fontSize: 11.5, color: a7.t2)),
                ),
              const SizedBox(height: 10),
              TabBar(
                isScrollable: true,
                labelColor: a7.brand,
                unselectedLabelColor: a7.t3,
                tabs: const [
                  Tab(text: 'EAD / METS / PREMIS'),
                  Tab(text: '全文 / OCR'),
                  Tab(text: 'DIP 利用'),
                ],
              ),
              const SizedBox(height: 10),
              Expanded(
                child: !_loaded
                    ? const Center(child: CircularProgressIndicator())
                    : TabBarView(children: [
                        _standardsTab(),
                        _contentTab(),
                        _dipTab(),
                      ]),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _standardsTab() => ListView(
        padding: const EdgeInsets.only(bottom: 16),
        children: [
          _section('标准描述与包'),
          _panel(Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('形式化 profile：EAD2002 XSD＋METS 1.12.1 XSD＋'
                  'PREMIS v2.0 XSD＋BagIt 0.97。执行结构、引用、哈希和 XSD 校验；'
                  'xmllint 不可用时明确标记为未执行形式化校验。'),
              const SizedBox(height: 10),
              DropdownButton<StandardPackageType>(
                value: _packageType,
                items: const [
                  DropdownMenuItem(
                      value: StandardPackageType.sip, child: Text('SIP')),
                  DropdownMenuItem(
                      value: StandardPackageType.aip, child: Text('AIP')),
                ],
                onChanged: _busy
                    ? null
                    : (value) {
                        if (value != null) setState(() => _packageType = value);
                      },
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  OutlinedButton.icon(
                    onPressed: _enabled() ? _exportEad : null,
                    icon: const Icon(Icons.description_outlined, size: 16),
                    label: const Text('导出 EAD'),
                  ),
                  FilledButton.icon(
                    onPressed: _enabled(write: true) ? _exportPackage : null,
                    icon: const Icon(Icons.archive_outlined, size: 16),
                    label: const Text('导出标准包'),
                  ),
                  OutlinedButton.icon(
                    key: const ValueKey('validate-standard-formal'),
                    onPressed: _enabled() ? _validateOnly : null,
                    icon: const Icon(Icons.rule_outlined),
                    label: const Text('XSD/PREMIS 形式化校验'),
                  ),
                  OutlinedButton.icon(
                    onPressed: _enabled(write: true) ? _importPackage : null,
                    icon: const Icon(Icons.input_outlined, size: 16),
                    label: const Text('校验并导入'),
                  ),
                ],
              ),
            ],
          )),
          if (_validation != null) ...[
            const SizedBox(height: 14),
            _section('最近形式化校验结果'),
            _panel(Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(_validation!.formalValid
                    ? 'XSD/PREMIS/BagIt 形式化校验通过'
                    : _validation!.schemaValidated
                        ? 'XSD/PREMIS 形式化校验失败'
                        : '结构校验完成，XSD 校验未执行'),
                if (_validation!.schemaVersions.isNotEmpty)
                  Text(_validation!.schemaVersions.entries
                      .map((entry) => '${entry.key} ${entry.value}')
                      .join(' · ')),
                ..._validation!.schemaErrors.map(Text.new),
                ..._validation!.schemaWarnings.map(Text.new),
              ],
            )),
          ],
          const SizedBox(height: 14),
          _section('最近互操作记录'),
          if (_packages.isEmpty) _empty('暂无标准包导入导出记录。'),
          for (final package in _packages.take(10))
            ListTile(
              dense: true,
              leading: Icon(package.direction == StandardPackageDirection.export
                  ? Icons.upload_outlined
                  : Icons.download_outlined),
              title: Text('${package.packageType.name.toUpperCase()} · '
                  '${package.direction == StandardPackageDirection.export ? '导出' : '导入'}'),
              subtitle: Text(package.rootPath),
            ),
        ],
      );

  Widget _contentTab() => ListView(
        padding: const EdgeInsets.only(bottom: 16),
        children: [
          _section('专业档案全文索引'),
          _panel(Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('已索引内容对象：${_platform.indexedProfessionalContentCount}'),
              const SizedBox(height: 8),
              FilledButton.icon(
                onPressed: _enabled(write: true) ? _index : null,
                icon: const Icon(Icons.manage_search_outlined, size: 16),
                label: const Text('建立／更新全文与 OCR 索引'),
              ),
              if (_indexRun != null) ...[
                const SizedBox(height: 8),
                Text('新增 ${_indexRun!.indexed} · 未变化 ${_indexRun!.unchanged} · '
                    '跳过 ${_indexRun!.skipped} · 失败 ${_indexRun!.failed}'),
              ],
            ],
          )),
          const SizedBox(height: 14),
          TextField(
            controller: _search,
            decoration: InputDecoration(
              labelText: '检索档案正文',
              suffixIcon: IconButton(
                onPressed: _busy ? null : _searchContent,
                icon: const Icon(Icons.search),
              ),
            ),
            onSubmitted: (_) => _searchContent(),
          ),
          const SizedBox(height: 10),
          if (_hits.isEmpty)
            _empty('尚无内容检索结果。')
          else
            for (final hit in _hits)
              Card(
                color: context.a7.panel2,
                child: ListTile(
                  title: Text(hit.unit.title),
                  subtitle:
                      Text('${hit.unit.archiveNumber}\n${hit.matchedText}'),
                ),
              ),
        ],
      );

  Widget _dipTab() => ListView(
        padding: const EdgeInsets.only(bottom: 16),
        children: [
          _section('申请利用'),
          _panel(Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(
                controller: _reason,
                decoration: const InputDecoration(labelText: '利用事由'),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _watermark,
                decoration: const InputDecoration(labelText: 'DIP 水印文字'),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                children: [
                  OutlinedButton(
                    onPressed: _busy
                        ? null
                        : () async {
                            final value = await showDatePicker(
                              context: context,
                              initialDate:
                                  DateTime.now().add(const Duration(days: 1)),
                              firstDate: DateTime.now(),
                              lastDate: DateTime.now()
                                  .add(const Duration(days: 3650)),
                            );
                            if (value != null && mounted) {
                              setState(() => _expiresAt = value);
                            }
                          },
                    child: Text(_expiresAt == null
                        ? '设置有效期'
                        : '有效至 ${_expiresAt!.toIso8601String().split('T').first}'),
                  ),
                  FilledButton.icon(
                    onPressed: _enabled() ? _requestAccess : null,
                    icon: const Icon(Icons.request_page_outlined, size: 16),
                    label: const Text('提交利用申请'),
                  ),
                ],
              ),
            ],
          )),
          const SizedBox(height: 14),
          _section('利用申请与授权'),
          if (_requests.isEmpty) _empty('暂无利用申请。'),
          for (final request in _requests) _requestCard(request),
        ],
      );

  Widget _requestCard(DipAccessRequest request) => Card(
        color: context.a7.panel2,
        child: Padding(
          padding: const EdgeInsets.all(10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('${_dipStatus(request.status)} · ${request.requestedBy}'),
              Text(request.reason),
              if (request.watermark != null) Text('水印：${request.watermark}'),
              if (request.requestedExpiresAt != null)
                Text('有效期至：${request.requestedExpiresAt!.toIso8601String()}'),
              const SizedBox(height: 6),
              Wrap(
                spacing: 4,
                runSpacing: 4,
                children: [
                  if (request.status == DipAccessStatus.requested &&
                      _canWrite) ...[
                    TextButton.icon(
                      onPressed: _enabled(write: true)
                          ? () => _approve(request)
                          : null,
                      icon: const Icon(Icons.verified_outlined, size: 15),
                      label: const Text('批准'),
                    ),
                    TextButton.icon(
                      onPressed:
                          _enabled(write: true) ? () => _reject(request) : null,
                      icon: const Icon(Icons.cancel_outlined, size: 15),
                      label: const Text('驳回'),
                    ),
                  ],
                  if (request.status == DipAccessStatus.approved) ...[
                    FilledButton.icon(
                      onPressed: _enabled() ? () => _createDip(request) : null,
                      icon: const Icon(Icons.ios_share_outlined, size: 15),
                      label: const Text('生成 DIP'),
                    ),
                    if (_canWrite)
                      TextButton.icon(
                        onPressed: _enabled(write: true)
                            ? () => _revoke(request)
                            : null,
                        icon: const Icon(Icons.block_outlined, size: 15),
                        label: const Text('撤销'),
                      ),
                  ],
                ],
              ),
            ],
          ),
        ),
      );

  Widget _section(String title) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Text(title,
            style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                color: context.a7.t1)),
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

  Widget _empty(String text) => Padding(
        padding: const EdgeInsets.all(12),
        child:
            Text(text, style: TextStyle(fontSize: 11.5, color: context.a7.t3)),
      );

  String _dipStatus(DipAccessStatus status) => switch (status) {
        DipAccessStatus.requested => '待审批',
        DipAccessStatus.approved => '已批准',
        DipAccessStatus.rejected => '已驳回',
        DipAccessStatus.expired => '已过期',
        DipAccessStatus.revoked => '已撤销',
      };
}
