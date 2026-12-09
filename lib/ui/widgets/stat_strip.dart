import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/files/directory_metrics_service.dart';
import '../../core/state/app_state.dart';
import '../../core/state/models.dart';
import '../../core/theme/theme_extension.dart';
import '../../engine/archive_format_capabilities.dart';
import '../icons/a7_icons.dart';

class A7CountUp extends StatelessWidget {
  final double to;
  final String suffix;
  final int decimals;
  final Duration duration;
  final TextStyle? style;

  const A7CountUp({
    super.key,
    required this.to,
    this.suffix = '',
    this.decimals = 0,
    this.duration = const Duration(milliseconds: 700),
    this.style,
  });

  @override
  Widget build(BuildContext context) {
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: to),
      duration: duration,
      curve: Curves.easeOutCubic,
      builder: (context, value, _) {
        final text = decimals > 0
            ? value.toStringAsFixed(decimals)
            : value.round().toString();
        return Text('$text$suffix', style: style);
      },
    );
  }
}

/// 原型 `.spark`：迷你速率折线（64×26 viewBox）。
///
/// 折叠为等宽 64 高 26 的坐标系，折线宽度按比例缩放。
class A7Sparkline extends StatelessWidget {
  final List<double> points;
  final Color color;
  final double width;
  final double height;

  const A7Sparkline({
    super.key,
    required this.points,
    required this.color,
    this.width = 64,
    this.height = 26,
  });

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: width,
      height: height,
      child: CustomPaint(painter: _SparkPainter(points: points, color: color)),
    );
  }
}

class _SparkPainter extends CustomPainter {
  final List<double> points;
  final Color color;

  _SparkPainter({required this.points, required this.color});

  @override
  void paint(Canvas canvas, Size size) {
    if (points.length < 2) return;
    final maxV = points.reduce((a, b) => a > b ? a : b);
    final minV = points.reduce((a, b) => a < b ? a : b);
    final range = (maxV - minV).abs() < 1e-6 ? 1.0 : maxV - minV;

    final path = Path();
    for (var i = 0; i < points.length; i++) {
      final x = size.width * (i / (points.length - 1));
      final y =
          size.height - ((points[i] - minV) / range * (size.height - 4)) - 2;
      if (i == 0) {
        path.moveTo(x, y);
      } else {
        path.lineTo(x, y);
      }
    }

    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(covariant _SparkPainter old) =>
      old.points != points || old.color != color;
}

/// 四张统计卡：默认全部基于真实文件列表派生；
/// 显式传入参数时覆盖（便于测试或特殊场景）。
class A7StatStrip extends StatelessWidget {
  /// 目录占用覆盖值（GB）；null 时使用递归目录统计。
  final double? compressed;

  /// 归档数量覆盖值；null 时使用统一归档分类统计。
  final int? archives;

  /// 已验证净收益覆盖值（GB）；null 时读取真实归档验证结果。
  final double? saved;

  /// 当前会话任务数覆盖值；null 时读取真实任务列表。
  final int? tools;

