import 'package:flutter/material.dart';

import '../../engine/archive_engine.dart';

enum FileSourceKind { local, mount, sync }

enum FileSpaceScope { all, local, mount, sync, recent, favorites }

class ArchiveFile {
  final String name; // 不含扩展名
  final String ext; // 不含点
  final String size; // 原始大小（人类可读）
  final String packed; // 压缩后大小
  final int ratio; // 压缩率百分比
  final String type; // 类型标签
  final String date; // 修改日期
  final String crc; // CRC32
  final String kind; // archive/image/video/sheet/code/pdf
  final String path; // 所在目录
  final Color color; // 扩展名徽标色
  final bool isNew;

  /// 真实字节数（接入后端后由后端填充，种子数据用解析值）。
  final int sizeBytes;
  final int packedBytes;

  /// 统一文件空间来源。真实路径仍由 [fullPath] 承载。
  final FileSourceKind sourceKind;
  final String sourceLabel;
  final String availability;

  /// 磁盘上的完整路径（用于后端哈希 / 归档内部读取）。
  /// 为空表示该条目来自种子数据，无对应真实文件。
  final String fullPath;

  const ArchiveFile({
    required this.name,
    required this.ext,
    required this.size,
    required this.packed,
    required this.ratio,
    required this.type,
    required this.date,
    required this.crc,
    required this.kind,
    required this.path,
    required this.color,
    this.isNew = false,
    this.sizeBytes = 0,
    this.packedBytes = 0,
    this.sourceKind = FileSourceKind.local,
    this.sourceLabel = '',
    this.availability = '',
    this.fullPath = '',
  });

  String get fullName => '$name.$ext';

  /// 扩展名徽标文字：原型 `f.ext.toUpperCase().slice(0,4)`。
  String get badge => ext.toUpperCase().length > 4
      ? ext.toUpperCase().substring(0, 4)
      : ext.toUpperCase();

  ArchiveFile copyWith({
    bool? isNew,
    FileSourceKind? sourceKind,
    String? sourceLabel,
    String? availability,
  }) =>
      ArchiveFile(
        name: name,
        ext: ext,
        size: size,
        packed: packed,
        ratio: ratio,
        type: type,
        date: date,
        crc: crc,
        kind: kind,
        path: path,
        color: color,
        isNew: isNew ?? this.isNew,
        sizeBytes: sizeBytes,
        packedBytes: packedBytes,
        sourceKind: sourceKind ?? this.sourceKind,
        sourceLabel: sourceLabel ?? this.sourceLabel,
        availability: availability ?? this.availability,
        fullPath: fullPath,
      );
}

class SavedFileSearch {
  final String name;
  final String query;
  final bool favoritesOnly;

  const SavedFileSearch({
    required this.name,
    required this.query,
    this.favoritesOnly = false,
  });

  Map<String, dynamic> toJson() => {
        'name': name,
        'query': query,
        'favoritesOnly': favoritesOnly,
      };
}

/// 把“节省百分比”格式化为用户可理解的体积变化。
///
/// 内部值仍可大于 100，例如 -1145 表示压缩后比原始大小多 1145%。
String formatVolumeChange(int savedPercent, {bool short = false}) {
  if (savedPercent > 0) {
    return short ? '节省 $savedPercent%' : '体积减少 $savedPercent%';
  }
  if (savedPercent < 0) {
    final increased = savedPercent.abs();
    return short ? '增加 $increased%' : '体积增加 $increased%';
  }
  return short ? '不变' : '体积不变';
}

/// 任务状态：对应原型 TASKS 的 `state` 字段。
enum TaskState { running, paused, done, failed, cancelled }

/// 压缩/解压任务：对应原型 `TASKS`（原型第 1263–1272 行）+ P0-3 可解释进度字段。
class ArcTask {
  final String id;
  final String name;
  final String sub;
  final Color color;
  final int total;

  TaskState state;
  double pct;
  String speed;
  String eta;
  List<double> chart;
  String curFile; // 当前处理文件
  String doneN; // 已处理数
  String why; // 原因提示

  /// 真实执行所需参数（为空表示该任务是演示数据，不做真实 I/O）。
  ///
  /// - [op]：`compress` / `extract` / `test`
  /// - [source]：输入路径（压缩时为待压缩文件，解压时为归档）
  /// - [output]：输出归档路径或输出目录
  final String? op;
  final String? source;
  final String? output;
  final String? format;
  final int level;

