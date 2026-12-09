import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../../core/search/bundled_tool_resolver.dart';
import '../../core/theme/theme_extension.dart';
import '../icons/a7_icons.dart';

/// PDF 快速预览：用系统 pdftoppm 渲染前若干页为 PNG 内嵌展示。
///
/// 工具缺失或渲染失败时诚实降级为说明 + 系统程序打开，不伪造内容。
class PdfQuickView extends StatefulWidget {
  const PdfQuickView({
    super.key,
    required this.path,
    this.maxPages = 5,
    this.height = 360,
  });

  final String path;
  final int maxPages;
  final double height;

  @override
  State<PdfQuickView> createState() => _PdfQuickViewState();
}

class _PdfQuickViewState extends State<PdfQuickView> {
  Directory? _temp;
  Future<List<String>>? _pages;
  int _renderGeneration = 0;

  @override
  void initState() {
    super.initState();
    _pages = _render(_renderGeneration, widget.path, widget.maxPages);
  }

  @override
  void didUpdateWidget(covariant PdfQuickView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.path != widget.path ||
        oldWidget.maxPages != widget.maxPages) {
      _renderGeneration++;
      _deleteTemp(_temp);
      _temp = null;
      _pages = _render(_renderGeneration, widget.path, widget.maxPages);
    }
  }

  @override
  void dispose() {
    _renderGeneration++;
    _deleteTemp(_temp);
    super.dispose();
  }

  void _deleteTemp(Directory? directory) {
    if (directory == null) return;
    if (Platform.isWindows) {
      unawaited(_deleteTempWithRetry(directory));
    } else if (directory.existsSync()) {
      directory.deleteSync(recursive: true);
    }
  }

  Future<void> _deleteTempWithRetry(Directory directory) async {
    for (var attempt = 0; attempt < 40; attempt++) {
      try {
        if (await directory.exists()) await directory.delete(recursive: true);
        return;
      } on FileSystemException catch (error) {
        if (error.osError?.errorCode != 32) return;
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
    }
  }

  bool _isCurrentRender(int generation) =>
      mounted && generation == _renderGeneration;

  Future<List<String>> _render(
    int generation,
    String path,
    int maxPages,
  ) async {
    Directory? tmp;
    try {
      tmp = await Directory.systemTemp.createTemp('a7_pdf_');
      if (!_isCurrentRender(generation)) return const [];
      _temp = tmp;
      final executable = BundledToolResolver.execute('pdftoppm');
      if (executable == null) throw StateError('未检测到 pdftoppm');
      final r = await Process.run(
          executable,
          [
            '-png',
            '-r',
            '60',
            '-f',
            '1',
            '-l',
            '$maxPages',
            path,
            '${tmp.path}/page',
          ],
          environment:
              BundledToolResolver.processEnvironment(tool: 'pdftoppm'));
      if (!_isCurrentRender(generation)) return const [];
      if (r.exitCode != 0) {
        throw StateError('${r.stderr}'.trim().isEmpty
            ? 'pdftoppm 渲染失败（退出码 ${r.exitCode}）'
            : '${r.stderr}'.trim());
      }
      final pages = tmp
          .listSync()
          .whereType<File>()
          .where((f) => f.path.endsWith('.png'))
          .map((f) => f.path)
          .toList()
        ..sort();
      if (pages.isEmpty) throw StateError('未渲染出任何页面');
      return pages;
    } catch (_) {
      if (!_isCurrentRender(generation)) return const [];
      rethrow;
    } finally {
      if (!_isCurrentRender(generation)) _deleteTemp(tmp);
    }
  }

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    return SizedBox(
      height: widget.height,
      child: FutureBuilder<List<String>>(
        future: _pages,
        builder: (context, snap) {
          if (snap.connectionState != ConnectionState.done) {
            return const Center(
              child: SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            );
          }
          if (snap.hasError || !snap.hasData || snap.data!.isEmpty) {
            return Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  A7Icon(A7Icons.alert, size: 20, color: a7.amber),
                  const SizedBox(height: 8),
                  Text(
                    'PDF 内嵌预览不可用：${snap.error ?? '无页面'}\n'
                    '（需要系统 pdftoppm / poppler）',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 11,
                      height: 1.5,
                      color: a7.t3,
                      fontFamily: 'Inter',
                    ),
                  ),
                ],
              ),
            );
          }
          final pages = snap.data!;
          return PageView.builder(
            itemCount: pages.length,
            itemBuilder: (_, i) => Padding(
              padding: const EdgeInsets.all(6),
              child: Image.file(
                File(pages[i]),
                fit: BoxFit.contain,
                errorBuilder: (_, __, ___) => Center(
                  child: Text(
                    '第 ${i + 1} 页渲染损坏',
                    style: TextStyle(fontSize: 11, color: a7.t3),
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}
