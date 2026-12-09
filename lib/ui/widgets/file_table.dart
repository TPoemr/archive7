import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../core/integrity/integrity_service.dart';
import '../../core/state/app_state.dart';
import '../../core/state/models.dart';
import '../../core/theme/theme_extension.dart';
import '../icons/a7_icons.dart';

/// 表格列定义。
class _Col {
  final String key;
  final String label;
  final double width;

  const _Col(this.key, this.label, this.width);
}

class A7FileBadge extends StatelessWidget {
  final ArchiveFile file;
  final double size;

  const A7FileBadge({super.key, required this.file, this.size = 24});

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(size * 0.28),
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            file.color,
            Color.alphaBlend(Colors.black.withValues(alpha: 0.2), file.color)
          ],
        ),
      ),
      child: Text(
        file.kind == 'directory' ? 'DIR' : file.badge,
        style: TextStyle(
          fontSize: size * 0.36,
          fontWeight: FontWeight.w800,
          color: Colors.white,
          fontFamily: 'Inter',
          letterSpacing: 0.2,
        ),
      ),
    );
  }
}

/// 原型 `.ratio`：压缩率条 + 百分比。
class A7RatioBar extends StatelessWidget {
  final int ratio;

  /// [compact] 时只显示百分比，省去进度条（窄列场景）。
  final bool compact;

  const A7RatioBar({super.key, required this.ratio, this.compact = false});

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    final pct = Text(
      formatVolumeChange(ratio, short: true),
      overflow: TextOverflow.ellipsis,
      maxLines: 1,
      style: TextStyle(
        fontSize: 11,
        color: ratio < 0 ? a7.amber : a7.t2,
        fontFamily: 'JetBrains Mono',
        fontFamilyFallback: const ['Menlo', 'Consolas', 'monospace'],
      ),
    );

    if (compact) return Tooltip(message: formatVolumeChange(ratio), child: pct);

    return Tooltip(
      message: formatVolumeChange(ratio),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (ratio > 0)
            Flexible(
              child: Container(
                height: 5,
                decoration: BoxDecoration(
                  color: a7.line,
                  borderRadius: BorderRadius.circular(4),
                ),
                child: FractionallySizedBox(
                  alignment: Alignment.centerLeft,
                  widthFactor: (ratio / 100).clamp(0.0, 1.0),
                  child: Container(
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(4),
                      gradient: LinearGradient(
                        colors: [a7.brand, a7.brand2],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          if (ratio > 0) const SizedBox(width: 7),
          Flexible(child: pct),
        ],
      ),
    );
  }
}

/// 原型 `.tag`：类型标签。
class A7Tag extends StatelessWidget {
  final String text;
  final Color? color;

  const A7Tag({super.key, required this.text, this.color});

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
      decoration: BoxDecoration(
        color: color == null ? a7.panel3 : color!.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        text,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: 10.5,
          fontWeight: FontWeight.w600,
          fontFamily: 'Inter',
          color: color ?? a7.t2,
        ),
      ),
    );
  }
}

/// 文件表格 + 网格双模式：对应原型 `fileRows()` / `fileGrid()`。
class A7FileTable extends StatefulWidget {
  final List<ArchiveFile> files;
  final Set<int> selected;
  final bool gridMode;
  final bool unified;
  final int? currentFile;
  final ValueChanged<int> onSelect;
  final ValueChanged<int>? onOpen;
  final void Function(int index, Offset globalPosition)? onContextMenu;
  final void Function(List<String> sources, String destinationDir)?
      onMoveToDirectory;

  const A7FileTable({
    super.key,
    required this.files,
    required this.selected,
    required this.gridMode,
    this.unified = false,
    required this.onSelect,
    this.currentFile,
    this.onOpen,
    this.onContextMenu,
    this.onMoveToDirectory,
  });

  @override
  State<A7FileTable> createState() => _A7FileTableState();
}

