import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/download/iso_download_service.dart';
import '../../core/download/iso_source.dart';
import '../../core/download/providers/linux_sources.dart';
import '../../core/download/providers/official_url_source.dart';
import '../../core/download/providers/windows_iso_source.dart';
import '../../core/files/system_open_service.dart';

const _sourceLabels = <IsoSourceKind, String>{
  IsoSourceKind.officialUrl: '官方直链（手动填校验值）',
  IsoSourceKind.ubuntu: 'Ubuntu 官方目录',
  IsoSourceKind.debian: 'Debian 官方目录',
  IsoSourceKind.arch: 'Arch Linux 官方目录',
  IsoSourceKind.fedora: 'Fedora 官方目录',
  IsoSourceKind.uefiShell: 'UEFI Shell 官方发布',
  IsoSourceKind.windows: 'Windows 官方（半自动）',
};

/// USB 向导内的 ISO 下载对话框。
///
/// P0：官方直链 + 校验值；P1：发行版官方目录；P2：Windows 官方页面回填。
class IsoDownloadDialog extends StatefulWidget {
  const IsoDownloadDialog({super.key});

  @override
  State<IsoDownloadDialog> createState() => _IsoDownloadDialogState();
}

class _IsoDownloadDialogState extends State<IsoDownloadDialog> {
  final _url = TextEditingController();
  final _sha = TextEditingController();
  final _name = TextEditingController(text: 'official.iso');
  IsoSourceKind _source = IsoSourceKind.officialUrl;
  List<IsoCandidate> _candidates = const [];
  IsoCandidate? _selected;
  bool _busy = false;
  bool _loadingCatalog = false;
  bool _cancelled = false;
  int _done = 0;
  int _total = 0;
  String _error = '';

  @override
  void dispose() {
    _url.dispose();
    _sha.dispose();
    _name.dispose();
    super.dispose();
  }

  Future<void> _loadCatalog(IsoSourceKind kind) async {
    IsoSource? source;
    switch (kind) {
      case IsoSourceKind.ubuntu:
        source = UbuntuIsoSource();
      case IsoSourceKind.debian:
        source = DebianIsoSource();
      case IsoSourceKind.arch:
        source = ArchIsoSource();
      case IsoSourceKind.fedora:
        source = FedoraIsoSource();
      case IsoSourceKind.uefiShell:
        source = UefiShellIsoSource();
      default:
        source = null;
    }
    if (source == null) return;
    setState(() {
      _loadingCatalog = true;
      _error = '';
      _candidates = const [];
      _selected = null;
    });
    try {
      final list = await source.fetch();
      if (!mounted) return;
      setState(() {
        _candidates = list;
        _loadingCatalog = false;
        if (list.isNotEmpty) _applyCandidate(list.first);
      });
    } catch (e) {
      if (mounted) {
        setState(() {
          _loadingCatalog = false;
          _error = '读取官方目录失败：$e。可改用「官方直链」手动填写';
        });
      }
    }
  }

  void _applyCandidate(IsoCandidate c) {
    _selected = c;
    _url.text = c.url;
    _sha.text = c.hasStrongChecksum ? c.sha256 : c.sha1;
    _name.text = c.name;
  }

  Future<void> _openWindowsPage(bool windows11) async {
    try {
      await SystemOpenService.openUrl(
        windows11
            ? WindowsIsoSource.windows11Page
            : WindowsIsoSource.windows10Page,
      );
    } catch (e) {
      if (mounted) setState(() => _error = '打开官方页面失败：$e');
    }
  }