  /// 加密密码（解压/校验时传给后端）。
  final String? password;

  /// 压缩输入集合（可多文件/多目录）。
  final List<String> sources;

  /// 是否加密文件内容。
  final bool encryptContent;

  /// 是否加密文件名。
  final bool encryptNames;

  /// 分卷大小（MB）；为 null 表示不分卷。
  final int? volumeSize;

  /// 手动指定的压缩线程数；为 null 表示按内存预算自动推荐。
  final int? threads;

  /// 压缩 7z/ZIP 时写入 .a7-meta POSIX 元数据清单。
  final bool preservePosixMeta;

  /// 是否保留目录结构（解压时）。
  final bool keepStructure;

  /// 是否创建独立子目录（解压时）。
  final bool createSubFolder;

  /// 输出目录已存在时是否跳过（批量解压时）。
  final bool skipExisting;

  /// 批量解压后是否按文件类型分类。
  final bool batchClassify;

  /// 同名文件冲突策略（解压时）。
  final OverwritePolicy overwrite;

  /// 复合 TAR 创建时，多个输入拥有同名顶层条目的处理策略。
  final TarNameConflictPolicy tarNameConflict;

  /// 复合 TAR 解压时剥离的目录层数（0 表示不剥离）。
  final int stripComponents;

  /// 压缩输入的总字节数（用于展示压缩比）。
  final int inputBytes;

  /// 真实产物路径（任务成功后写入）。
  String? resultPath;

  /// 后端返回的结果说明（如批量解压的「完成 3/4，失败 1 个」）。
  String? resultNote;

  /// 真实产物大小（字节）。
  int? resultBytes;

  /// 压缩比（节省百分比）。
  int? resultRatio;

  ArcTask({
    required this.id,
    required this.name,
    required this.sub,
    required this.color,
    required this.state,
    required this.pct,
    required this.speed,
    required this.eta,
    required this.chart,
    required this.total,
    this.curFile = '',
    this.doneN = '',
    this.why = '读取并分析结构',
    this.op,
    this.source,
    this.output,
    this.format,
    this.level = 6,
    this.password,
    this.sources = const [],
    this.encryptContent = false,
    this.encryptNames = false,
    this.volumeSize,
    this.threads,
    this.preservePosixMeta = false,
    this.keepStructure = true,
    this.createSubFolder = true,
    this.skipExisting = false,
    this.batchClassify = false,
    this.overwrite = OverwritePolicy.ask,
    this.tarNameConflict = TarNameConflictPolicy.reject,
    this.stripComponents = 0,
    this.inputBytes = 0,
  });

  /// 是否具备真实执行所需的完整参数。
  bool get hasRealTarget => op != null && source != null && source!.isNotEmpty;

  bool get supportsPause => op != 'archiveIngest';

  String get stateLabel => switch (state) {
        TaskState.done => '已完成',
        TaskState.paused => '已暂停',
        TaskState.running => '进行中',
        TaskState.failed => '已失败',
        TaskState.cancelled => '已取消',
      };
}

/// 智能优化建议：对应原型 `SUGGESTIONS`（原型第 1273–1277 行）。
class Suggestion {
  final String icon;
  final String tone; // amber/cyan/violet/green/red
  final String title;
  final String desc;
  final String gain;
  final int gainMb;
  final int gainBytes;
  bool applied;

  /// 涉及的真实磁盘路径（为空表示纯演示建议，无对应文件）。
  ///
  /// 有路径的建议可被真正移动到回收站。
  final List<String> paths;

  /// 建议类型：duplicate（重复）/ stale（陈旧）/ temp（临时）/ demo（演示）。
  final String kind;

  Suggestion({
    required this.icon,
    required this.tone,
    required this.title,
    required this.desc,
    required this.gain,
    required this.gainMb,
    this.gainBytes = 0,
    this.applied = false,
    this.paths = const [],
    this.kind = 'demo',
  });

  /// 是否可真正执行（存在真实文件路径）。
  ///
  /// stale（陈旧大文件）仅作提示：旧≠无用，老照片/文档/归档
  /// 不能因"90 天没改"就被一键回收；只供查看清单，人工逐条决定。
  bool get isActionable => paths.isNotEmpty && kind != 'stale';
}