class _A7FileTableState extends State<A7FileTable> {
  /// 键盘光标位置（null 表示未激活）。
  int? _cursor;

  /// 表格焦点节点（键盘导航用）。
  final FocusNode _focus = FocusNode(debugLabel: 'a7-file-table');

  /// 滚动控制器（保持光标可见）。
  final ScrollController _scroll = ScrollController();

  @override
  void dispose() {
    _focus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  /// 当前光标（外部指定优先）。
  int? get _activeCursor => widget.currentFile ?? _cursor;

  /// 移动光标。
  void _moveCursor(int delta) {
    if (widget.files.isEmpty) return;
    final cur = _activeCursor;
    final next = cur == null
        ? (delta > 0 ? 0 : widget.files.length - 1)
        : (cur + delta).clamp(0, widget.files.length - 1);
    setState(() => _cursor = next);
    widget.onSelect(next);
    _ensureVisible(next);
  }

  /// 确保光标行在可视区内。
  void _ensureVisible(int index) {
    if (!_scroll.hasClients) return;
    final rowHeight = context.a7.rowHeight;
    final viewport = _scroll.position.viewportDimension;
    final target = index * rowHeight;
    if (target < _scroll.offset) {
      _scroll.jumpTo(target);
    } else if (target + rowHeight > viewport + _scroll.offset) {
      _scroll.jumpTo(target + rowHeight - viewport);
    }
  }

  /// 键盘事件处理。
  KeyEventResult _onKey(KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;

    switch (event.logicalKey) {
      case LogicalKeyboardKey.arrowDown:
        _moveCursor(1);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.arrowUp:
        _moveCursor(-1);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.home:
        if (widget.files.isNotEmpty) {
          setState(() => _cursor = 0);
          widget.onSelect(0);
          _ensureVisible(0);
        }
        return KeyEventResult.handled;
      case LogicalKeyboardKey.end:
        if (widget.files.isNotEmpty) {
          final last = widget.files.length - 1;
          setState(() => _cursor = last);
          widget.onSelect(last);
          _ensureVisible(last);
        }
        return KeyEventResult.handled;
      case LogicalKeyboardKey.enter:
        final i = _activeCursor;
        if (i != null && widget.onOpen != null) {
          widget.onOpen!(i);
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      case LogicalKeyboardKey.space:
        final i = _activeCursor;
        if (i != null && widget.onOpen != null) {
          widget.onOpen!(i);
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      case LogicalKeyboardKey.tab:
        // 交回 Flutter 默认的焦点遍历
        return KeyEventResult.ignored;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final st = context.watch<AppState>();
    final table = widget.gridMode ? _buildGrid(context) : _buildList(context);

    // 键盘导航关闭时不做焦点拦截
    if (!st.keyboardNav) return table;

    return Focus(
      focusNode: _focus,
      autofocus: true,
      onKeyEvent: (node, event) => _onKey(event),
      child: table,
    );
  }

  // ── 列表模式 ────────────────────────────────────────────────
  Widget _buildList(BuildContext context) {
    final a7 = context.a7;
    final st = context.watch<AppState>();
    return LayoutBuilder(builder: (context, c) {
      // 按可用宽度决定可见列；CRC32 / 体积变化默认隐藏，用户可开启。
      final cols = widget.unified
          ? _resolveUnifiedColumns(c.maxWidth)
          : _resolveColumns(
              c.maxWidth,
              showCrc: st.showCrcColumn,
              showRatio: st.showRatioColumn,
            );
      final emptyText = st.fileSpaceScope == FileSpaceScope.recent
          ? '暂无最近文件'
          : st.fileSpaceScope == FileSpaceScope.favorites
              ? '暂无收藏文件'
              : widget.unified && st.isAggregateView
                  ? '当前来源没有项目'
                  : '当前目录没有可显示的归档或文件\n可从顶部工具栏打开目录，或拖入文件';
      final entries = <({ArchiveFile? file, int? index, String? header})>[];
      if (widget.unified &&
          st.isAggregateView &&
          st.fileSpaceScope != FileSpaceScope.recent &&
          st.fileSpaceScope != FileSpaceScope.favorites) {
        FileSourceKind? currentSource;
        for (var i = 0; i < widget.files.length; i++) {
          final file = widget.files[i];
          if (file.sourceKind != currentSource) {
            currentSource = file.sourceKind;
            final count = widget.files
                .where((item) => item.sourceKind == currentSource)
                .length;
            final label = switch (currentSource) {
              FileSourceKind.local => '本地磁盘',
              FileSourceKind.mount => '挂载位置',
              FileSourceKind.sync => '远程同步',
            };
            entries.add((file: null, index: null, header: '$label · $count'));
          }
          entries.add((file: file, index: i, header: null));
        }
      } else {
        for (var i = 0; i < widget.files.length; i++) {
          entries.add((file: widget.files[i], index: i, header: null));
        }
      }
      return Column(
        children: [
          _headerRow(context, cols),
          Expanded(
            child: widget.files.isEmpty
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Text(
                        emptyText,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 12,
                          height: 1.7,
                          color: a7.t3,
                          fontFamily: 'Inter',
                        ),
                      ),
                    ),
                  )
                : ListView.builder(
                    controller: _scroll,
                    padding: EdgeInsets.zero,
                    itemCount: entries.length,
                    itemBuilder: (context, i) {
                      final entry = entries[i];
                      if (entry.header != null) {
                        return Container(
                          height: 34,
                          padding: const EdgeInsets.symmetric(horizontal: 12),
                          alignment: Alignment.centerLeft,
                          decoration: BoxDecoration(
                            color: a7.panel2,
                            border: Border(bottom: BorderSide(color: a7.line)),
                          ),
                          child: Text(
                            entry.header!,
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                              color: a7.t3,
                              fontFamily: 'Inter',
                            ),
                          ),
                        );
                      }
                      final file = entry.file!;
                      final index = entry.index!;
                      final sel = widget.selected.contains(index) ||
                          widget.currentFile == index ||
                          _activeCursor == index;
                      return _row(context, file, index, sel, cols);
                    },
                  ),
          ),
        ],
      );
    });
  }

