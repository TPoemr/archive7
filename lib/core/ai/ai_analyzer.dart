import '../state/models.dart';

/// AI/智能洞察条目。
///
/// 这是「确定性分析」产物：只用元数据（大小、类型、路径、压缩率），
/// 不读取文件内容、不联网；所有影响文件的动作仍走现有确认与回收站链路。
class AiInsight {
  const AiInsight({
    required this.id,
    required this.title,
    required this.reason,
    required this.tone,
    this.gainBytes = 0,
    this.actionable = false,
  });

  final String id;
  final String title;
  final String reason;
  final String tone; // amber/cyan/violet/green/red
  final int gainBytes;
  final bool actionable;

  String get gainLabel {
    if (gainBytes <= 0) return '无直接空间收益';
    final mb = gainBytes / (1024 * 1024);
    return mb >= 1024
        ? '预计可省 ${(mb / 1024).toStringAsFixed(1)} GB'
        : '预计可省 ${mb.toStringAsFixed(1)} MB';
  }
}

/// 基于文件元数据的确定性分析器。
class AiAnalyzer {
  const AiAnalyzer._();

  static List<Suggestion> analyze(List<ArchiveFile> files) {
    final out = <Suggestion>[];

    // 1) 同大小重复（精确判重仍由 RecycleScanner 的 SHA-256 完成，
    //    这里只把候选呈现出来，避免对全部磁盘做全量哈希）。
    final groups = <int, List<ArchiveFile>>{};
    for (final f in files) {
      if (f.fullPath.isEmpty || f.sizeBytes <= 0) continue;
      groups.putIfAbsent(f.sizeBytes, () => []).add(f);
    }
    final duplicates = groups.entries
        .where((e) => e.value.length > 1)
        .toList()
      ..sort((a, b) => b.key.compareTo(a.key));
    for (final g in duplicates.take(3)) {
      final paths = g.value.map((f) => f.fullPath).toList();
      final gain = g.key * (g.value.length - 1);
      out.add(Suggestion(
        icon: 'copy',
        tone: 'amber',
        title: '发现 ${g.value.length} 个同大小文件',
        desc: '${g.value.first.fullName} 等文件大小完全相同，建议用「重复检测」做哈希确认后再处理。',
        gain: _fmt(gain),
        gainMb: gain ~/ (1024 * 1024),
        gainBytes: gain,
        paths: paths,
        kind: 'duplicate',
      ));
    }

    // 2) 可压缩但未归档的文本/代码/表格。
    final compressible = files
        .where(
          (f) => f.fullPath.isNotEmpty &&
              const {'code', 'sheet', 'pdf', 'doc'}.contains(f.kind) &&
              f.sizeBytes > 1024 * 1024 &&
              f.kind != 'archive',
        )
        .toList()
      ..sort((a, b) => b.sizeBytes.compareTo(a.sizeBytes));
    if (compressible.isNotEmpty) {
      final total = compressible.fold<int>(0, (n, f) => n + f.sizeBytes);
      out.add(Suggestion(
        icon: 'archive',
        tone: 'cyan',
        title: '${compressible.length} 个文件适合打包归档',
        desc: '源码、表格与文档通常有较高压缩收益；可通过「新建压缩包」批量加入。',
        gain: _fmt(total ~/ 3),
        gainMb: (total ~/ 3) ~/ (1024 * 1024),
        gainBytes: total ~/ 3,
        kind: 'optimize', // 不提供 paths → 不可一键回收
      ));
    }

    // 3) 未受益的归档（压缩后不小于原始大小）。
    final redundant = files
        .where((f) =>
            f.kind == 'archive' &&
            f.sizeBytes > 0 &&
            f.packedBytes >= f.sizeBytes)
        .toList();
    if (redundant.isNotEmpty) {
      out.add(Suggestion(
        icon: 'activity',
        tone: 'violet',
        title: '${redundant.length} 个归档没有压缩收益',
        desc: '可能是已压缩媒体或高熵数据；重压缩收益有限，建议仅核对格式与完整性。',
        gain: '无直接空间收益',
        gainMb: 0,
        kind: 'optimize',
      ));
    }

    return out;
  }

  /// 洞察面板用的轻量视图（与 Suggestion 一一对应）。
  static List<AiInsight> insights(List<Suggestion> suggestions) => suggestions
      .map(
        (s) => AiInsight(
          id: '${s.kind}-${s.title}',
          title: s.title,
          reason: s.desc,
          tone: s.tone,
          gainBytes: s.gainBytes,
          actionable: s.isActionable,
        ),
      )
      .toList();

  static String _fmt(int bytes) {
    final mb = bytes / (1024 * 1024);
    return mb >= 1024
        ? '${(mb / 1024).toStringAsFixed(1)} GB'
        : '${mb.toStringAsFixed(1)} MB';
  }
}
