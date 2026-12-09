import 'dart:io';

import 'package:flutter/material.dart';

import '../../core/files/file_thumbnail_service.dart';
import '../../core/state/models.dart';
import '../../core/theme/theme_extension.dart';
import 'file_table.dart';

class A7FileThumbnail extends StatefulWidget {
  const A7FileThumbnail({
    super.key,
    required this.file,
    this.service,
    this.cacheExtent = 720,
    this.fallbackSize = 36,
    this.fit = BoxFit.cover,
  });

  final ArchiveFile file;
  final FileThumbnailService? service;
  final int cacheExtent;
  final double fallbackSize;
  final BoxFit fit;

  @override
  State<A7FileThumbnail> createState() => _A7FileThumbnailState();
}

class _A7FileThumbnailState extends State<A7FileThumbnail> {
  Future<String?>? _thumbnail;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant A7FileThumbnail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.file != widget.file || oldWidget.service != widget.service) {
      if (oldWidget.file.fullPath == widget.file.fullPath &&
          oldWidget.file.fullPath.isNotEmpty) {
        final image = FileImage(File(widget.file.fullPath));
        final cache = PaintingBinding.instance.imageCache;
        cache.evict(image);
        cache.evict(
          ResizeImage.resizeIfNeeded(widget.cacheExtent, null, image),
        );
      }
      _load();
    }
  }

  void _load() {
    _thumbnail = (widget.service ?? FileThumbnailService.instance).resolve(
      widget.file,
    );
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<String?>(
      key: ValueKey((widget.file, widget.service, widget.cacheExtent)),
      future: _thumbnail,
      builder: (context, snapshot) {
        final path = snapshot.data;
        if (path != null && path.isNotEmpty) {
          return Image.file(
            File(path),
            fit: widget.fit,
            cacheWidth: widget.cacheExtent,
            filterQuality: FilterQuality.medium,
            errorBuilder: (_, __, ___) => _fallback(),
          );
        }
        return _fallback();
      },
    );
  }

  Widget _fallback() {
    return ColoredBox(
      color: context.a7.panel2,
      child: Center(
        child: A7FileBadge(file: widget.file, size: widget.fallbackSize),
      ),
    );
  }
}
