import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../core/files/system_open_service.dart';
import '../../core/state/app_state.dart';
import '../../core/theme/theme_extension.dart';
import '../icons/a7_icons.dart';
import 'archive_content_view.dart';
import 'controls.dart';
import 'pdf_quick_view.dart';
import 'media_player_view.dart';

/// 灯箱预览：真实文件渲染 + 缩放/平移/旋转。
///
/// 交互：
/// - 滚轮 / 捏合：缩放（0.1× – 20×）
/// - 拖拽：平移
/// - 双击：1:1 ↔ 适应窗口切换
/// - 工具栏：缩小 / 放大 / 适应 / 1:1 / 旋转 / 关闭
/// - 键盘：ESC 关闭，+ / - 缩放，方向键平移，R 旋转，0 适应，1 原始大小
class A7Lightbox extends StatefulWidget {
  const A7Lightbox({super.key});

  /// 可内嵌渲染的类型清单（供任务预览等外部入口复用同一口径）。
  static const Set<String> imageExts = _A7LightboxState.imageExts;
  static const Set<String> textExts = _A7LightboxState.textExts;
  static const Set<String> videoExts = _A7LightboxState.videoExts;
  static const Set<String> audioExts = _A7LightboxState.audioExts;

  @override
  State<A7Lightbox> createState() => _A7LightboxState();
}

class _A7LightboxState extends State<A7Lightbox> {
  /// 当前缩放比例。
  double _scale = 1.0;

  /// 当前平移偏移。
  Offset _offset = Offset.zero;

  /// 旋转角度（弧度）。
  double _rotation = 0;

  /// 是否处于「适应窗口」模式。
  bool _fitMode = true;
  int _lastLightboxIndex = -2;
  String? _lastLightboxPath;

  /// 焦点节点（键盘事件）。
  final FocusNode _focus = FocusNode();

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  /// 可渲染的图片扩展名。
  static const Set<String> imageExts = {
    'png',
    'jpg',
    'jpeg',
    'gif',
    'bmp',
    'webp',
    'heic',
    'heif',
    'tif',
    'tiff',
  };

  /// 可内嵌预览的文本扩展名。
  static const Set<String> textExts = {
    'txt',
    'md',
    'log',
    'json',
    'yaml',
    'yml',
    'xml',
    'ini',
    'conf',
    'csv',
    'dart',
    'js',
    'ts',
    'c',
    'h',
    'cc',
    'cpp',
    'py',
    'sh',
    'html',
    'css',
  };

  static const Set<String> videoExts = {
    'mp4',
    'mkv',
    'mov',
    'avi',
    'webm',
    'm4v',
    'flv',
    'wmv',
    'mpeg',
    'mpg',
    'ts',
    'm2ts',
  };

  static const Set<String> audioExts = {
    'mp3',
    'm4a',
    'aac',
    'flac',
    'ogg',
    'opus',
    'wav',
    'wma',
    'ape',
    'alac',
  };

