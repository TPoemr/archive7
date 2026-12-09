import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/ai/ai_analyzer.dart';
import '../../core/state/app_state.dart';
import '../../core/state/models.dart';
import '../../core/theme/theme_extension.dart';
import '../../engine/archive_engine.dart';
import '../icons/a7_icons.dart';
import '../widgets/controls.dart';
import '../widgets/media_playlist_dialog.dart';
import '../widgets/trash_dialog.dart';
import '../../core/theme/tokens.dart';
import '../widgets/treemap.dart';

class A7InsightsView extends StatefulWidget {
  const A7InsightsView({super.key});

  @override
  State<A7InsightsView> createState() => _A7InsightsViewState();
}

class _A7InsightsViewState extends State<A7InsightsView> {
  String _archiveFingerprint = '<initial>';

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    final st = context.watch<AppState>();
    final fingerprint =
        '${st.currentDir}|${st.files.where((f) => f.kind == 'archive' && f.fullPath.isNotEmpty).map((f) => '${f.fullPath}:${f.sizeBytes}:${f.date}').join('|')}';
    if (fingerprint != _archiveFingerprint && !st.archiveInsightsLoading) {
      _archiveFingerprint = fingerprint;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) st.refreshArchiveInsights();
      });
    }
    return ListView(
      padding: const EdgeInsets.all(18),
      children: [
        // 标题
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '数据画像',
              style: TextStyle(
                fontSize: 20,
                fontWeight: FontWeight.w700,
                letterSpacing: -0.4,
                color: a7.t1,
                fontFamily: 'Inter',
              ),
            ),
            const SizedBox(height: 4),
            Text(
              '看清每一个字节的去向，发现被浪费的空间。',
              style: TextStyle(fontSize: 12, color: a7.t3, fontFamily: 'Inter'),
            ),
          ],
        ),
        const SizedBox(height: 16),

        _reclaimHero(context),

        LayoutBuilder(builder: (context, c) {
          final wide = c.maxWidth >= 980;
          if (wide) {
            return Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(flex: 115, child: _treemapPanel(context)),
                const SizedBox(width: 13),
                Expanded(flex: 85, child: _rightColumn(context)),
              ],
            );
          }
          return Column(
            children: [
              _treemapPanel(context),
              const SizedBox(height: 13),
              _rightColumn(context),
            ],
          );
        }),
      ],
    );
  }

  // ── 空间回收中心（P2-3） ───────────────────────────────────
  /// 打开真实回收站（读取 XDG Trash）。
  Future<void> _showTrashDialog(BuildContext context) async {
    final st = context.read<AppState>();
    await showDialog<void>(
      context: context,
      builder: (ctx) => const A7TrashDialog(),
    );
    // 关闭后刷新建议（可能有文件被还原）
    await st.refreshSuggestions();
  }

  Widget _reclaimHero(BuildContext context) {
    final a7 = context.a7;
    final st = context.watch<AppState>();
    final pending = st.suggestions.where((s) => !s.applied).length;
    final avail = st.reclaimTotalBytes;
    final done = st.reclaimedBytes;
    final pct = ((done / (done + avail == 0 ? 1 : done + avail)) * 100)
        .round()
        .clamp(0, 100);

    return Container(
      margin: const EdgeInsets.only(bottom: 14),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        borderRadius: A7Radius.mB,
        border: Border.all(color: a7.line),
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [a7.greenSoft, a7.panel],
          stops: const [0, 0.75],
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 38,
                height: 38,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(10),
                  gradient: const LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [Color(0xFF34d399), Color(0xFF059669)],
                  ),
                ),
                child: const A7Icon(A7Icons.zap, size: 19, color: Colors.white),
              ),
              const SizedBox(width: 10),
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '空间回收中心',
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                      color: a7.t1,
                      fontFamily: 'Inter',
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '把洞察变成实打实的可用空间',
                    style: TextStyle(
                        fontSize: 10.5, color: a7.t3, fontFamily: 'Inter'),
                  ),
                ],
              ),
            ],
          ),
          const SizedBox(height: 13),
          Row(
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: [
              Text(
                AppState.fmtBytes(avail),
                style: TextStyle(
                  fontSize: 24,
                  fontWeight: FontWeight.w800,
                  letterSpacing: -0.6,
                  color: a7.green,
                  fontFamily: 'JetBrains Mono',
                  fontFamilyFallback: const ['Menlo', 'Consolas', 'monospace'],
                ),
              ),
              const SizedBox(width: 5),
              Text(
                '可回收',
                style:
                    TextStyle(fontSize: 12, color: a7.t3, fontFamily: 'Inter'),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Container(
            height: 6,
            decoration: BoxDecoration(
              color: a7.line,
              borderRadius: BorderRadius.circular(4),
            ),
            child: FractionallySizedBox(
              alignment: Alignment.centerLeft,
              widthFactor: pct / 100,
              child: Container(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(4),
                  gradient: LinearGradient(
                    colors: [a7.green, const Color(0xFF059669)],
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(height: 9),
          Row(
            children: [
              Text(
                '$pending 项待处理 · 已回收 ${AppState.fmtBytes(done)}',
                style:
                    TextStyle(fontSize: 11, color: a7.t3, fontFamily: 'Inter'),
              ),
              const Spacer(),
              A7ToolButton(
                label: '回收站',
                icon: A7Icons.trash,
                onTap: () => _showTrashDialog(context),
              ),
              const SizedBox(width: 7),
              Material(
                color: pending > 0 ? a7.green : a7.panel3,
                borderRadius: BorderRadius.circular(7),
                child: InkWell(
                  borderRadius: BorderRadius.circular(7),
                  onTap: pending > 0
                      ? () => _confirmReclaimAll(context, st)
                      : null,
                  child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        A7Icon(
                          A7Icons.zap,
                          size: 12,
                          color: pending > 0 ? Colors.white : a7.t4,
                        ),
                        const SizedBox(width: 5),
                        Text(
                          '一键回收全部',
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w700,
                            fontFamily: 'Inter',
                            color: pending > 0 ? Colors.white : a7.t4,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ),
          if (st.reclaimLog.isNotEmpty) ...[
            const SizedBox(height: 11),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
              decoration: BoxDecoration(
                color: a7.panel2,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: a7.line2),
              ),
              child: Column(
                children: [
                  for (final r in st.reclaimLog.take(3))
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 3),
                      child: Row(
                        children: [
                          A7Icon(A7Icons.check, size: 12, color: a7.green),
                          const SizedBox(width: 7),
                          Expanded(
                            child: Text(
                              r.title,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                  fontSize: 11,
                                  color: a7.t2,
                                  fontFamily: 'Inter'),
                            ),
                          ),
                          Text(
                            '+${r.gain}',
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w700,
                              color: a7.green,
                              fontFamily: 'Inter',
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  // ── 归档构成 ───────────────────────────────────────────────
  Widget _treemapPanel(BuildContext context) {
    final a7 = context.a7;
    final st = context.watch<AppState>();

    final archiveEntries = st.archiveInsightEntries
        .where((e) => !e.isDirectory && e.size > 0)
        .toList()
      ..sort((a, b) => b.size.compareTo(a.size));
    final usingArchiveContent = archiveEntries.isNotEmpty;
    final fileEntries = st.files.where((f) => f.sizeBytes > 0).toList()
      ..sort((a, b) => b.sizeBytes.compareTo(a.sizeBytes));
    final sizedCount =
        usingArchiveContent ? archiveEntries.length : fileEntries.length;
    final totalBytes = usingArchiveContent
        ? archiveEntries.fold<int>(0, (s, e) => s + e.size)
        : fileEntries.fold<int>(0, (s, f) => s + f.sizeBytes);
    final packedBytes = usingArchiveContent
        ? archiveEntries.fold<int>(0, (s, e) => s + e.packedSize)
        : fileEntries.fold<int>(0, (s, f) => s + f.packedBytes);
    final avgRatio = totalBytes > 0
        ? ((totalBytes - packedBytes) * 100 / totalBytes).round()
        : 0;
    final maxRatio = sizedCount == 0
        ? 0
        : usingArchiveContent
            ? archiveEntries.map((e) => e.ratio).reduce((a, b) => a > b ? a : b)
            : fileEntries.map((e) => e.ratio).reduce((a, b) => a > b ? a : b);

    final records = <({
      String name,
      int size,
      int packed,
      int ratio,
      Color color,
    })>[
      if (usingArchiveContent)
        for (final e in archiveEntries)
          (
            name: e.name,
            size: e.size,
            packed: e.packedSize,
            ratio: e.ratio,
            color: _archiveColor(e.name),
          )
      else
        for (final f in fileEntries)
          (
            name: f.fullName,
            size: f.sizeBytes,
            packed: f.packedBytes,
            ratio: f.ratio,
            color: f.color,
          ),
    ];
    final top = records.take(6).toList();
    final rest = records.skip(6).toList();
    final entries = <TreemapEntry>[
      for (final f in top)
        TreemapEntry(
          name: f.name,
          size: f.size,
          sizeLabel: AppState.fmtBytes(f.size),
          color: f.color,
        ),
      if (rest.isNotEmpty)
        TreemapEntry(
          name: '其他 (${rest.length} 项)',
          size: rest.fold<int>(0, (s, f) => s + f.size),
          sizeLabel: AppState.fmtBytes(
            rest.fold<int>(0, (s, f) => s + f.size),
          ),
          color: const Color(0xFF64748b),
        ),
    ];

    return A7Panel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          A7PanelHeader(
            title: usingArchiveContent ? '归档内容构成' : '当前目录文件构成',
            icon: A7Icons.treemap,
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (st.archiveInsightsLoading)
                  const SizedBox(
                    width: 12,
                    height: 12,
                    child: CircularProgressIndicator(strokeWidth: 1.5),
                  ),
                const SizedBox(width: 6),
                Text(
                  '${usingArchiveContent ? '聚合归档内容' : '未读取归档内容'} · '
                  '${AppState.fmtBytes(totalBytes)}',
                  style: TextStyle(
                      fontSize: 11, color: a7.t3, fontFamily: 'Inter'),
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),
          if (entries.isEmpty)
            SizedBox(
              height: 120,
              child: Center(
                child: Text(
                  st.archiveInsightError ?? '当前目录暂无可统计的文件，请先在「文件浏览」中打开一个目录',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                      fontSize: 11.5, color: a7.t3, fontFamily: 'Inter'),
                ),
              ),
            )
          else
            A7Treemap(entries: entries, big: true, height: 200),
          const SizedBox(height: 13),
          LayoutBuilder(builder: (context, c) {
            final w = (c.maxWidth - 9) / 2;
            return Wrap(
              spacing: 9,
              runSpacing: 9,
              children: [
                SizedBox(
                    width: w,
                    child: _metric(
                        context, '总文件', '$sizedCount', 'package', a7.t1)),
                SizedBox(
                    width: w,
                    child: _metric(context, '压缩后',
                        AppState.fmtBytes(packedBytes), 'database', a7.t1)),
                SizedBox(
                    width: w,
                    child: _metric(
                        context,
                        '平均体积变化',
                        formatVolumeChange(avgRatio, short: true),
                        'trend',
                        a7.t1)),
                SizedBox(
                    width: w,
                    child: _metric(
                        context,
                        '最佳体积变化',
                        formatVolumeChange(maxRatio, short: true),
                        'zap',
                        maxRatio >= 0 ? a7.green : a7.amber)),
              ],
            );
          }),
        ],
      ),
    );
  }

  Widget _metric(BuildContext context, String label, String value, String icon,
      Color valueColor) {
    final a7 = context.a7;
    return Container(
      padding: const EdgeInsets.fromLTRB(11, 10, 11, 10),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(9),
        border: Border.all(color: a7.line),
        color: a7.panel2,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              A7Icon(icon, size: 12, color: a7.t3),
              const SizedBox(width: 5),
              Flexible(
                child: Text(
                  label,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                      fontSize: 10, color: a7.t3, fontFamily: 'Inter'),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            value,
            style: TextStyle(
              fontSize: 17,
              fontWeight: FontWeight.w700,
              letterSpacing: -0.4,
              color: valueColor,
              fontFamily: 'JetBrains Mono',
              fontFamilyFallback: const ['Menlo', 'Consolas', 'monospace'],
            ),
          ),
        ],
      ),
    );
  }

  static Color _archiveColor(String name) {
    final dot = name.lastIndexOf('.');
    final ext = dot >= 0 ? name.substring(dot + 1).toLowerCase() : '';
    return switch (ext) {
      'jpg' || 'jpeg' || 'png' || 'gif' || 'webp' => const Color(0xFFec4899),
      'mp4' || 'mkv' || 'mov' || 'avi' => const Color(0xFF0ea5e9),
      'pdf' || 'doc' || 'docx' => const Color(0xFFf97316),
      'dart' ||
      'js' ||
      'ts' ||
      'py' ||
      'go' ||
      'rs' ||
      'c' ||
      'cpp' =>
        const Color(0xFF6366f1),
      _ => const Color(0xFF64748b),
    };
  }

  // ── 右列：建议 + 收益榜 + 重复检测 ──────────────────────────
  Widget _rightColumn(BuildContext context) {
    final a7 = context.a7;
    final st = context.watch<AppState>();
    final pending = st.suggestions.where((s) => !s.applied).length;
    final benefits = _topBenefitFiles(st);
    final dups = _dupGroups(st);

    return Column(
      children: [
        A7Panel(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              A7PanelHeader(
                title: '空间优化建议',
                icon: A7Icons.alert,
                trailing: Text(
                  '$pending 项待处理',
                  style: TextStyle(
                      fontSize: 11, color: a7.amber, fontFamily: 'Inter'),
                ),
              ),
              const SizedBox(height: 12),
              if (st.suggestions.isEmpty)
                Text('未发现可优化项（重复 / 陈旧 / 临时文件）',
                    style: TextStyle(
                        fontSize: 11, color: a7.t3, fontFamily: 'Inter'))
              else
                for (var i = 0; i < st.suggestions.length; i++)
                  _suggestRow(context, i, st.suggestions[i]),
            ],
          ),
        ),
        const SizedBox(height: 13),
        A7Panel(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              A7PanelHeader(
                title: '智能分析',
                icon: A7Icons.activity,
                trailing: TextButton(
                  onPressed: () => st.refreshAiSuggestions(),
                  child: const Text('重新分析'),
                ),
              ),
              const SizedBox(height: 8),
              Text(
                '仅分析文件名、大小与压缩率，不读取内容、不联网；'
                '可执行的重复项仍需确认后进入回收站。',
                style: TextStyle(fontSize: 11, color: a7.t3),
              ),
              const SizedBox(height: 8),
              if (st.suggestions.isEmpty)
                Text('暂无可分析的数据', style: TextStyle(fontSize: 11, color: a7.t3))
              else
                for (final insight
                    in AiAnalyzer.insights(st.suggestions).take(5))
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          insight.title,
                          style: const TextStyle(
                              fontSize: 12, fontWeight: FontWeight.w600),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '${insight.reason} · ${insight.gainLabel}'
                          '${insight.actionable ? ' · 可一键回收' : ''}',
                          style: TextStyle(fontSize: 11, color: a7.t3),
                        ),
                      ],
                    ),
                  ),
            ],
          ),
        ),
        const SizedBox(height: 13),
        _mediaLibraryPanel(context, st),
        const SizedBox(height: 13),
        A7Panel(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const A7PanelHeader(title: '压缩收益排行', icon: A7Icons.trend),
              const SizedBox(height: 11),
              if (benefits.isEmpty)
                Text('暂无可计算的压缩收益数据',
                    style: TextStyle(
                        fontSize: 11, color: a7.t3, fontFamily: 'Inter'))
              else
                for (var i = 0; i < benefits.length; i++)
                  _benefitRow(context, benefits[i], i),
              const SizedBox(height: 16),
              A7PanelHeader(
                title: '重复文件检测',
                icon: A7Icons.copyall,
                trailing: Text(
                  _dupSummary(st),
                  style: TextStyle(
                      fontSize: 11, color: a7.amber, fontFamily: 'Inter'),
                ),
              ),
              const SizedBox(height: 11),
              if (dups.isEmpty)
                Text('未发现内容指纹相同的重复文件',
                    style: TextStyle(
                        fontSize: 11, color: a7.t3, fontFamily: 'Inter'))
              else
                for (final d in dups) _dupRow(context, d),
            ],
          ),
        ),
      ],
    );
  }

  static const _mediaExts = {
    'mp3',
    'm4a',
    'aac',
    'flac',
    'ogg',
    'opus',
    'wav',
    'wma',
    'ape',
    'mp4',
    'mkv',
    'mov',
    'avi',
    'webm',
    'm4v',
    'flv',
    'wmv',
    'mpeg',
  };

  List<MediaPlaylistItem> _mediaItems(AppState st) {
    final out = <MediaPlaylistItem>[];
    for (final e in st.archiveInsightEntries) {
      if (e.isDirectory) continue;
      final sep = e.path.indexOf('::');
      if (sep <= 0) continue;
      final ext = e.name.split('.').last.toLowerCase();
      if (!_mediaExts.contains(ext)) continue;
      out.add(MediaPlaylistItem(
        archivePath: e.path.substring(0, sep),
        entryPath: e.path.substring(sep + 2),
        name: e.name,
        size: e.size,
      ));
    }
    return out;
  }

  Widget _mediaLibraryPanel(BuildContext context, AppState st) {
    final a7 = context.a7;
    final items = _mediaItems(st);
    return A7Panel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          A7PanelHeader(
            title: '归档媒体库',
            icon: A7Icons.video,
            trailing: items.isEmpty
                ? null
                : A7ToolButton(
                    label: '播放全部',
                    icon: A7Icons.play,
                    onTap: () => showDialog<void>(
                      context: context,
                      builder: (_) => MediaPlaylistDialog(items: items),
                    ),
                  ),
          ),
          const SizedBox(height: 10),
          if (items.isEmpty)
            Text('当前目录的归档内未发现音视频条目。',
                style: TextStyle(fontSize: 11, color: a7.t3))
          else
            for (var i = 0; i < items.take(12).length; i++)
              Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: Row(
                  children: [
                    A7Icon(A7Icons.video, size: 12, color: a7.t3),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        items[i].name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 11, color: a7.t2),
                      ),
                    ),
                    Text(AppState.fmtBytes(items[i].size),
                        style: TextStyle(fontSize: 10.5, color: a7.t3)),
                    const SizedBox(width: 6),
                    A7IconButton(
                      icon: A7Icons.play,
                      size: 18,
                      tooltip: '流式播放',
                      onTap: () => showDialog<void>(
                        context: context,
                        builder: (_) => MediaPlaylistDialog(
                          items: items,
                          initialIndex: i,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
          if (items.length > 12)
            Text('… 其余 ${items.length - 12} 项在「播放全部」队列中',
                style: TextStyle(fontSize: 10.5, color: a7.t4)),
        ],
      ),
    );
  }

  /// 压缩收益排行：按真实「节省字节数」排序取前 4。
  List<BenefitRow> _topBenefitFiles(AppState st) {
    if (st.archiveInsightEntries.isNotEmpty) {
      final list = st.archiveInsightEntries
          .where((e) => !e.isDirectory && e.size > 0 && e.packedSize > 0)
          .toList()
        ..sort((a, b) {
          final sa = a.size - a.packedSize;
          final sb = b.size - b.packedSize;
          return sb.compareTo(sa);
        });
      return list.take(4).map((e) {
        final saved = e.size - e.packedSize;
        return BenefitRow(
          name: e.name,
          before: AppState.fmtBytes(e.size),
          after: AppState.fmtBytes(e.packedSize),
          gain: saved > 0 ? '${e.ratio}%' : '—',
        );
      }).toList();
    }

    final list = st.files
        .where((f) =>
            f.kind == 'archive' &&
            f.sizeBytes > 0 &&
            f.packedBytes > 0 &&
            f.sizeBytes != f.packedBytes)
        .toList()
      ..sort((a, b) {
        final sa = a.sizeBytes - a.packedBytes;
        final sb = b.sizeBytes - b.packedBytes;
        return sb.compareTo(sa);
      });
    return list.take(4).map((f) {
      final saved = f.sizeBytes - f.packedBytes;
      return BenefitRow(
        name: f.fullName,
        before: AppState.fmtBytes(f.sizeBytes),
        after:
            AppState.fmtBytes(f.packedBytes > 0 ? f.packedBytes : f.sizeBytes),
        gain: saved > 0 ? '${f.ratio}%' : '—',
      );
    }).toList();
  }

  /// 重复文件检测：按「原始字节数相同」分组，找出可能重复的文件。
  List<DupRow> _dupGroups(AppState st) {
    if (st.archiveInsightEntries.isNotEmpty) {
      final byContent =
          <String, List<({String archive, ArchiveEntry entry})>>{};
      for (final e in st.archiveInsightEntries) {
        if (e.isDirectory || e.size <= 0 || e.crc == null || e.crc!.isEmpty) {
          continue;
        }
        final sep = e.path.lastIndexOf('::');
        if (sep <= 0) continue;
        final archive = e.path.substring(0, sep);
        byContent
            .putIfAbsent('$archive|${e.size}:${e.crc}', () => [])
            .add((archive: archive, entry: e));
      }
      final dups = <DupRow>[];
      for (final group in byContent.values) {
        if (group.length < 2) continue;
        final first = group.first;
        final sep = first.entry.path.lastIndexOf('::');
        dups.add(DupRow(
          name: first.entry.name,
          info:
              '另 ${group.length - 1} 个 CRC/大小相同 · 每个 ${AppState.fmtBytes(first.entry.size)}',
          archivePath: first.archive,
          entryPaths: [
            for (final item in group.skip(1))
              item.entry.path.substring(sep + 2),
          ],
        ));
      }
      return dups.take(4).toList();
    }

    return st.suggestions
        .where((s) => s.kind == 'duplicate' && s.isActionable)
        .take(4)
        .map((s) => DupRow(name: s.title, info: s.desc))
        .toList();
  }

  /// 重复文件可节省空间摘要。
  String _dupSummary(AppState st) {
    if (st.archiveInsightEntries.isNotEmpty) {
      final byContent = <String, List<ArchiveEntry>>{};
      for (final e in st.archiveInsightEntries) {
        if (e.isDirectory || e.size <= 0 || e.crc == null || e.crc!.isEmpty) {
          continue;
        }
        final sep = e.path.lastIndexOf('::');
        if (sep <= 0) continue;
        final archive = e.path.substring(0, sep);
        byContent.putIfAbsent('$archive|${e.size}:${e.crc}', () => []).add(e);
      }
      var reclaimable = 0;
      for (final group in byContent.values) {
        if (group.length > 1) {
          reclaimable += group.first.size * (group.length - 1);
        }
      }
      return reclaimable > 0 ? '可省 ${AppState.fmtBytes(reclaimable)}' : '无重复';
    }
    final bytes = st.suggestions
        .where((s) => s.kind == 'duplicate')
        .fold<int>(0, (sum, s) => sum + s.gainBytes);
    return bytes > 0 ? '可省 ${AppState.fmtBytes(bytes)}' : '无重复';
  }

  Widget _suggestRow(BuildContext context, int i, Suggestion s) {
    final a7 = context.a7;
    final st = context.read<AppState>();
    final tone = switch (s.tone) {
      'amber' => a7.amber,
      'cyan' => a7.cyan,
      'violet' => a7.violet,
      'green' => a7.green,
      'red' => a7.red,
      _ => a7.brand,
    };

    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Container(
        padding: const EdgeInsets.all(11),
        decoration: BoxDecoration(
          borderRadius: A7Radius.mB,
          border: Border.all(
              color: s.applied ? a7.green.withValues(alpha: 0.3) : a7.line),
          color: s.applied ? a7.greenSoft : a7.panel2,
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            A7Icon(s.icon, size: 16, color: tone),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          s.title,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: a7.t1,
                            fontFamily: 'Inter',
                          ),
                        ),
                      ),
                      if (s.applied) ...[
                        const SizedBox(width: 6),
                        Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 6, vertical: 2),
                          decoration: BoxDecoration(
                            color: a7.greenSoft,
                            borderRadius: BorderRadius.circular(5),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              A7Icon(A7Icons.check, size: 10, color: a7.green),
                              const SizedBox(width: 3),
                              Text(
                                '已回收 ${s.gain}',
                                style: TextStyle(
                                  fontSize: 9.5,
                                  fontWeight: FontWeight.w700,
                                  color: a7.green,
                                  fontFamily: 'Inter',
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 3),
                  Text(
                    s.desc,
                    style: TextStyle(
                      fontSize: 11,
                      height: 1.5,
                      color: a7.t3,
                      fontFamily: 'Inter',
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 10),
            Material(
              color: s.applied ? a7.panel3 : tone,
              borderRadius: BorderRadius.circular(7),
              child: InkWell(
                borderRadius: BorderRadius.circular(7),
                onTap: s.applied ? null : () => _confirmApply(context, st, i),
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  child: Text(
                    s.applied
                        ? '已应用 ✓'
                        : (s.kind == 'stale' ? '查看清单' : '${s.gain} · 应用'),
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      fontFamily: 'Inter',
                      color: s.applied ? a7.t4 : Colors.white,
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 单条建议执行前确认：展示真实路径清单与判定依据，绝不盲删。
  Future<void> _confirmApply(BuildContext context, AppState st, int i) async {
    final s = st.suggestions[i];
    if (s.kind == 'stale') {
      await _showPathList(context, s);
      return;
    }
    final ok = await _showReclaimConfirm(context, [s]);
    if (ok == true) await st.applySuggestion(i);
  }

  /// 一键回收前确认：汇总所有可执行建议的路径与体积。
  Future<void> _confirmReclaimAll(BuildContext context, AppState st) async {
    final actionable =
        st.suggestions.where((s) => !s.applied && s.isActionable).toList();
    if (actionable.isEmpty) return;
    final ok = await _showReclaimConfirm(context, actionable);
    if (ok == true) await st.reclaimAll();
  }

  Future<bool?> _showReclaimConfirm(
      BuildContext context, List<Suggestion> items) {
    final a7 = context.a7;
    final paths = [for (final s in items) ...s.paths];
    final bytes = items.fold<int>(0, (t, s) => t + s.gainBytes);
    final hasStale = items.any((s) => s.kind == 'stale');
    return showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: Text('确认回收 ${paths.length} 个文件'),
        content: SizedBox(
          width: 480,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '合计 ${AppState.fmtBytes(bytes)}，将移入回收站（可恢复）。',
                style: TextStyle(fontSize: 12, color: a7.t2),
              ),
              const SizedBox(height: 8),
              Text(
                items.any((s) => s.kind == 'duplicate')
                    ? '重复判定已通过全量 SHA-256 校验，每组保留一份。'
                    : '临时文件判定基于扩展名规则（.tmp/.bak/.swp 等）。',
                style: TextStyle(fontSize: 11, color: a7.t3),
              ),
              if (hasStale) ...[
                const SizedBox(height: 6),
                Text(
                  '注意：包含"陈旧大文件"建议——旧不等于无用，请逐条核对。',
                  style: TextStyle(fontSize: 11, color: a7.amber),
                ),
              ],
              const SizedBox(height: 10),
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 220),
                child: SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      for (final p in paths.take(30))
                        Padding(
                          padding: const EdgeInsets.only(bottom: 3),
                          child: Text(
                            p,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                                fontSize: 10.5,
                                color: a7.t3,
                                fontFamily: 'JetBrains Mono'),
                          ),
                        ),
                      if (paths.length > 30)
                        Text(
                          '… 其余 ${paths.length - 30} 项',
                          style: TextStyle(fontSize: 10.5, color: a7.t4),
                        ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('确认回收'),
          ),
        ],
      ),
    );
  }

  /// 陈旧建议只给清单查看，不提供一键执行。
  Future<void> _showPathList(BuildContext context, Suggestion s) {
    final a7 = context.a7;
    return showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(s.title),
        content: SizedBox(
          width: 480,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '旧不等于无用：以下文件仅提示存在，请人工确认用途后自行处理，'
                '本建议不参与一键回收。',
                style: TextStyle(fontSize: 11.5, height: 1.5, color: a7.amber),
              ),
              const SizedBox(height: 10),
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 260),
                child: SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      for (final p in s.paths)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 3),
                          child: Text(
                            p,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                                fontSize: 10.5,
                                color: a7.t3,
                                fontFamily: 'JetBrains Mono'),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  Widget _benefitRow(BuildContext context, BenefitRow b, int rank) {
    final a7 = context.a7;
    return Container(
      margin: const EdgeInsets.only(bottom: 7),
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 8),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: a7.line2),
        color: a7.panel2,
      ),
      child: Row(
        children: [
          Container(
            width: 18,
            height: 18,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: a7.soft,
              borderRadius: BorderRadius.circular(5),
            ),
            child: Text(
              '${rank + 1}',
              style: TextStyle(
                fontSize: 9,
                fontWeight: FontWeight.w700,
                color: a7.brand,
                fontFamily: 'Inter',
              ),
            ),
          ),
          const SizedBox(width: 9),
          Expanded(
            child: Text(
              b.name,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w600,
                color: a7.t1,
                fontFamily: 'Inter',
              ),
            ),
          ),
          Text(
            '${b.before}→${b.after}',
            style: TextStyle(
              fontSize: 10.5,
              color: a7.t2,
              fontFamily: 'JetBrains Mono',
              fontFamilyFallback: const ['Menlo', 'Consolas', 'monospace'],
            ),
          ),
          const SizedBox(width: 10),
          Text(
            b.gain,
            style: TextStyle(
              fontSize: 10.5,
              fontWeight: FontWeight.w700,
              color: a7.green,
              fontFamily: 'JetBrains Mono',
              fontFamilyFallback: const ['Menlo', 'Consolas', 'monospace'],
            ),
          ),
        ],
      ),
    );
  }

  Widget _dupRow(BuildContext context, DupRow d) {
    final a7 = context.a7;
    return Container(
      margin: const EdgeInsets.only(bottom: 7),
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 8),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: a7.amber),
        color: a7.amberSoft,
      ),
      child: Row(
        children: [
          A7Icon(A7Icons.alert, size: 14, color: a7.amber),
          const SizedBox(width: 9),
          Expanded(
            child: Text(
              d.name,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w600,
                color: a7.t1,
                fontFamily: 'Inter',
              ),
            ),
          ),
          Text(
            d.info,
            style: TextStyle(
              fontSize: 10,
              fontWeight: FontWeight.w600,
              color: a7.amber,
              fontFamily: 'Inter',
            ),
          ),
          if (d.archivePath.isNotEmpty && d.entryPaths.isNotEmpty) ...[
            const SizedBox(width: 7),
            TextButton(
              onPressed: () => _deduplicate(context, d),
              style: TextButton.styleFrom(
                minimumSize: const Size(0, 26),
                padding: const EdgeInsets.symmetric(horizontal: 7),
                textStyle: const TextStyle(fontSize: 10),
              ),
              child: const Text('去重'),
            ),
          ],
        ],
      ),
    );
  }

  Future<void> _deduplicate(BuildContext context, DupRow row) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('生成去重副本'),
        content: Text(
          '将从 ${row.archivePath.split('/').last} 中移除 '
          '${row.entryPaths.length} 个重复条目，并生成新的去重归档。'
          '\n\n原归档不会被修改。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('生成副本'),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;
    await context
        .read<AppState>()
        .deduplicateArchive(row.archivePath, row.entryPaths);
  }
}
