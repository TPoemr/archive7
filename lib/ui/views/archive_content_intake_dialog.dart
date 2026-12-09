import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/archive/archive_models.dart';
import '../../core/archive/archive_platform.dart';
import '../../core/picker/file_picker.dart';
import '../../core/picker/file_picker_factory.dart';
import '../../core/state/app_state.dart';
import '../../core/theme/theme_extension.dart';

class ArchiveContentIntakeDialog extends StatefulWidget {
  const ArchiveContentIntakeDialog({super.key, required this.unitId});

  final String unitId;

  @override
  State<ArchiveContentIntakeDialog> createState() =>
      _ArchiveContentIntakeDialogState();
}

class _ArchiveContentIntakeDialogState extends State<ArchiveContentIntakeDialog>
    with SingleTickerProviderStateMixin {
  late final TabController _tabs;
  final _title = TextEditingController();
  final _fondsCode = TextEditingController(text: 'INTAKE');
  final _seriesCode = TextEditingController(text: 'SOURCE');
  final _dpi = TextEditingController(text: '300');

  List<Repository> _repositories = const [];
  List<ContentIntakeRecord> _intakes = const [];
  List<ClassificationSuggestion> _suggestions = const [];
  List<String> _scanners = const [];
  String? _repositoryId;
  String? _scanner;
  AccessLevel _accessLevel = AccessLevel.internal;
  ScanColorMode _scanMode = ScanColorMode.color;
  ScanOutputFormat _scanFormat = ScanOutputFormat.png;
  bool _acknowledgeDegraded = true;
  bool _requireAntivirus = false;
  bool _busy = false;
  String _message = '';

  ArchivePlatform get _platform => context.read<AppState>().archivePlatform;
  bool get _canWrite => _platform.currentRole != ArchiveRole.reader;
  bool _enabled({bool write = false}) => !_busy && (!write || _canWrite);

  @override
  void initState() {
    super.initState();
    _tabs = TabController(length: 2, vsync: this);
    _refresh();
  }

  @override
  void dispose() {
    _tabs.dispose();
    _title.dispose();
    _fondsCode.dispose();
    _seriesCode.dispose();
    _dpi.dispose();
    super.dispose();
  }

  Future<void> _refresh() async {
    try {
      final repositories = _platform.repositories;
      final intakes = _platform.contentIntakes(limit: 100);
      final suggestions = _platform.classificationSuggestions(
        status: ClassificationSuggestionStatus.pending,
        limit: 100,
      );
      if (!mounted) return;
      setState(() {
        _repositories = repositories;
        _repositoryId ??= repositories.isEmpty ? null : repositories.first.id;
        _intakes = intakes;
        _suggestions = suggestions;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _message = '读取内容接入状态失败：$error';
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

  ArchiveContentIntakeOptions get _options => ArchiveContentIntakeOptions(
        repositoryId: _repositoryId ?? '',
        actor: '',
        fondsCode: _fondsCode.text.trim(),
        seriesCode: _seriesCode.text.trim(),
        accessLevel: _accessLevel,
        acknowledgeDegraded: _acknowledgeDegraded,
        requireAntivirus: _requireAntivirus,
        title: _title.text.trim(),
      );

  Future<void> _importEmail() async {
    final picked = await FilePickerFactory.instance.pick(
      const PickerRequest(
        title: '选择 EML 邮件',
        extensions: ['eml', 'oft'],
      ),
      PickerMode.file,
    );
    if (picked.isEmpty || !mounted) return;
    final file = File(picked.single.path);
    await _run('正在解析并归档邮件', () async {
      final record = await _platform.importEmailContent(file, _options);
      return _intakeMessage(record);
    });
  }

  Future<void> _importOa() async {
    final picked = await FilePickerFactory.instance.pick(
      const PickerRequest(title: '选择 OA 导出包目录'),
      PickerMode.directory,
    );
    if (picked.isEmpty || !mounted) return;
    final directory = Directory(picked.single.path);
    await _run('正在校验并归档 OA 包', () async {
      final record = await _platform.importOaContent(directory, _options);
      return _intakeMessage(record);
    });
  }

  Future<void> _discoverScanners() => _run('正在检测 SANE 扫描仪', () async {
        final devices = await _platform.discoverContentScanners();
        if (!mounted) return '已取消';
        setState(() {
          _scanners = devices;
          _scanner = devices.contains(_scanner) ? _scanner : devices.first;
        });
        return '检测到 ${devices.length} 台扫描仪';
      }, refresh: false);

  Future<void> _captureScan() async {
    final device = _scanner;
    final dpi = int.tryParse(_dpi.text.trim());
    if (device == null) throw StateError('请先检测并选择扫描仪');
    if (dpi == null) throw StateError('扫描分辨率无效');
    await _run('正在扫描并归档', () async {
      final record = await _platform.captureScannerContent(
        device,
        _options,
        dpi: dpi,
        mode: _scanMode,
        format: _scanFormat,
      );
      return _intakeMessage(record);
    });
  }

  Future<void> _importScannedFiles() async {
    final picked = await FilePickerFactory.instance.pick(
      const PickerRequest(
        title: '选择扫描仪输出的图片或 PDF',
        extensions: ['png', 'jpg', 'jpeg', 'tif', 'tiff', 'pdf', 'bmp'],
      ),
      PickerMode.multiple,
    );
    if (picked.isEmpty || !mounted) return;
    final files = picked.map((item) => File(item.path)).toList(growable: false);
    await _run('正在归档扫描文件', () async {
      final record = await _platform.importScannedFiles(files, _options);
      return _intakeMessage(record);
    });
  }

  Future<void> _generateSuggestions() => _run('正在生成分类建议', () async {
        final generated =
            await _platform.regenerateClassificationSuggestions(null);
        return '已生成或复用 ${generated.length} 条待审建议';
      });

  Future<void> _accept(ClassificationSuggestion suggestion) =>
      _run('正在采纳分类建议', () async {
        final result = await _platform.reviewClassificationSuggestion(
          suggestion.id,
          accept: true,
        );
        return '分类建议已${_reviewLabel(result.status)}';
      });

  Future<void> _correct(ClassificationSuggestion suggestion) async {
    final correction = await showDialog<Map<String, Object?>>(
      context: context,
      builder: (context) => _CorrectionDialog(suggestion: suggestion),
    );
    if (correction == null || !mounted) return;
    await _run('正在保存人工纠偏', () async {
      final result = await _platform.reviewClassificationSuggestion(
        suggestion.id,
        accept: true,
        title: correction['title'] as String,
        category: correction['category'] as String,
        keywords: (correction['keywords'] as List).cast<String>(),
        accessLevel: correction['accessLevel'] as AccessLevel,
      );
      return '分类建议已${_reviewLabel(result.status)}';
    });
  }

  Future<void> _reject(ClassificationSuggestion suggestion) async {
    final reason = await _askReason();
    if (reason == null || !mounted) return;
    await _run('正在驳回分类建议', () async {
      final result = await _platform.reviewClassificationSuggestion(
        suggestion.id,
        accept: false,
        note: reason,
      );
      return '分类建议已${_reviewLabel(result.status)}';
    });
  }

  Future<String?> _askReason() {
    var reason = '';
    return showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('驳回分类建议'),
        content: TextField(
          autofocus: true,
          minLines: 2,
          maxLines: 4,
          onChanged: (value) => reason = value,
          decoration: const InputDecoration(labelText: '驳回原因'),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context), child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(context, reason.trim()),
              child: const Text('确认驳回')),
        ],
      ),
    );
  }

  Future<void> _showProof(ContentIntakeRecord record) async {
    Object? proof;
    try {
      proof = const JsonDecoder().convert(record.proofJson);
    } catch (_) {
      proof = record.proofJson;
    }
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('来源证明'),
        content: SizedBox(
          width: 640,
          child: SingleChildScrollView(
            child: SelectableText(
              const JsonEncoder.withIndent('  ').convert(proof),
            ),
          ),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context), child: const Text('关闭')),
        ],
      ),
    );
  }

  static String _intakeMessage(ContentIntakeRecord record) =>
      record.status == ContentIntakeStatus.ingested
          ? '内容接入完成：${record.id} · ${record.objectIds.length} 个对象'
          : '内容接入失败并已记录：${record.id}\n${record.error}';

  static String _reviewLabel(ClassificationSuggestionStatus status) =>
      switch (status) {
        ClassificationSuggestionStatus.accepted => '采纳',
        ClassificationSuggestionStatus.corrected => '纠偏',
        ClassificationSuggestionStatus.rejected => '驳回',
        ClassificationSuggestionStatus.pending => '保留待审',
      };

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    return Dialog(
      insetPadding: const EdgeInsets.all(24),
      child: SizedBox(
        width: 1080,
        height: 820,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 16, 20, 0),
              child: Row(
                children: [
                  const Icon(Icons.input_outlined),
                  const SizedBox(width: 10),
                  const Text('内容接入与分类审核',
                      style:
                          TextStyle(fontSize: 18, fontWeight: FontWeight.w600)),
                  const Spacer(),
                  IconButton(
                      onPressed: () => Navigator.pop(context),
                      icon: const Icon(Icons.close)),
                ],
              ),
            ),
            TabBar(
              controller: _tabs,
              tabs: const [
                Tab(text: '邮箱 / OA / 扫描仪'),
                Tab(text: '分类建议与人工纠偏'),
              ],
            ),
            if (_message.isNotEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 10, 20, 0),
                child: _panel(Text(_message,
                    style: TextStyle(fontSize: 11, color: a7.t2))),
              ),
            Expanded(
              child: TabBarView(
                controller: _tabs,
                children: [_intakeTab(), _classificationTab()],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _intakeTab() => ListView(
        padding: const EdgeInsets.all(20),
        children: [
          if (!_canWrite) _panel(const Text('只读：可查看来源记录，不能接入内容或修改分类。')),
          _sectionTitle('入库参数'),
          _panel(Column(
            children: [
              Wrap(
                spacing: 12,
                runSpacing: 12,
                children: [
                  SizedBox(
                    width: 250,
                    child: DropdownButtonFormField<String>(
                      value: _repositoryId,
                      decoration: const InputDecoration(labelText: '档案库'),
                      items: [
                        for (final repository in _repositories)
                          DropdownMenuItem(
                              value: repository.id,
                              child: Text(repository.name)),
                      ],
                      onChanged: _enabled(write: true)
                          ? (value) => setState(() => _repositoryId = value)
                          : null,
                    ),
                  ),
                  SizedBox(
                    width: 260,
                    child: TextField(
                      controller: _title,
                      enabled: _enabled(write: true),
                      decoration: const InputDecoration(labelText: '批次题名（可选）'),
                    ),
                  ),
                  SizedBox(
                    width: 150,
                    child: TextField(
                      controller: _fondsCode,
                      enabled: _enabled(write: true),
                      decoration: const InputDecoration(labelText: '全宗代码'),
                    ),
                  ),
                  SizedBox(
                    width: 150,
                    child: TextField(
                      controller: _seriesCode,
                      enabled: _enabled(write: true),
                      decoration: const InputDecoration(labelText: '系列代码'),
                    ),
                  ),
                  SizedBox(
                    width: 180,
                    child: DropdownButtonFormField<AccessLevel>(
                      value: _accessLevel,
                      decoration: const InputDecoration(labelText: '默认访问级别'),
                      items: [
                        for (final level in AccessLevel.values)
                          DropdownMenuItem(
                              value: level, child: Text(_accessLabel(level))),
                      ],
                      onChanged: _enabled(write: true)
                          ? (value) => setState(() =>
                              _accessLevel = value ?? AccessLevel.internal)
                          : null,
                    ),
                  ),
                ],
              ),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('确认格式/安全工具不可用时的降级入库'),
                value: _acknowledgeDegraded,
                onChanged: _enabled(write: true)
                    ? (value) =>
                        setState(() => _acknowledgeDegraded = value ?? false)
                    : null,
              ),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('要求完成杀毒扫描，否则拒绝入库'),
                value: _requireAntivirus,
                onChanged: _enabled(write: true)
                    ? (value) =>
                        setState(() => _requireAntivirus = value ?? false)
                    : null,
              ),
            ],
          )),
          const SizedBox(height: 14),
          _sectionTitle('邮箱接入'),
          _panel(Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('支持 .eml/.oft：保留原始 MIME，提取可检索正文和全部附件；'
                  '不连接邮箱账号，也不自动下载或解密邮件。'),
              const SizedBox(height: 10),
              FilledButton.icon(
                key: const ValueKey('import-email'),
                onPressed: _enabled(write: true) ? _importEmail : null,
                icon: const Icon(Icons.mark_email_unread_outlined),
                label: const Text('选择邮件并归档'),
              ),
            ],
          )),
          const SizedBox(height: 14),
          _sectionTitle('OA 接入'),
          _panel(Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('选择包含 oa-manifest.json 与 payload/ 的厂商中立 OA 导出包；'
                  '逐项校验路径、文件集合、大小和 SHA-256，外部 public 标记会降为 internal。'),
              const SizedBox(height: 10),
              FilledButton.icon(
                key: const ValueKey('import-oa'),
                onPressed: _enabled(write: true) ? _importOa : null,
                icon: const Icon(Icons.business_outlined),
                label: const Text('选择 OA 包并归档'),
              ),
            ],
          )),
          const SizedBox(height: 14),
          _sectionTitle('扫描仪接入'),
          _panel(Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('Linux 通过 SANE scanimage 实采，单次一页；Windows/macOS 可使用'
                  '“导入扫描文件”。设备驱动、权限和硬件可用性由本机 SANE 决定。'),
              const SizedBox(height: 10),
              Wrap(
                spacing: 10,
                runSpacing: 10,
                children: [
                  OutlinedButton.icon(
                    key: const ValueKey('discover-scanners'),
                    onPressed: _enabled(write: true) ? _discoverScanners : null,
                    icon: const Icon(Icons.usb_outlined),
                    label: const Text('检测扫描仪'),
                  ),
                  if (_scanners.isNotEmpty)
                    SizedBox(
                      width: 280,
                      child: DropdownButtonFormField<String>(
                        value: _scanner,
                        decoration: const InputDecoration(labelText: '扫描设备'),
                        items: [
                          for (final device in _scanners)
                            DropdownMenuItem(
                                value: device, child: Text(device)),
                        ],
                        onChanged: _enabled(write: true)
                            ? (value) => setState(() => _scanner = value)
                            : null,
                      ),
                    ),
                  SizedBox(
                    width: 130,
                    child: TextField(
                      controller: _dpi,
                      enabled: _enabled(write: true),
                      keyboardType: TextInputType.number,
                      decoration: const InputDecoration(labelText: 'DPI'),
                    ),
                  ),
                  SizedBox(
                    width: 150,
                    child: DropdownButtonFormField<ScanColorMode>(
                      value: _scanMode,
                      decoration: const InputDecoration(labelText: '色彩'),
                      items: const [
                        DropdownMenuItem(
                            value: ScanColorMode.color, child: Text('彩色')),
                        DropdownMenuItem(
                            value: ScanColorMode.gray, child: Text('灰度')),
                        DropdownMenuItem(
                            value: ScanColorMode.lineart, child: Text('黑白')),
                      ],
                      onChanged: _enabled(write: true)
                          ? (value) => setState(
                              () => _scanMode = value ?? ScanColorMode.color)
                          : null,
                    ),
                  ),
                  SizedBox(
                    width: 150,
                    child: DropdownButtonFormField<ScanOutputFormat>(
                      value: _scanFormat,
                      decoration: const InputDecoration(labelText: '格式'),
                      items: const [
                        DropdownMenuItem(
                            value: ScanOutputFormat.png, child: Text('PNG')),
                        DropdownMenuItem(
                            value: ScanOutputFormat.tiff, child: Text('TIFF')),
                        DropdownMenuItem(
                            value: ScanOutputFormat.jpeg, child: Text('JPEG')),
                      ],
                      onChanged: _enabled(write: true)
                          ? (value) => setState(
                              () => _scanFormat = value ?? ScanOutputFormat.png)
                          : null,
                    ),
                  ),
                  FilledButton.icon(
                    key: const ValueKey('capture-scan'),
                    onPressed: _enabled(write: true) ? _captureScan : null,
                    icon: const Icon(Icons.document_scanner_outlined),
                    label: const Text('扫描并归档'),
                  ),
                  OutlinedButton.icon(
                    key: const ValueKey('import-scanned-files'),
                    onPressed:
                        _enabled(write: true) ? _importScannedFiles : null,
                    icon: const Icon(Icons.folder_open_outlined),
                    label: const Text('导入扫描文件'),
                  ),
                ],
              ),
            ],
          )),
          const SizedBox(height: 14),
          _sectionTitle('来源记录（${_intakes.length}）'),
          if (_intakes.isEmpty) _empty('暂无内容接入记录。'),
          for (final record in _intakes) _intakeCard(record),
        ],
      );

  Widget _classificationTab() => ListView(
        padding: const EdgeInsets.all(20),
        children: [
          _panel(Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('分类建议来自来源元数据、文件名和已建立的全文/OCR 索引；'
                  '不会自动改档、提升公开级别或触发处置。采纳与纠偏均写入审计链。'),
              const SizedBox(height: 10),
              Wrap(
                spacing: 10,
                children: [
                  FilledButton.icon(
                    key: const ValueKey('generate-suggestions'),
                    onPressed:
                        _enabled(write: true) ? _generateSuggestions : null,
                    icon: const Icon(Icons.auto_awesome_outlined),
                    label: const Text('生成／复用分类建议'),
                  ),
                  if (widget.unitId.isNotEmpty)
                    Text('当前档案单元：${widget.unitId}',
                        style: TextStyle(fontSize: 10.5, color: context.a7.t3)),
                ],
              ),
            ],
          )),
          const SizedBox(height: 14),
          _sectionTitle('待人工审核（${_suggestions.length}）'),
          if (_suggestions.isEmpty) _empty('暂无待审分类建议。'),
          for (final suggestion in _suggestions) _suggestionCard(suggestion),
        ],
      );

  Widget _intakeCard(ContentIntakeRecord record) => Card(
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
                  Chip(label: Text(_sourceLabel(record.sourceType))),
                  Chip(label: Text(_intakeStatusLabel(record.status))),
                  Text(record.title,
                      style: const TextStyle(fontWeight: FontWeight.w600)),
                ],
              ),
              _kv('记录 ID', record.id),
              _kv('来源标识', record.sourceRef),
              _kv('对象 / 单元',
                  '${record.objectIds.length} / ${record.unitIds.length}'),
              _kv('证明 SHA-256', record.proofSha256),
              if (record.error.isNotEmpty)
                Text(record.error,
                    style: TextStyle(fontSize: 11, color: context.a7.amber)),
              const SizedBox(height: 8),
              OutlinedButton.icon(
                onPressed: _enabled() ? () => _showProof(record) : null,
                icon: const Icon(Icons.receipt_long_outlined),
                label: const Text('查看来源证明'),
              ),
            ],
          ),
        ),
      );

  Widget _suggestionCard(ClassificationSuggestion suggestion) => Card(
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
                  Chip(label: Text(suggestion.suggestedCategory)),
                  Chip(
                      label: Text(
                          '建议强度 ${(suggestion.confidence * 100).round()}%')),
                  Chip(
                      label:
                          Text(_accessLabel(suggestion.suggestedAccessLevel))),
                ],
              ),
              Text(suggestion.suggestedTitle,
                  style: const TextStyle(
                      fontSize: 14, fontWeight: FontWeight.w600)),
              const SizedBox(height: 6),
              _kv('档案单元', suggestion.unitId),
              _kv('建议关键词', suggestion.suggestedKeywords.join('、')),
              for (final reason in suggestion.reasons)
                Text('· $reason',
                    style: TextStyle(fontSize: 11, color: context.a7.t2)),
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  FilledButton.icon(
                    key: ValueKey('suggestion-accept-${suggestion.id}'),
                    onPressed: _enabled(write: true)
                        ? () => _accept(suggestion)
                        : null,
                    icon: const Icon(Icons.check_outlined),
                    label: const Text('采纳'),
                  ),
                  OutlinedButton.icon(
                    key: ValueKey('suggestion-correct-${suggestion.id}'),
                    onPressed: _enabled(write: true)
                        ? () => _correct(suggestion)
                        : null,
                    icon: const Icon(Icons.edit_outlined),
                    label: const Text('纠偏'),
                  ),
                  OutlinedButton.icon(
                    key: ValueKey('suggestion-reject-${suggestion.id}'),
                    onPressed: _enabled(write: true)
                        ? () => _reject(suggestion)
                        : null,
                    icon: const Icon(Icons.close_outlined),
                    label: const Text('驳回'),
                  ),
                ],
              ),
            ],
          ),
        ),
      );

  Widget _sectionTitle(String title) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Text(title,
            style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
      );

  Widget _panel(Widget child) => Container(
        width: double.infinity,
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: context.a7.panel2,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: context.a7.line),
        ),
        child: child,
      );

  Widget _kv(String key, String value) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 3),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
                width: 110,
                child: Text(key,
                    style: TextStyle(fontSize: 10.5, color: context.a7.t3))),
            Expanded(
                child: Text(value,
                    style: TextStyle(fontSize: 11, color: context.a7.t2))),
          ],
        ),
      );

  Widget _empty(String text) => Padding(
        padding: const EdgeInsets.all(18),
        child: Text(text, style: TextStyle(color: context.a7.t3)),
      );

  static String _sourceLabel(ContentSourceType type) => switch (type) {
        ContentSourceType.email => '邮箱',
        ContentSourceType.oa => 'OA',
        ContentSourceType.scanner => '扫描仪',
        ContentSourceType.manual => '人工导入',
      };

  static String _intakeStatusLabel(ContentIntakeStatus status) =>
      switch (status) {
        ContentIntakeStatus.received => '已接收',
        ContentIntakeStatus.ingested => '已归档',
        ContentIntakeStatus.failed => '失败',
      };

  static String _accessLabel(AccessLevel level) => switch (level) {
        AccessLevel.internal => '内部',
        AccessLevel.restricted => '受限',
        AccessLevel.confidential => '秘密',
        AccessLevel.public => '公开',
      };
}

