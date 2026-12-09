import 'package:flutter/material.dart';

import '../../core/state/models.dart';
import '../../core/theme/theme_extension.dart';
import '../../core/theme/tokens.dart';

/// Treemap 空间占用图。
///
/// 支持两种数据源：
/// 1. **静态布局**（`cells`）—— 传入带 x/y/w/h 的预排布单元（原型风格）
/// 2. **动态布局**（`entries`）—— 按各条目**大小比例**自动排布
///
/// 动态布局采用「squarified treemap」的简化版：
/// 逐行填充，每行按大小比例分配宽度，行高由该行最大项决定。
/// 对 5–20 个条目的归档内容，效果接近专业工具且实现轻量。
class A7Treemap extends StatelessWidget {
  /// 静态单元（与 [entries] 二选一）。
  final List<TreeCell> cells;

  /// 动态条目（按大小比例排布）。
  final List<TreemapEntry> entries;

  /// 是否为大尺寸模式（洞察页）。
  final bool big;

  /// 图表高度。
  final double height;

  /// 动态条目点击回调。
  final void Function(TreemapEntry entry)? onEntryTap;

  /// 静态模式点击回调。
  final void Function(TreeCell cell)? onTap;

  const A7Treemap({
    super.key,
    this.cells = const [],
    this.entries = const [],
    this.big = false,
    this.height = 190,
    this.onEntryTap,
    this.onTap,
  });

  /// 原型的行分组：第 1 行 [0,1]，第 2 行 [2,3]，第 3 行 [4,5,6]。
  static const List<List<int>> _rows = [
    [0, 1],
    [2, 3],
    [4, 5, 6],
  ];

  @override
  Widget build(BuildContext context) {
    if (entries.isNotEmpty) {
      return _buildDynamic(context);
    }
    return _buildStatic(context);
  }

  // ── 静态布局 ────────────────────────────────────────────────