  @override
  Widget build(BuildContext context) {
    final st = context.watch<AppState>();
    final title = st.lightboxTitle ?? '';
    final path = st.lightboxPath ?? '';
    final ext = st.lightboxExt ?? '';
    final media = videoExts.contains(ext) || audioExts.contains(ext);
    if (_lastLightboxIndex != st.lightboxIndex || _lastLightboxPath != path) {
      _lastLightboxIndex = st.lightboxIndex;
      _lastLightboxPath = path;
      _scale = 1;
      _offset = Offset.zero;
      _rotation = 0;
      _fitMode = true;
    }

    if (media && path.isNotEmpty && File(path).existsSync()) {
      return Positioned.fill(
        child: Material(
          color: const Color(0xFF07090D),
          child: Stack(
            children: [
              A7MediaPlayer(
                key: ValueKey(path),
                path: path,
                title: title,
                audioOnly: audioExts.contains(ext),
                onClose: st.closeLightbox,
                onError: (message) => st.showToast(message),
              ),
              if (st.lightboxCount > 1)
                Positioned(
                  top: 16,
                  left: 20,
                  child: _navPill(st),
                ),
              if (st.canPreviousLightbox)
                Positioned(
                  left: 22,
                  top: 0,
                  bottom: 0,
                  child: Center(
                    child: _edgeButton(
                      A7Icons.left,
                      '上一项',
                      () => st.navigateLightbox(-1),
                    ),
                  ),
                ),
              if (st.canNextLightbox)
                Positioned(
                  right: 22,
                  top: 0,
                  bottom: 0,
                  child: Center(
                    child: _edgeButton(
                      A7Icons.right,
                      '下一项',
                      () => st.navigateLightbox(1),
                    ),
                  ),
                ),
            ],
          ),
        ),
      );
    }

    // 归档容器：双击压缩包直接看内容（与任务预览同一视图/密码口径）。
    if (ArchiveContentView.archiveExts.contains(ext) && path.isNotEmpty) {
      final size = MediaQuery.sizeOf(context);
      return Positioned.fill(
        child: Material(
          color: const Color(0xF00A0D14),
          child: Center(
            child: SizedBox(
              width: math.min(680, size.width - 80),
              height: math.min(560, size.height - 120),
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        A7Icon(A7Icons.archive,
                            size: 15, color: context.a7.brand),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13.5,
                              fontWeight: FontWeight.w700,
                              color: context.a7.t1,
                              fontFamily: 'Inter',
                            ),
                          ),
                        ),
                        if (st.lightboxCount > 1) ...[
                          _navPill(st),
                          const SizedBox(width: 8),
                        ],
                        A7IconButton(
                          icon: A7Icons.x,
                          size: 24,
                          tooltip: '关闭',
                          onTap: st.closeLightbox,
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    Expanded(
                      child: ArchiveContentView(
                        key: ValueKey(path),
                        path: path,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    }

    return Positioned.fill(
      child: Material(
        color: const Color(0xF00A0D14),
        child: Listener(
          // 滚轮缩放（放在 Listener 层可先于 GestureDetector 收到事件）
          onPointerSignal: _onPointerSignal,
          child: KeyboardListener(
            focusNode: _focus,
            autofocus: true,
            onKeyEvent: (event) => _onKey(event, st),
            child: Stack(
              children: [
                // 舞台
                Positioned.fill(
                  child: GestureDetector(
                    onScaleStart: _onScaleStart,
                    onScaleUpdate: _onScaleUpdate,
                    onDoubleTap: _toggleFit,
                    child: ClipRect(
                      child: CustomPaint(
                        painter: _GridPainter(),
                        child: Center(
                          child: Transform.translate(
                            offset: _offset,
                            child: Transform.rotate(
                              angle: _rotation,
                              child: Transform.scale(
                                scale: _scale,
                                child: KeyedSubtree(
                                  key: ValueKey(path),
                                  child: _buildStage(context, path, ext),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),

                // 顶部工具栏
                Positioned(
                  top: 0,
                  left: 0,
                  right: 0,
                  child: Container(
                    padding: const EdgeInsets.fromLTRB(16, 12, 12, 20),
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [
                          Colors.black.withValues(alpha: 0.72),
                          Colors.transparent,
                        ],
                      ),
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 13.5,
                                  fontWeight: FontWeight.w600,
                                  color: Colors.white,
                                  fontFamily: 'Inter',
                                ),
                              ),
                              if (path.isNotEmpty) ...[
                                const SizedBox(height: 2),
                                Text(
                                  path,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: 10.5,
                                    color: Colors.white38,
                                    fontFamily: 'JetBrains Mono',
                                    fontFamilyFallback: [
                                      'Menlo',
                                      'Consolas',
                                      'monospace',
                                    ],
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                        const SizedBox(width: 12),
                        A7IconButton(
                          icon: A7Icons.left,
                          size: 30,
                          color: st.canPreviousLightbox
                              ? Colors.white70
                              : Colors.white24,
                          tooltip: '上一张（PageUp）',
                          onTap: st.canPreviousLightbox
                              ? () => st.navigateLightbox(-1)
                              : null,
                        ),
                        if (st.lightboxCount > 1)
                          Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 5),
                            child: Text(
                              '${st.lightboxIndex + 1} / ${st.lightboxCount}',
                              style: const TextStyle(
                                fontSize: 10.5,
                                color: Colors.white54,
                                fontFamily: 'JetBrains Mono',
                                fontFamilyFallback: [
                                  'Menlo',
                                  'Consolas',
                                  'monospace',
                                ],
                              ),
                            ),
                          ),
                        A7IconButton(
                          icon: A7Icons.right,
                          size: 30,
                          color: st.canNextLightbox
                              ? Colors.white70
                              : Colors.white24,
                          tooltip: '下一张（PageDown）',
                          onTap: st.canNextLightbox
                              ? () => st.navigateLightbox(1)
                              : null,
                        ),
                        const SizedBox(width: 8),
                        _zoomLabel(),
                        const SizedBox(width: 8),
                        _tool(A7Icons.minus, '缩小', () => _zoomBy(1 / 1.25)),
                        _tool(A7Icons.plus, '放大', () => _zoomBy(1.25)),
                        _tool(A7Icons.maximize, '适应窗口', _fitToWindow),
                        _tool(A7Icons.copy, '1:1 原始大小', _actualSize),
                        _tool(A7Icons.refresh, '旋转 90°', _rotate),
                        _tool(A7Icons.x, '关闭', st.closeLightbox),
                      ],
                    ),
                  ),
                ),

                if (st.canPreviousLightbox)
                  Positioned(
                    left: 22,
                    top: 0,
                    bottom: 0,
                    child: Center(
                      child: _edgeButton(
                        A7Icons.left,
                        '上一张',
                        () => st.navigateLightbox(-1),
                      ),
                    ),
                  ),
                if (st.canNextLightbox)
                  Positioned(
                    right: 22,
                    top: 0,
                    bottom: 0,
                    child: Center(
                      child: _edgeButton(
                        A7Icons.right,
                        '下一张',
                        () => st.navigateLightbox(1),
                      ),
                    ),
                  ),

                // 底部提示
                Positioned(
                  bottom: 16,
                  left: 0,
                  right: 0,
                  child: Center(
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 7,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.5),
                        borderRadius: BorderRadius.circular(16),
                      ),
                      child: Text(
                        st.lightboxCount > 1
                            ? 'PageUp/PageDown 切换 · 滚轮缩放 · 拖拽平移 · ESC 关闭'
                            : '滚轮缩放 · 拖拽平移 · 双击切换适应/1:1 · ESC 关闭',
                        style: const TextStyle(
                          fontSize: 10.5,
                          color: Colors.white54,
                          fontFamily: 'Inter',
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 缩放比例标签。
  Widget _zoomLabel() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        '${(_scale * 100).round()}%',
        style: const TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w600,
          color: Colors.white70,
          fontFamily: 'JetBrains Mono',
          fontFamilyFallback: ['Menlo', 'Consolas', 'monospace'],
        ),
      ),
    );
  }

  /// 工具按钮。
  Widget _tool(String icon, String tooltip, VoidCallback onTap) {
    return A7IconButton(
      icon: icon,
      size: 32,
      color: Colors.white70,
      tooltip: tooltip,
      onTap: onTap,
    );
  }

  Widget _edgeButton(String icon, String tooltip, VoidCallback onTap) {
    return Tooltip(
      message: tooltip,
      child: Material(
        color: Colors.black.withValues(alpha: 0.45),
        shape: const CircleBorder(),
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.all(10),
            child: A7Icon(icon, size: 22, color: Colors.white70),
          ),
        ),
      ),
    );
  }

  Widget _navPill(AppState st) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 4),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.48),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: Colors.white12),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          A7IconButton(
            icon: A7Icons.left,
            size: 24,
            color: st.canPreviousLightbox ? Colors.white70 : Colors.white24,
            tooltip: '上一项',
            onTap:
                st.canPreviousLightbox ? () => st.navigateLightbox(-1) : null,
          ),
          Text(
            '${st.lightboxIndex + 1} / ${st.lightboxCount}',
            style: const TextStyle(
              color: Colors.white70,
              fontSize: 10,
              fontFamily: 'JetBrains Mono',
            ),
          ),
          A7IconButton(
            icon: A7Icons.right,
            size: 24,
            color: st.canNextLightbox ? Colors.white70 : Colors.white24,
            tooltip: '下一项',
            onTap: st.canNextLightbox ? () => st.navigateLightbox(1) : null,
          ),
        ],
      ),
    );
  }

  // ── 舞台内容 ────────────────────────────────────────────────

  Widget _buildStage(BuildContext context, String path, String ext) {
    if (path.isEmpty) {
      return _placeholder('PREVIEW', '未提供文件路径');
    }

    final f = File(path);
    if (!f.existsSync()) {
      return _placeholder('MISSING', '文件不存在：$path');
    }

    if (imageExts.contains(ext)) {
      return _buildImage(f);
    }

    if (textExts.contains(ext)) {
      return _buildText(f);
    }

    if (ext == 'pdf') {
      return PdfQuickView(path: path, height: 420);
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        _placeholder(ext.toUpperCase(), '该类型仅提供系统默认程序打开'),
        const SizedBox(height: 14),
        FilledButton.icon(
          onPressed: () => _openWithSystem(f.path),
          icon: const Icon(Icons.open_in_new, size: 16),
          label: const Text('用系统默认程序打开'),
        ),
      ],
    );
  }

  Future<void> _openWithSystem(String path) async {
    final st = context.read<AppState>();
    try {
      await SystemOpenService.open(path);
    } catch (e) {
      st.showToast('系统打开失败：$e');
    }
  }

  /// 真实图片渲染。
  Widget _buildImage(File f) {
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 1100, maxHeight: 700),
      child: Image.file(
        f,
        fit: BoxFit.contain,
        filterQuality: FilterQuality.medium,
        errorBuilder: (ctx, e, st) => _placeholder('ERROR', '无法解码图片'),
        frameBuilder: (ctx, child, frame, wasSyncLoaded) {
          if (wasSyncLoaded || frame != null) return child;
          return const SizedBox(
            height: 22,
            width: 22,
            child: CircularProgressIndicator(
              strokeWidth: 2,
              color: Colors.white54,
            ),
          );
        },
      ),
    );
  }