  /// 表格可见列定义。
  ///
  /// 原型的 7 列（名称/大小/压缩后/压缩率/类型/修改日期/CRC32）在窄容器下
  /// 会溢出，因此按可用宽度逐级降级：先隐藏 CRC32，再隐藏修改日期，
  /// 再隐藏类型，最后压缩压缩率列。
  ///
  /// 各列宽与原型的 CSS 列宽保持一致（c-size 60 / c-pack 60 / c-ratio 72 /
  /// c-type 70 / c-date 96 / c-crc 64），并确保单元格文本单行不换行。
  static List<_Col> _resolveColumns(double width,
      {bool showCrc = false, bool showRatio = true}) {
    const all = [
      _Col('size', '大小', 68),
      _Col('packed', '压缩后', 68),
      _Col('ratio', '体积变化', 96),
      _Col('type', '类型', 84),
      _Col('date', '修改日期', 118),
      _Col('crc', 'CRC32', 76),
    ];
    List<_Col> filter(
        {bool crc = false,
        bool ratio = false,
        bool type = true,
        bool date = true}) {
      return all.where((e) {
        if (e.key == 'crc') return crc && showCrc;
        if (e.key == 'ratio') return ratio && showRatio;
        if (e.key == 'type') return type;
        if (e.key == 'date') return date;
        return true;
      }).toList();
    }

    if (width >= 860) return filter(crc: true, ratio: true);
    if (width >= 760) return filter(ratio: true);
    if (width >= 660) return filter(ratio: true, date: false);
    if (width >= 540) return filter(ratio: true, date: false, type: false);
    return filter();
  }