  Widget _buildStatic(BuildContext context) {
    final a7 = context.a7;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          height: height,
          child: Column(
            children: [
              for (var r = 0; r < _rows.length; r++) ...[
                if (r > 0) const SizedBox(height: 3),
                Expanded(
                  child: Row(
                    children: [
                      for (var k = 0; k < _rows[r].length; k++) ...[
                        if (k > 0) const SizedBox(width: 3),
                        Expanded(
                          flex: _flexOf(cells, _rows[r][k]),
                          child: _cell(context, a7, cells[_rows[r][k]]),
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 10),
        Wrap(
          spacing: 7,
          runSpacing: 6,
          children: [
            for (final c in cells.take(5))
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 7,
                    height: 7,
                    decoration: BoxDecoration(
                      color: c.color,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                  const SizedBox(width: 4),
                  Text(
                    c.name,
                    style: TextStyle(
                      fontSize: 10,
                      color: a7.t3,
                      fontFamily: 'Inter',
                    ),
                  ),
                ],
              ),
          ],
        ),
      ],
    );
  }

  static int _flexOf(List<TreeCell> cells, int i) {
    if (i >= cells.length) return 1;
    return cells[i].w.round().clamp(1, 1000);
  }

  Widget _cell(BuildContext context, dynamic a7, TreeCell c) {
    return GestureDetector(
      onTap: onTap == null ? null : () => onTap!(c),
      child: Container(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(5),
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              c.color,
              Color.alphaBlend(Colors.black.withValues(alpha: 0.27), c.color),
            ],
          ),
        ),
        padding: const EdgeInsets.fromLTRB(6, 5, 6, 5),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.end,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              c.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 9,
                fontWeight: FontWeight.w700,
                color: Colors.white,
                fontFamily: 'Inter',
              ),
            ),
            Text(
              c.size,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 8.5,
                color: Colors.white70,
                fontFamily: 'Inter',
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ── 动态布局（按大小比例）────────────────────────────────────

  Widget _buildDynamic(BuildContext context) {
    final a7 = context.a7;
    final rows = _layout(entries);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          height: height,
          child: Column(
            children: [
              for (var r = 0; r < rows.length; r++) ...[
                if (r > 0) const SizedBox(height: 3),
                Expanded(
                  flex: rows[r].heightFlex,
                  child: Row(
                    children: [
                      for (var k = 0; k < rows[r].items.length; k++) ...[
                        if (k > 0) const SizedBox(width: 3),
                        Expanded(
                          flex: rows[r].items[k].flex,
                          child: _entryCell(context, rows[r].items[k]),
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 10),
        // 图例：固定列数 + 省略号 + 「更多」，避免 Wrap 在窄屏把长文件名挤重叠。
        LayoutBuilder(
          builder: (context, constraints) {
            final twoColumns = constraints.maxWidth >= 360;
            final columns = twoColumns ? 2 : 1;
            final limit = twoColumns ? 4 : 3;
            final shown = entries.take(limit).toList();
            final rest = entries.length - shown.length;
            final cells = <Widget>[
              for (final e in shown) _legendCell(context, e.color, e.name),
              if (rest > 0)
                _legendCell(context, a7.t4, '+$rest 更多', muted: true),
            ];
            final rows = <Widget>[];
            for (var i = 0; i < cells.length; i += columns) {
              rows.add(
                Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: Row(
                    children: [
                      for (var j = 0; j < columns; j++) ...[
                        if (j > 0) const SizedBox(width: 10),
                        Expanded(
                          child: i + j < cells.length
                              ? cells[i + j]
                              : const SizedBox.shrink(),
                        ),
                      ],
                    ],
                  ),
                ),
              );
            }
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: rows,
            );
          },
        ),
      ],
    );
  }

  /// 单个条目单元。
  Widget _legendCell(BuildContext context, Color color, String name,
      {bool muted = false}) {
    final a7 = context.a7;
    return Tooltip(
      message: name,
      child: Row(
        children: [
          Container(
            width: 7,
            height: 7,
            decoration: BoxDecoration(
              color: color,
              borderRadius: BorderRadius.circular(2),
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: A7Type.micro,
                color: muted ? a7.t4 : a7.t2,
                fontFamily: A7Type.family,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _entryCell(BuildContext context, _LaidEntry e) {
    return GestureDetector(
      onTap: onEntryTap == null ? null : () => onEntryTap!(e.entry),
      child: Container(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(5),
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              e.entry.color,
              Color.alphaBlend(
                Colors.black.withValues(alpha: 0.27),
                e.entry.color,
              ),
            ],
          ),
        ),
        padding: const EdgeInsets.fromLTRB(6, 5, 6, 5),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.end,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              e.entry.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 9,
                fontWeight: FontWeight.w700,
                color: Colors.white,
                fontFamily: 'Inter',
              ),
            ),
            Text(
              e.entry.sizeLabel,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 8.5,
                color: Colors.white70,
                fontFamily: 'Inter',
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 简化 squarified 布局：按大小降序，逐行填充。
  ///
  /// 每行宽度按该行内各项大小之和的比例分配；
  /// 行高与该行最大项大小成正比（归一化）。
  static List<_LaidRow> _layout(List<TreemapEntry> items) {
    if (items.isEmpty) return const [];

    final sorted = [...items]..sort((a, b) => b.size.compareTo(a.size));

    // 单行最多 4 项（过密则难读）
    const perRow = 4;
    final rows = <_LaidRow>[];
    final largest = sorted.first.size == 0 ? 1 : sorted.first.size;

    for (var i = 0; i < sorted.length; i += perRow) {
      final end = (i + perRow).clamp(0, sorted.length);
      final chunk = sorted.sublist(i, end);
      final rowSum = chunk.fold<int>(0, (s, e) => s + e.size);
      final rowMax = chunk.first.size;

      final laid = chunk
          .map((e) => _LaidEntry(
                entry: e,
                // 宽度比例：至少 1，避免极小项消失
                flex:
                    rowSum == 0 ? 1 : (e.size * 1000 ~/ rowSum).clamp(1, 1000),
              ))
          .toList();

      rows.add(_LaidRow(
        items: laid,
        heightFlex: (rowMax * 100 ~/ largest).clamp(8, 100),
      ));
    }

    return rows;
  }
}

/// Treemap 条目（真实归档内容）。
class TreemapEntry {
  /// 条目名。
  final String name;

  /// 原始大小（字节）。
  final int size;

  /// 展示用大小标签。
  final String sizeLabel;

  /// 单元格颜色。
  final Color color;

  const TreemapEntry({
    required this.name,
    required this.size,
    required this.sizeLabel,
    required this.color,
  });
}

/// 布局后的一行。
class _LaidRow {
  final List<_LaidEntry> items;
  final int heightFlex;

  const _LaidRow({required this.items, required this.heightFlex});
}

/// 布局后的单个条目。
class _LaidEntry {
  final TreemapEntry entry;
  final int flex;

  const _LaidEntry({required this.entry, required this.flex});
}