  const A7StatStrip({
    super.key,
    this.compressed,
    this.archives,
    this.saved,
    this.tools,
  });

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    final st = context.watch<AppState>();
    final metrics = st.directoryMetrics;
    final directBytes = st.files
        .where((file) => file.kind != 'directory')
        .fold<int>(0, (sum, file) => sum + file.sizeBytes);
    final fallbackArchives = st.files
        .where(
          (file) =>
              file.kind == 'archive' ||
              ArchiveFormatCapabilities.isArchivePath(
                file.fullPath.isNotEmpty ? file.fullPath : file.fullName,
              ),
        )
        .toList();
    final totalBytes = compressed == null
        ? (metrics?.totalBytes ?? directBytes)
        : (compressed! * 1024 * 1024 * 1024).round();
    final archiveCount =
        archives ?? metrics?.archiveCount ?? fallbackArchives.length;
    final archiveBytes = metrics?.archiveBytes ??
        fallbackArchives.fold<int>(0, (sum, file) => sum + file.sizeBytes);
    final savedBytes = saved == null
        ? metrics?.savedBytes
        : (saved! * 1024 * 1024 * 1024).round();
    final verifiedCount = metrics?.verifiedArchiveCount ?? 0;
    final folderPending = compressed == null &&
        st.directoryMetricsLoading &&
        metrics?.folderStatsComplete != true;
    final totalParts = _sizeParts(totalBytes);
    final savedParts = savedBytes == null ? null : _sizeParts(savedBytes);
    final taskCount = tools ?? st.tasks.length;
    final failedTasks =
        st.tasks.where((task) => task.state == TaskState.failed).length;
    final folderSpark = _spark(
      metrics != null && metrics.folderSizes.isNotEmpty
          ? metrics.folderSizes
          : st.files.map((file) => file.sizeBytes),
    );
    final archiveSpark = _spark(
      metrics?.archiveSizes.isNotEmpty == true
          ? metrics!.archiveSizes
          : fallbackArchives.map((file) => file.sizeBytes),
    );
    final savingsSpark = _spark(metrics?.verifiedSavings ?? const <int>[]);
    final taskSpark = _spark(
      st.tasks.map((task) => task.pct.round()),
    );
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 4),
      child: LayoutBuilder(builder: (context, c) {
        final cols = c.maxWidth < 620 ? 2 : 4;
        const gap = 10.0;
        final w = (c.maxWidth - gap * (cols - 1)) / cols;
        return Wrap(
          spacing: gap,
          runSpacing: gap,
          children: [
            SizedBox(
              width: w,
              child: _statCard(
                a7: a7,
                icon: 'zap',
                iconColor: a7.brand,
                label: '目录占用',
                value: folderPending
                    ? _statusValue(a7.t2, '统计中')
                    : _metricValue(a7.t1, totalParts.$1),
                unit: folderPending ? '' : totalParts.$2,
                delta: folderPending
                    ? (st.directoryMetricsProgress.isEmpty
                        ? '正在递归统计文件夹…'
                        : st.directoryMetricsProgress)
                    : _directoryDelta(st, metrics),
                deltaColor: folderPending ? a7.amber : a7.t3,
                spark: folderSpark,
                sparkColor: a7.brand,
              ),
            ),
            SizedBox(
              width: w,
              child: _statCard(
                a7: a7,
                icon: 'package',
                iconColor: a7.cyan,
                label: '归档文件',
                value: A7CountUp(
                    to: archiveCount.toDouble(), style: _numStyle(a7.t1)),
                unit: '个',
                delta: '当前层 · ${_sizeLabel(archiveBytes)}',
                deltaColor: a7.t3,
                spark: archiveSpark,
                sparkColor: a7.cyan,
              ),
            ),
            SizedBox(
              width: w,
              child: _statCard(
                a7: a7,
                icon: 'database',
                iconColor: a7.violet,
                label: '已验证净收益',
                value: savedParts == null
                    ? _statusValue(a7.t3, '—')
                    : _metricValue(
                        savedBytes! >= 0 ? a7.green : a7.amber,
                        savedParts.$1,
                      ),
                unit: savedParts?.$2 ?? '',
                delta: verifiedCount == 0
                    ? '尚无可靠压缩收益数据'
                    : '$verifiedCount 个归档已确认'
                        '${metrics?.archiveSavingsComplete == false ? ' · 部分' : ''}',
                deltaColor: verifiedCount == 0 ? a7.t3 : a7.green,
                spark: savingsSpark,
                sparkColor: a7.violet,
              ),
            ),
            SizedBox(
              width: w,
              child: _statCard(
                a7: a7,
                icon: 'clock',
                iconColor: a7.amber,
                label: '当前会话任务',
                value: A7CountUp(
                  to: taskCount.toDouble(),
                  style: _numStyle(a7.t1),
                ),
                unit: '个',
                delta: '${st.runningTasks} 运行 · $failedTasks 失败',
                deltaColor: failedTasks > 0
                    ? a7.amber
                    : (st.runningTasks > 0 ? a7.green : a7.t3),
                spark: taskSpark,
                sparkColor: a7.amber,
              ),
            ),
          ],
        );
      }),
    );
  }

  static TextStyle _numStyle(Color c) => TextStyle(
        fontSize: 21,
        fontWeight: FontWeight.w700,
        letterSpacing: -0.4,
        color: c,
        fontFamily: 'JetBrains Mono',
        fontFamilyFallback: const ['Menlo', 'Consolas', 'monospace'],
        height: 1,
      );

  static Widget _metricValue(Color color, String value) => Text(
        value,
        style: _numStyle(color),
      );

  static Widget _statusValue(Color color, String value) => Text(
        value,
        style: TextStyle(
          fontSize: 18,
          fontWeight: FontWeight.w700,
          color: color,
          fontFamily: 'Inter',
          height: 1,
        ),
      );

  static String _directoryDelta(AppState st, DirectoryMetrics? metrics) {
    if (metrics == null) {
      return '${st.files.length} 个当前层条目';
    }
    final partial = metrics.folderStatsComplete == false ? ' · 含不可读目录' : '';
    final base = '${metrics.recursiveFileCount} 文件 · '
        '${metrics.recursiveFolderCount} 文件夹$partial';
    if (st.directoryMetricsLoading) {
      final time = metrics.updatedAt.toLocal();
      final stamp = '${time.hour.toString().padLeft(2, '0')}:'
          '${time.minute.toString().padLeft(2, '0')}';
      return st.directoryMetricsFromCache
          ? '$base · 上次 $stamp · 校验中'
          : '$base · 更新中';
    }
    return base;
  }

  static (String, String) _sizeParts(int rawBytes) {
    final negative = rawBytes < 0;
    var bytes = rawBytes.abs().toDouble();
    const units = ['B', 'KB', 'MB', 'GB', 'TB'];
    var unit = 0;
    while (bytes >= 1024 && unit < units.length - 1) {
      bytes /= 1024;
      unit++;
    }
    final decimals = unit == 0 ? 0 : (bytes >= 100 ? 0 : (bytes >= 10 ? 1 : 2));
    final text = bytes.toStringAsFixed(decimals);
    return ('${negative ? '−' : ''}$text', units[unit]);
  }

  static String _sizeLabel(int bytes) {
    final parts = _sizeParts(bytes);
    return '${parts.$1} ${parts.$2}';
  }

  static List<double> _spark(Iterable<int> raw) {
    final values = raw.toList();
    final tail =
        values.length <= 7 ? values : values.sublist(values.length - 7);
    if (tail.length < 2) return const [];
    final maxV = tail.reduce((a, b) => a > b ? a : b);
    final minV = tail.reduce((a, b) => a < b ? a : b);
    final range = maxV == minV ? 1 : maxV - minV;
    return tail.map((v) => ((v - minV) / range * 24).toDouble()).toList();
  }

  Widget _statCard({
    required dynamic a7,
    required String icon,
    required Color iconColor,
    required String label,
    required Widget value,
    required String unit,
    required String delta,
    required Color deltaColor,
    required List<double> spark,
    required Color sparkColor,
  }) {
    return Container(
      height: 108,
      padding: const EdgeInsets.fromLTRB(12, 11, 12, 11),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(11),
        border: Border.all(color: a7.line),
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [a7.panel2, a7.panel],
        ),
      ),
      child: Stack(
        children: [
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  A7Icon(icon, size: 13, color: iconColor),
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      label,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: a7.t3,
                        fontSize: 11,
                        fontWeight: FontWeight.w500,
                        fontFamily: 'Inter',
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 7),
              Row(
                crossAxisAlignment: CrossAxisAlignment.baseline,
                textBaseline: TextBaseline.alphabetic,
                children: [
                  value,
                  if (unit.isNotEmpty) ...[
                    const SizedBox(width: 3),
                    Text(
                      unit,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: a7.t3,
                        fontFamily: 'Inter',
                      ),
                    ),
                  ],
                ],
              ),
              const SizedBox(height: 6),
              Padding(
                padding: const EdgeInsets.only(right: 54),
                child: Text(
                  delta,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w600,
                    fontFamily: 'Inter',
                    color: deltaColor,
                  ),
                ),
              ),
            ],
          ),
          Positioned(
            right: 0,
            bottom: 0,
            child: Opacity(
              opacity: 0.9,
              child: A7Sparkline(points: spark, color: sparkColor),
            ),
          ),
        ],
      ),
    );
  }
}