  static List<_Col> _resolveUnifiedColumns(double width) {
    const all = [
      _Col('size', '大小', 68),
      _Col('date', '修改日期', 118),
    ];
    if (width >= 760) return all;
    if (width >= 620) {
      return all.where((col) => col.key != 'date').toList();
    }
    if (width >= 500) {
      return all.where((col) => col.key == 'size').toList();
    }
    return const [];
  }

  Widget _headerRow(BuildContext context, List<_Col> cols) {
    final a7 = context.a7;
    TextStyle th() => TextStyle(
          fontSize: 10.5,
          fontWeight: FontWeight.w600,
          letterSpacing: 0.4,
          color: a7.t4,
          fontFamily: 'Inter',
        );
    Widget cell(String label, double w, {Widget? trailing}) => Container(
          width: w,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          alignment: Alignment.centerLeft,
          child: Row(
            children: [
              Flexible(
                child:
                    Text(label, overflow: TextOverflow.ellipsis, style: th()),
              ),
              if (trailing != null) trailing,
            ],
          ),
        );

    return Container(
      height: 33,
      decoration: BoxDecoration(
        color: a7.panel,
        border: Border(bottom: BorderSide(color: a7.line)),
      ),
      child: Row(
        children: [
          Expanded(
            child: cell('名称', double.infinity,
                trailing: A7Icon(A7Icons.down, size: 11, color: a7.t4)),
          ),
          for (final c in cols) cell(c.label, c.width),
        ],
      ),
    );
  }

  /// 完整性校验脉冲的阴影。
  ///
  /// 校验中 → 品牌色呼吸；通过 → 绿色一次性脉冲；失败 → 红色一次性脉冲。
  /// 「减少动态效果」开启时不产生动画，仅保留静态色边。
  List<BoxShadow> _pulseShadow(BuildContext context, ArchiveFile f) {
    final st = context.watch<AppState>();
    if (!st.integrityPulse) return const [];

    final path = f.fullPath;
    if (path.isEmpty) return const [];

    final result = st.integrityOf(path);
    if (result == null) return const [];

    switch (result.state) {
      case IntegrityState.checking:
        return [
          BoxShadow(
            color: context.a7.brand.withValues(alpha: 0.28),
            blurRadius: 6,
            spreadRadius: 1,
          ),
        ];
      case IntegrityState.valid:
        return [
          BoxShadow(
            color: context.a7.green.withValues(alpha: 0.22),
            blurRadius: 5,
            spreadRadius: 1,
          ),
        ];
      case IntegrityState.invalid:
      case IntegrityState.error:
        return [
          BoxShadow(
            color: context.a7.red.withValues(alpha: 0.30),
            blurRadius: 6,
            spreadRadius: 1,
          ),
        ];
      case IntegrityState.unknown:
        return const [];
    }
  }

  Widget _row(BuildContext context, ArchiveFile f, int index, bool sel,
      List<_Col> cols) {
    return _wrapDragAndDrop(
      context,
      f,
      index,
      _rowBase(context, f, index, sel, cols),
    );
  }