  Future<void> _start() async {
    final url = _url.text.trim();
    final sha = _sha.text.trim().toLowerCase();
    if (!url.startsWith('https://')) {
      setState(() => _error = '请输入 HTTPS 官方下载地址');
      return;
    }

    IsoCandidate? candidate = _selected;
    if (candidate == null || candidate.url != url || candidate.sha256 != sha) {
      if (_source == IsoSourceKind.windows) {
        candidate = WindowsIsoSource.candidate(
          url: url,
          sha256: sha,
          name: _name.text.trim().isEmpty ? 'Win11_ISO.iso' : _name.text.trim(),
        );
        if (candidate == null) {
          setState(() => _error = 'Windows ISO 必须来自 microsoft.com 官方域名，且填写 64 位 SHA-256');
          return;
        }
      } else {
        final source = OfficialUrlIsoSource(
          url: url,
          sha256: sha,
          name: _name.text.trim().isEmpty ? 'official.iso' : _name.text.trim(),
        );
        candidate = (await source.fetch()).single;
      }
    }

    setState(() {
      _busy = true;
      _cancelled = false;
      _error = '';
      _done = 0;
      _total = 0;
    });

    final service = IsoDownloadService();
    try {
      final result = await service.download(
        candidate,
        onProgress: (done, total) {
          if (mounted) setState(() { _done = done; _total = total; });
        },
        shouldCancel: () async => _cancelled,
      );
      if (!mounted) return;
      if (!result.ok) {
        setState(() { _busy = false; _error = result.error; });
        return;
      }
      Navigator.pop(context, result);
    } on DownloadCancelled {
      if (mounted) {
        setState(() { _busy = false; _error = '已取消，未完成的 .part 文件已保留'; });
      }
    } catch (e) {
      if (mounted) setState(() { _busy = false; _error = '$e'; });
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final pct = _total <= 0 ? 0.0 : (_done / _total).clamp(0.0, 1.0);
    return AlertDialog(
      title: const Text('从官方源下载 ISO'),
      content: SizedBox(
        width: 560,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '仅允许官方 HTTPS 域名；下载到 .part，SHA-256 校验通过并确认是 ISO 后才可使用。',
              style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
            ),
            const SizedBox(height: 12),
            DropdownButtonFormField<IsoSourceKind>(
              value: _source,
              decoration: const InputDecoration(labelText: '来源', isDense: true),
              items: _sourceLabels.entries
                  .map(
                    (e) => DropdownMenuItem(
                      value: e.key,
                      child: Text(e.value, style: const TextStyle(fontSize: 12)),
                    ),
                  )
                  .toList(),
              onChanged: _busy
                  ? null
                  : (v) {
                      if (v == null) return;
                      setState(() {
                        _source = v;
                        _candidates = const [];
                        _selected = null;
                        _error = '';
                      });
                      _loadCatalog(v);
                    },
            ),
            if (_source == IsoSourceKind.windows) ...[
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                children: [
                  TextButton.icon(
                    onPressed: () => _openWindowsPage(true),
                    icon: const Icon(Icons.open_in_new, size: 14),
                    label: const Text('打开 Windows 11 官方下载页'),
                  ),
                  TextButton.icon(
                    onPressed: () => _openWindowsPage(false),
                    icon: const Icon(Icons.open_in_new, size: 14),
                    label: const Text('Windows 10'),
                  ),
                ],
              ),
            ],
            if (_loadingCatalog)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 10),
                child: LinearProgressIndicator(),
              ),
            if (_candidates.isNotEmpty) ...[
              const SizedBox(height: 8),
              DropdownButton<IsoCandidate>(
                isExpanded: true,
                value: _selected ?? _candidates.first,
                items: _candidates
                    .map(
                      (c) => DropdownMenuItem(
                        value: c,
                        child: Text(
                          '${c.name}${c.version.isEmpty ? '' : ' · ${c.version}'}',
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 12),
                        ),
                      ),
                    )
                    .toList(),
                onChanged: _busy
                    ? null
                    : (c) {
                        if (c != null) setState(() => _applyCandidate(c));
                      },
              ),
            ],
            const SizedBox(height: 8),
            TextField(
              controller: _url,
              enabled: !_busy,
              onChanged: (_) => _selected = null,
              decoration: const InputDecoration(
                labelText: '下载地址（HTTPS）',
                isDense: true,
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _sha,
              enabled: !_busy,
              onChanged: (_) => _selected = null,
              decoration: const InputDecoration(
                labelText: 'SHA-256（64 位十六进制）',
                isDense: true,
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _name,
              enabled: !_busy,
              decoration: const InputDecoration(
                labelText: '保存文件名',
                isDense: true,
              ),
            ),
            if (_busy) ...[
              const SizedBox(height: 14),
              LinearProgressIndicator(value: pct),
              const SizedBox(height: 6),
              Text('$_done / $_total 字节'),
            ],
            if (_error.isNotEmpty) ...[
              const SizedBox(height: 10),
              Text(_error, style: TextStyle(fontSize: 12, color: cs.error)),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => _busy
              ? setState(() => _cancelled = true)
              : Navigator.pop(context),
          child: Text(_busy ? '取消下载' : '关闭'),
        ),
        FilledButton(
          onPressed: _busy || _loadingCatalog ? null : _start,
          child: const Text('开始下载'),
        ),
      ],
    );
  }
}