/// 通知条目：对应原型 `STATE.notices`。
class Notice {
  final String icon;
  final String title;
  final String sub;
  final String time;
  final String view;
  bool unread;

  Notice({
    required this.icon,
    required this.title,
    required this.sub,
    required this.time,
    required this.view,
    this.unread = true,
  });
}

/// 回收台账条目：对应原型 `STATE.reclaimLog`（P2-3 空间回收中心）。
class ReclaimRecord {
  final String title;
  final String gain;
  final int mb;
  final int bytes;

  /// 实际移动到回收站的文件数（0 表示纯演示记录）。
  final int count;

  const ReclaimRecord({
    required this.title,
    required this.gain,
    required this.mb,
    this.bytes = 0,
    this.count = 0,
  });
}

/// 任务历史条目（持久化用）。
class TaskHistoryEntry {
  /// 任务名。
  final String name;

  /// 副标题（来源/参数摘要）。
  final String sub;

  /// 完成时间。
  final String at;

  /// 是否成功。
  final bool ok;

  const TaskHistoryEntry({
    required this.name,
    required this.sub,
    required this.at,
    this.ok = true,
  });
}

/// 命令面板条目：对应原型 `COMMANDS`（原型第 1298–1322 行）。
class CommandItem {
  final String group;
  final String icon;
  final String title;
  final String sub;
  final String act;

  const CommandItem({
    required this.group,
    required this.icon,
    required this.title,
    required this.sub,
    required this.act,
  });
}

/// 本地压缩预设：携带真实压缩参数，应用后直接影响新建归档的默认值。
class Preset {
  final String name;
  final String icon;
  final Color color;
  final String desc;

  /// 归档格式（7z / zip / zstd / tar 等，纯格式名）。
  final String fmt;

  /// 压缩级别 1–9。
  final int lvl;
  final List<String> tags;

  /// 是否加密内容。
  final bool encryptContent;

  /// 是否加密文件名。
  final bool encryptNames;

  /// 分卷大小（MB）；null 表示不分卷。
  final int? volumeMb;

  const Preset({
    required this.name,
    required this.icon,
    required this.color,
    required this.desc,
    required this.fmt,
    required this.lvl,
    required this.tags,
    this.encryptContent = false,
    this.encryptNames = false,
    this.volumeMb,
  });

  /// 参数摘要文案（替代原型的假评分/假采用数）。
  String get summary {
    final parts = <String>[fmt.toUpperCase(), 'L$lvl'];
    if (encryptContent) parts.add(encryptNames ? 'AES-256+隐藏名' : 'AES-256');
    if (volumeMb != null) parts.add('分卷 ${volumeMb}MB');
    return parts.join(' · ');
  }
}

/// 工具卡片：对应原型 `TOOLGROUPS[].tools[]`。
class ToolItem {
  final String name;
  final String desc;
  final String icon;
  final int cplx; // 1=单步 2=向导 3=完整

  const ToolItem({
    required this.name,
    required this.desc,
    required this.icon,
    required this.cplx,
  });

  String get cplxLabel => const ['单步', '向导', '完整'][cplx - 1];
}

/// 工具分组：对应原型 `TOOLGROUPS`。
class ToolGroup {
  final String name;
  final Color color;
  final String icon;
  final List<ToolItem> tools;

  const ToolGroup({
    required this.name,
    required this.color,
    required this.icon,
    required this.tools,
  });
}

/// 压缩收益条目：对应原型 `BENEFITS`。
class BenefitRow {
  final String name, before, after, gain;
  const BenefitRow({
    required this.name,
    required this.before,
    required this.after,
    required this.gain,
  });
}

/// 重复文件条目：对应原型 `DUPS`。
class DupRow {
  final String name, info;
  final String archivePath;
  final List<String> entryPaths;
  const DupRow({
    required this.name,
    required this.info,
    this.archivePath = '',
    this.entryPaths = const [],
  });
}

/// Treemap 单元格：对应原型 `TREEMAP`。
class TreeCell {
  final double x, y, w, h;
  final String name, size;
  final Color color;

  const TreeCell({
    required this.x,
    required this.y,
    required this.w,
    required this.h,
    required this.name,
    required this.size,
    required this.color,
  });
}