  /// 文本预览。
  Widget _buildText(File f) {
    return FutureBuilder<String>(
      future: _readHead(f),
      builder: (ctx, snap) {
        if (!snap.hasData) {
          return const SizedBox(
            height: 20,
            width: 20,
            child: CircularProgressIndicator(
              strokeWidth: 2,
              color: Colors.white54,
            ),
          );
        }
        return Container(
          constraints: const BoxConstraints(maxWidth: 860, maxHeight: 560),
          margin: const EdgeInsets.all(24),
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: const Color(0xFF12161F),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: Colors.white12),
          ),
          child: SingleChildScrollView(
            child: SelectableText(
              snap.data!,
              style: const TextStyle(
                fontSize: 11.5,
                height: 1.55,
                color: Colors.white70,
                fontFamily: 'JetBrains Mono',
                fontFamilyFallback: ['Menlo', 'Consolas', 'monospace'],
              ),
            ),
          ),
        );
      },
    );
  }

  /// 读取文件前 64KB 作为预览内容。
  Future<String> _readHead(File f) async {
    try {
      final len = await f.length();
      final n = len < 65536 ? len : 65536;
      final bytes = await (await f.open()).read(n);
      final text = String.fromCharCodes(bytes);
      final truncated = len > n ? '\n\n…（共 $len 字节，仅显示前 $n 字节）' : '';
      return text + truncated;
    } catch (e) {
      return '读取失败：$e';
    }
  }

  /// 占位块。
  Widget _placeholder(String label, String hint) {
    return Container(
      width: 380,
      height: 214,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(12),
        gradient: const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xFF6366f1), Color(0xFF1e1b4b)],
        ),
      ),
      alignment: Alignment.center,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            label,
            style: const TextStyle(
              fontSize: 20,
              fontWeight: FontWeight.w800,
              letterSpacing: 3,
              color: Colors.white30,
              fontFamily: 'Inter',
            ),
          ),
          const SizedBox(height: 8),
          Text(
            hint,
            textAlign: TextAlign.center,
            style: const TextStyle(
              fontSize: 11,
              color: Colors.white38,
              fontFamily: 'Inter',
            ),
          ),
        ],
      ),
    );
  }

  // ── 交互 ────────────────────────────────────────────────────

  /// 缩放起点。
  void _onScaleStart(ScaleStartDetails d) {
    _fitMode = false;
  }

  /// 缩放 / 平移更新。
  void _onScaleUpdate(ScaleUpdateDetails d) {
    setState(() {
      final newScale = (_scale * d.scale).clamp(0.1, 20.0);
      final ratio = newScale / _scale;
      // 以焦点为锚点做缩放补偿
      _offset = Offset(
        d.localFocalPoint.dx - (d.localFocalPoint.dx - _offset.dx) * ratio,
        d.localFocalPoint.dy - (d.localFocalPoint.dy - _offset.dy) * ratio,
      );
      _scale = newScale;
      if (d.rotation != 0) _rotation += d.rotation;
    });
  }

  /// 滚轮缩放。
  void _onPointerSignal(PointerSignalEvent e) {
    if (e is! PointerScrollEvent) return;
    _zoomBy(e.scrollDelta.dy > 0 ? 1 / 1.12 : 1.12);
  }

  /// 按倍数缩放。
  void _zoomBy(double factor) {
    setState(() {
      _scale = (_scale * factor).clamp(0.1, 20.0);
      if (_scale <= 1.0) _offset = Offset.zero;
      _fitMode = false;
    });
  }

  /// 双击：1:1 ↔ 适应窗口。
  void _toggleFit() {
    if (_fitMode) {
      _actualSize();
    } else {
      _fitToWindow();
    }
  }

  /// 适应窗口。
  void _fitToWindow() {
    setState(() {
      _scale = 1.0;
      _offset = Offset.zero;
      _rotation = 0;
      _fitMode = true;
    });
  }

  /// 1:1 原始大小。
  void _actualSize() {
    setState(() {
      _scale = 1.0;
      _offset = Offset.zero;
      _fitMode = false;
    });
  }

  /// 旋转 90°。
  void _rotate() {
    setState(() {
      _rotation += math.pi / 2;
    });
  }

  /// 键盘事件。
  KeyEventResult _onKey(KeyEvent event, AppState st) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;

    switch (event.logicalKey) {
      case LogicalKeyboardKey.escape:
        st.closeLightbox();
        return KeyEventResult.handled;
      case LogicalKeyboardKey.add:
      case LogicalKeyboardKey.equal:
        _zoomBy(1.25);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.minus:
        _zoomBy(1 / 1.25);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.keyR:
        _rotate();
        return KeyEventResult.handled;
      case LogicalKeyboardKey.digit0:
        _fitToWindow();
        return KeyEventResult.handled;
      case LogicalKeyboardKey.digit1:
        _actualSize();
        return KeyEventResult.handled;
      case LogicalKeyboardKey.pageUp:
        st.navigateLightbox(-1);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.pageDown:
        st.navigateLightbox(1);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.arrowLeft:
        setState(() => _offset += const Offset(24, 0));
        return KeyEventResult.handled;
      case LogicalKeyboardKey.arrowRight:
        setState(() => _offset -= const Offset(24, 0));
        return KeyEventResult.handled;
      case LogicalKeyboardKey.arrowUp:
        setState(() => _offset += const Offset(0, 24));
        return KeyEventResult.handled;
      case LogicalKeyboardKey.arrowDown:
        setState(() => _offset -= const Offset(0, 24));
        return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }
}

/// 灯箱背景网格（营造「工作台」质感，凸显缩放效果）。
class _GridPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = Colors.white.withValues(alpha: 0.025)
      ..strokeWidth = 1;
    const step = 48.0;
    for (var x = 0.0; x < size.width; x += step) {
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), paint);
    }
    for (var y = 0.0; y < size.height; y += step) {
      canvas.drawLine(Offset(0, y), Offset(size.width, y), paint);
    }
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}