class _CorrectionDialog extends StatefulWidget {
  const _CorrectionDialog({required this.suggestion});

  final ClassificationSuggestion suggestion;

  @override
  State<_CorrectionDialog> createState() => _CorrectionDialogState();
}

class _CorrectionDialogState extends State<_CorrectionDialog> {
  late final TextEditingController _title;
  late final TextEditingController _category;
  late final TextEditingController _keywords;
  late AccessLevel _access;

  @override
  void initState() {
    super.initState();
    _title = TextEditingController(text: widget.suggestion.suggestedTitle);
    _category =
        TextEditingController(text: widget.suggestion.suggestedCategory);
    _keywords = TextEditingController(
        text: widget.suggestion.suggestedKeywords.join(','));
    _access = widget.suggestion.suggestedAccessLevel;
  }

  @override
  void dispose() {
    _title.dispose();
    _category.dispose();
    _keywords.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: const Text('人工纠偏'),
        content: SizedBox(
          width: 520,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: _title,
                  decoration: const InputDecoration(labelText: '题名'),
                ),
                TextField(
                  controller: _category,
                  decoration: const InputDecoration(labelText: '分类'),
                ),
                TextField(
                  controller: _keywords,
                  minLines: 2,
                  maxLines: 4,
                  decoration: const InputDecoration(labelText: '关键词（逗号分隔）'),
                ),
                DropdownButtonFormField<AccessLevel>(
                  value: _access,
                  decoration: const InputDecoration(labelText: '访问级别'),
                  items: [
                    for (final level in AccessLevel.values)
                      DropdownMenuItem(
                          value: level,
                          child: Text(
                              _ArchiveContentIntakeDialogState._accessLabel(
                                  level))),
                  ],
                  onChanged: (value) =>
                      setState(() => _access = value ?? _access),
                ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context), child: const Text('取消')),
          FilledButton(
            onPressed: () {
              final keywords = _keywords.text
                  .split(RegExp(r'[,，;；\n]+'))
                  .map((value) => value.trim())
                  .where((value) => value.isNotEmpty)
                  .toList(growable: false);
              Navigator.pop(context, {
                'title': _title.text.trim(),
                'category': _category.text.trim(),
                'keywords': keywords,
                'accessLevel': _access,
              });
            },
            child: const Text('保存纠偏'),
          ),
        ],
      );
}