  Widget _rowBase(BuildContext context, ArchiveFile f, int index, bool sel,
      List<_Col> cols) {
    final a7 = context.a7;
    final st = context.read<AppState>();
    final masked = st.privacyMode;
    final status = f.availability.isEmpty ? '可用' : f.availability;
    final statusNeedsAttention = status.contains('冲突') ||
        status.contains('离线') ||
        status.contains('仅远程') ||
        status.contains('工作区');

    Widget cell(Widget child, double w,
            {Alignment align = Alignment.centerLeft}) =>
        Container(
          width: w,
          padding: const EdgeInsets.symmetric(horizontal: 8),
          alignment: align,
          child: child,
        );

    return InkWell(
      onTap: () => widget.onSelect(index),
      onDoubleTap: widget.onOpen == null ? null : () => widget.onOpen!(index),
      onSecondaryTapDown: widget.onContextMenu == null
          ? null
          : (details) => widget.onContextMenu!(
                index,
                details.globalPosition,
              ),
      child: Container(
        height: a7.rowHeight,
        decoration: BoxDecoration(
          color: sel ? a7.soft : Colors.transparent,
          border: Border(bottom: BorderSide(color: a7.line2)),
          // 完整性校验脉冲：校验中 / 通过 / 失败用不同色脉冲
          boxShadow: _pulseShadow(context, f),
        ),
        child: Row(
          children: [
            Expanded(
              child: Container(
                decoration: BoxDecoration(
                  border: sel
                      ? Border(left: BorderSide(color: a7.brand, width: 3))
                      : null,
                ),
                padding: const EdgeInsets.only(left: 7, right: 10),
                alignment: Alignment.centerLeft,
                child: Row(
                  children: [
                    A7FileBadge(file: f),
                    const SizedBox(width: 9),
                    Flexible(
                      child: Text.rich(
                        TextSpan(
                          children: [
                            TextSpan(
                              text: masked ? _mask(f.name) : f.name,
                              style: TextStyle(
                                fontSize: 12,
                                color: sel ? a7.t1 : a7.t2,
                                fontFamily: 'Inter',
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                            if (f.ext.isNotEmpty)
                              TextSpan(
                                text: '.${f.ext}',
                                style: TextStyle(
                                  fontSize: 12,
                                  color: sel ? a7.t2 : a7.t3,
                                  fontFamily: 'Inter',
                                ),
                              ),
                          ],
                        ),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    if (f.isNew) ...[
                      const SizedBox(width: 7),
                      A7Tag(text: 'NEW', color: a7.green),
                    ],
                    if (f.fullPath.isNotEmpty && st.isFavorite(f.fullPath)) ...[
                      const SizedBox(width: 6),
                      Icon(Icons.star, size: 12, color: a7.amber),
                    ],
                    if (f.fullPath.isNotEmpty &&
                        st.tagsFor(f.fullPath).isNotEmpty) ...[
                      const SizedBox(width: 6),
                      Flexible(
                        child: Text(
                          st.tagsFor(f.fullPath).take(2).join(' · '),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 9.5,
                            color: Color(
                              st.tagColor(st.tagsFor(f.fullPath).first),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
            for (final c in cols)
              switch (c.key) {
                'status' => cell(
                    Text(
                      status,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11.5,
                        color: statusNeedsAttention ? a7.amber : a7.t4,
                        fontFamily: 'Inter',
                      ),
                    ),
                    c.width),
                'size' => cell(
                    Text(f.size,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                            fontSize: 12,
                            color: sel ? a7.t1 : a7.t2,
                            fontFamily: 'Inter')),
                    c.width),
                'packed' => cell(
                    Text(f.packed,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                            fontSize: 12,
                            color: sel ? a7.t1 : a7.t2,
                            fontFamily: 'Inter')),
                    c.width),
                'ratio' => cell(
                    A7RatioBar(ratio: f.ratio, compact: c.width < 72), c.width),
                'type' => cell(A7Tag(text: f.type), c.width),
                'date' => cell(
                    Text(f.date,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                            fontSize: 11.5, color: a7.t3, fontFamily: 'Inter')),
                    c.width),
                'crc' => cell(
                    Text(masked ? '••••••••' : f.crc,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.5,
                          color: a7.t3,
                          fontFamily: 'JetBrains Mono',
                          fontFamilyFallback: const [
                            'Menlo',
                            'Consolas',
                            'monospace'
                          ],
                        )),
                    c.width),
                _ => const SizedBox.shrink(),
              },
          ],
        ),
      ),
    );
  }

  // ── 网格模式 ────────────────────────────────────────────────
  Widget _buildGrid(BuildContext context) {
    final a7 = context.a7;
    final st = context.read<AppState>();
    final masked = st.privacyMode;
    final unified = widget.unified && st.isAggregateView;
    return GridView.builder(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 8),
      gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
        maxCrossAxisExtent: 190,
        mainAxisSpacing: 11,
        crossAxisSpacing: 11,
        mainAxisExtent: 148,
      ),
      itemCount: widget.files.length,
      itemBuilder: (context, i) {
        final f = widget.files[i];
        final sel = widget.selected.contains(i) ||
            widget.currentFile == i ||
            _activeCursor == i;
        return _wrapDragAndDrop(
          context,
          f,
          i,
          GestureDetector(
            onTap: () => widget.onSelect(i),
            onDoubleTap: widget.onOpen == null ? null : () => widget.onOpen!(i),
            onSecondaryTapDown: widget.onContextMenu == null
                ? null
                : (details) => widget.onContextMenu!(
                      i,
                      details.globalPosition,
                    ),
            child: Container(
              padding: const EdgeInsets.all(13),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(11),
                border: Border.all(color: sel ? a7.brand : a7.line),
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [a7.panel2, a7.panel],
                ),
                boxShadow: sel
                    ? [
                        BoxShadow(
                            color: a7.brand.withValues(alpha: 0.35),
                            blurRadius: 0,
                            spreadRadius: 1)
                      ]
                    : null,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    height: 62,
                    width: double.infinity,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(8),
                      gradient: LinearGradient(
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                        colors: [
                          f.color,
                          Color.alphaBlend(
                              Colors.black.withValues(alpha: 0.4), f.color)
                        ],
                      ),
                    ),
                    alignment: Alignment.center,
                    child: Stack(
                      children: [
                        Text(
                          f.ext.toUpperCase(),
                          style: const TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w800,
                            color: Colors.white,
                            letterSpacing: 0.5,
                            fontFamily: 'Inter',
                          ),
                        ),
                        Positioned.fill(
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              gradient: LinearGradient(
                                begin: Alignment.topLeft,
                                end: Alignment.bottomRight,
                                colors: [
                                  Colors.white.withValues(alpha: 0.22),
                                  Colors.transparent,
                                ],
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 10),
                  Text(
                    masked ? _mask(f.name) : f.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                      color: a7.t1,
                      fontFamily: 'Inter',
                    ),
                  ),
                  const SizedBox(height: 4),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(f.size,
                          style: TextStyle(
                              fontSize: 10.5,
                              color: a7.t3,
                              fontFamily: 'Inter')),
                      if (unified)
                        Text(
                          f.availability.isEmpty ? '可用' : f.availability,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                              fontSize: 10.5,
                              color: a7.t3,
                              fontFamily: 'Inter'),
                        )
                      else
                        Text(formatVolumeChange(f.ratio, short: true),
                            style: TextStyle(
                                fontSize: 10.5,
                                color: f.ratio < 0 ? a7.amber : a7.brand,
                                fontFamily: 'Inter')),
                    ],
                  ),
                  const Spacer(),
                  A7Tag(
                    text: unified
                        ? (f.sourceLabel.isEmpty ? '本地磁盘' : f.sourceLabel)
                        : f.type,
                    color: unified
                        ? switch (f.sourceKind) {
                            FileSourceKind.local => a7.green,
                            FileSourceKind.mount => a7.brand,
                            FileSourceKind.sync => a7.brand2,
                          }
                        : null,
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _wrapDragAndDrop(
    BuildContext context,
    ArchiveFile file,
    int index,
    Widget child,
  ) {
    if (widget.onMoveToDirectory == null || file.fullPath.isEmpty) {
      return child;
    }
    final dragPaths = _dragPaths(file, index);
    final draggable = Draggable<List<String>>(
      data: dragPaths,
      feedback: Material(
        color: Colors.transparent,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
          decoration: BoxDecoration(
            color: context.a7.panel,
            borderRadius: BorderRadius.circular(7),
            border: Border.all(color: context.a7.brand),
          ),
          child: Text(
            dragPaths.length > 1 ? '${dragPaths.length} 个项目' : file.fullName,
            style: TextStyle(
              color: context.a7.t1,
              fontSize: 11,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
      ),
      childWhenDragging: Opacity(opacity: 0.45, child: child),
      child: child,
    );
    if (file.kind != 'directory') return draggable;
    return DragTarget<List<String>>(
      onWillAcceptWithDetails: (details) =>
          details.data.isNotEmpty &&
          !details.data.any(
            (source) =>
                source == file.fullPath ||
                source.startsWith('${file.fullPath}/') ||
                _parentOf(source) == file.fullPath,
          ),
      onAcceptWithDetails: (details) {
        widget.onMoveToDirectory!(details.data, file.fullPath);
      },
      builder: (context, candidates, rejected) {
        if (candidates.isEmpty) return draggable;
        return DecoratedBox(
          decoration: BoxDecoration(
            border: Border.all(color: context.a7.brand, width: 2),
            borderRadius: BorderRadius.circular(7),
          ),
          child: draggable,
        );
      },
    );
  }

  List<String> _dragPaths(ArchiveFile file, int index) {
    if (widget.selected.contains(index) && widget.selected.length > 1) {
      return [
        for (final selectedIndex in widget.selected)
          if (selectedIndex >= 0 &&
              selectedIndex < widget.files.length &&
              widget.files[selectedIndex].fullPath.isNotEmpty)
            widget.files[selectedIndex].fullPath,
      ];
    }
    return [file.fullPath];
  }

  static String _parentOf(String path) {
    final normalized = path.replaceAll('\\', '/');
    final slash = normalized.lastIndexOf('/');
    return slash > 0 ? normalized.substring(0, slash) : '/';
  }

  static String _mask(String s) =>
      s.length <= 2 ? '••' : '${s.substring(0, 1)}${'•' * (s.length - 1)}';
}

/// 原型 `.batchbar`：多选后出现的批量操作栏。
class A7BatchBar extends StatelessWidget {
  final int count;
  final VoidCallback onCompress;
  final VoidCallback? onBatchRename;
  final VoidCallback? onCompare;
  final VoidCallback onClear;

  const A7BatchBar({
    super.key,
    required this.count,
    required this.onCompress,
    this.onBatchRename,
    this.onCompare,
    required this.onClear,
  });

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      decoration: BoxDecoration(
        color: a7.soft,
        border: Border(bottom: BorderSide(color: a7.line)),
      ),
      child: Row(
        children: [
          Text(
            '已选择 $count 个文件',
            style: TextStyle(
              fontSize: 12,
              color: a7.brand,
              fontWeight: FontWeight.w600,
              fontFamily: 'Inter',
            ),
          ),
          const Spacer(),
          if (onBatchRename != null) ...[
            _batchBtn(context, 'type', '批量重命名', onBatchRename!, filled: false),
            const SizedBox(width: 8),
          ],
          if (onCompare != null && count == 2) ...[
            _batchBtn(context, 'search', '比较', onCompare!, filled: false),
            const SizedBox(width: 8),
          ],
          _batchBtn(context, 'archive', '一起压缩', onCompress),
          const SizedBox(width: 8),
          _batchBtn(context, 'x', '取消选择', onClear, filled: false),
        ],
      ),
    );
  }

  Widget _batchBtn(
    BuildContext context,
    String icon,
    String label,
    VoidCallback onTap, {
    bool filled = true,
  }) {
    final a7 = context.a7;
    return Material(
      color: filled ? a7.brand : Colors.transparent,
      borderRadius: BorderRadius.circular(7),
      child: InkWell(
        borderRadius: BorderRadius.circular(7),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(7),
            border: filled ? null : Border.all(color: a7.line),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              A7Icon(icon, size: 13, color: filled ? Colors.white : a7.t2),
              const SizedBox(width: 5),
              Text(
                label,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                  fontFamily: 'Inter',
                  color: filled ? Colors.white : a7.t2,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
