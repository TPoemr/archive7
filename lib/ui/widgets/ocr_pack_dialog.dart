import 'package:flutter/material.dart';

import '../../core/search/ocr_language_catalog.dart';
import '../../core/state/preferences_service.dart';
import '../../core/theme/theme_extension.dart';

/// OCR 语言包管理对话框。
///
/// 语言数据按需下载，不随安装包分发：
/// - 可选模型：fast / standard / best；
/// - 可选下载源：三个国内镜像 + 官方 GitHub + 自定义 HTTPS 模板；
/// - 下载后校验大小与 SHA-256 才安装。
class OcrPackDialog extends StatefulWidget {
  const OcrPackDialog({
    super.key,
    required this.selected,
    required this.prefs,
  });

  final Set<String> selected;
  final PreferencesService prefs;

  @override
  State<OcrPackDialog> createState() => _OcrPackDialogState();
}

class _OcrPackDialogState extends State<OcrPackDialog> {
  final OcrLanguageManager _manager = OcrLanguageManager();
  final TextEditingController _customController = TextEditingController();
  late final Set<String> _picked = {...widget.selected};
  final Map<String, String> _busy = {};
  final Map<String, String> _errors = {};
  final Map<String, int> _progress = {};

  late String _sourceId;
  late String _customTemplate;
  static const _languageOrder = ['chi_sim', 'eng'];

  @override
  void initState() {
    super.initState();
    final prefs = widget.prefs;
    _sourceId = prefs.getString(PreferencesService.kOcrDownloadSource,
        fallback: OcrDownloadSource.ghproxyNet.id);
    _customTemplate = prefs.getString(
      PreferencesService.kOcrCustomSourceUrl,
      fallback: 'https://example.com/tessdata/{repo}/{lang}.traineddata',
    );
    _customController.text = _customTemplate;
  }

  @override
  void dispose() {
    _manager.dispose();
    _customController.dispose();
    super.dispose();
  }

  OcrDownloadSource get _source {
    if (_sourceId == 'custom') {
      return OcrDownloadSource.custom(_customController.text);
    }
    return OcrDownloadSource.byId(_sourceId);
  }

  Future<void> _saveSource(String id) async {
    setState(() => _sourceId = id);
    await widget.prefs
        .setString(PreferencesService.kOcrDownloadSource, id);
  }

  Future<void> _saveCustom() async {
    _customTemplate = _customController.text.trim();
    await widget.prefs.setString(
      PreferencesService.kOcrCustomSourceUrl,
      _customTemplate,
    );
  }

  Future<void> _install(OcrLanguagePack pack) async {
    final key = '${pack.code}_${pack.model.name}';
    if (_busy.containsKey(key)) return;
    final sourceError = _source.validate();
    if (sourceError != null) {
      setState(() => _errors[key] = sourceError);
      return;
    }
    if (_source.isCustom) await _saveCustom();

    setState(() {
      _busy[key] = '下载中';
      _errors.remove(key);
      _progress[key] = 0;
    });
    final result = await _manager.install(
      pack,
      source: _source,
      onProgress: (done, total) {
        if (!mounted) return;
        setState(() => _progress[key] = total > 0 ? done : 0);
      },
    );
    if (!mounted) return;
    setState(() {
      _busy.remove(key);
      _progress.remove(key);
      if (result.ok) {
        _errors.remove(key);
        _picked.add(pack.code);
      } else {
        _errors[key] = result.error ?? '下载失败';
      }
    });
  }

  Future<void> _uninstall(String code) async {
    if (_busy.containsKey(code)) return;
    final ok = await _manager.uninstall(code);
    if (!mounted) return;
    setState(() {
      if (ok) {
        _picked.remove(code);
        _errors.removeWhere((k, _) => k.startsWith('${code}_'));
      } else {
        _errors['${code}_remove'] = '删除失败，请检查文件权限';
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    return AlertDialog(
      title: const Text('OCR 语言包'),
      content: SizedBox(
        width: 500,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '语言数据不随应用分发。选择模型与下载源后按需下载，校验 SHA-256 才安装。'
              '同一语言只能装一种模型，切换会覆盖。',
              style: TextStyle(fontSize: 11.5, color: a7.t3),
            ),
            const SizedBox(height: 10),
            _sourceSelector(context),
            const SizedBox(height: 10),
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 360),
              child: SingleChildScrollView(
                child: Column(
                  children: [
                    for (final code in _languageOrder)
                      _languageCard(context, code),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, <String>[]),
          child: const Text('自动'),
        ),
        TextButton(
          onPressed: () => Navigator.pop(context, _picked.toList()),
          child: const Text('确定'),
        ),
      ],
    );
  }

  Widget _sourceSelector(BuildContext context) {
    final a7 = context.a7;
    final items = <DropdownMenuItem<String>>[
      for (final s in OcrDownloadSource.presets)
        DropdownMenuItem(value: s.id, child: Text(s.label)),
      const DropdownMenuItem(value: 'custom', child: Text('自定义 HTTPS 源…')),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Text('下载源', style: TextStyle(fontSize: 12, color: a7.t2)),
            const SizedBox(width: 10),
            Expanded(
              child: DropdownButton<String>(
                value: _sourceId,
                isExpanded: true,
                items: items,
                onChanged: (v) {
                  if (v != null) _saveSource(v);
                },
              ),
            ),
          ],
        ),
        if (_sourceId == 'custom') ...[
          const SizedBox(height: 6),
          TextField(
            controller: _customController,
            decoration: const InputDecoration(
              hintText: 'https://…/{repo}/{lang}.traineddata',
              isDense: true,
              border: OutlineInputBorder(),
            ),
            onChanged: (_) => _saveCustom(),
          ),
          const SizedBox(height: 4),
          Text(
            '需含 {repo}（模型仓库名）与 {lang}（语言代码）占位符。',
            style: TextStyle(fontSize: 10, color: a7.t4),
          ),
        ],
      ],
    );
  }

  Widget _languageCard(BuildContext context, String code) {
    final a7 = context.a7;
    final label = OcrLanguageCatalog.forLanguage(code).first.label;
    final installed = OcrLanguageCatalog.installedModel(code);
    final removeError = _errors['${code}_remove'];

    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(10, 8, 10, 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                SizedBox(
                  width: 24,
                  child: Checkbox(
                    value: installed != null && _picked.contains(code),
                    onChanged: installed == null
                        ? null
                        : (v) => setState(() {
                            if (v == true) {
                              _picked.add(code);
                            } else {
                              _picked.remove(code);
                            }
                          }),
                  ),
                ),
                Text(
                  label,
                  style: TextStyle(
                    fontSize: 13,
                    color: installed == null ? a7.t3 : a7.t1,
                  ),
                ),
                if (installed == null)
                  Padding(
                    padding: const EdgeInsets.only(left: 8),
                    child: Text(
                      '未安装',
                      style: TextStyle(fontSize: 10, color: a7.t4),
                    ),
                  ),
                const Spacer(),
                if (installed != null)
                  TextButton(
                    onPressed: () => _uninstall(code),
                    child: const Text('删除'),
                  ),
              ],
            ),
            for (final pack in OcrLanguageCatalog.forLanguage(code))
              _modelRow(context, pack, installed),
            if (removeError != null)
              Padding(
                padding: const EdgeInsets.only(left: 34, top: 2),
                child: Text(
                  removeError,
                  style: const TextStyle(fontSize: 10, color: Colors.red),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _modelRow(
    BuildContext context,
    OcrLanguagePack pack,
    OcrModel? installed,
  ) {
    final a7 = context.a7;
    final key = '${pack.code}_${pack.model.name}';
    final busy = _busy[key];
    final error = _errors[key];
    final done = _progress[key];
    final isCurrent = installed == pack.model;

    return Padding(
      padding: const EdgeInsets.only(left: 34, bottom: 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              SizedBox(
                width: 52,
                child: Text(
                  pack.model.label,
                  style: TextStyle(
                    fontSize: 12,
                    color: isCurrent ? a7.brand : a7.t2,
                  ),
                ),
              ),
              Text(
                '${pack.sizeLabel}${isCurrent ? ' · 当前已装' : ''}',
                style: TextStyle(fontSize: 10.5, color: a7.t4),
              ),
              const Spacer(),
              if (busy != null)
                SizedBox(
                  width: 60,
                  child: LinearProgressIndicator(
                    value: done == null || pack.size <= 0
                        ? null
                        : (done / pack.size).clamp(0.0, 1.0),
                  ),
                )
              else if (isCurrent)
                Text('当前模型', style: TextStyle(fontSize: 10.5, color: a7.t3))
              else
                TextButton(
                  onPressed: () => _install(pack),
                  child: Text(installed == null ? '下载' : '切换'),
                ),
            ],
          ),
          Text(
            pack.model.description,
            style: TextStyle(fontSize: 10, color: a7.t4),
          ),
          if (busy != null)
            Text(
              done == null
                  ? busy
                  : '$busy ${(done / 1024 / 1024).toStringAsFixed(1)} / ${pack.sizeLabel}',
              style: TextStyle(fontSize: 10, color: a7.t3),
            ),
          if (error != null)
            Text(
              error,
              style: const TextStyle(fontSize: 10, color: Colors.red),
            ),
        ],
      ),
    );
  }
}
