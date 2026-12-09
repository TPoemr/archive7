import 'dart:io';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/bench/benchmark_entry.dart';
import '../../core/state/app_state.dart';
import '../../core/theme/theme_extension.dart';
import '../../engine/compression_memory_guard.dart';
import 'archive_wizard_spec.dart';
import 'wizard_blocks.dart';
import 'wizard_field.dart';
import './wizard_spec.dart';

class A7WizardSpecs {
  const A7WizardSpecs._();

  /// 解压同名冲突策略选项（与向导主机、确认页共用同一顺序）。
  static const extractPolicyOptions = [
    '询问 · 冲突时让我选',
    '覆盖全部',
    '跳过已存在',
    '保留两者 · 解出的文件自动改名',
    '保留两者 · 磁盘旧文件自动改名',
  ];

  /// 复合 TAR 创建时，同名顶层条目的处理策略（与向导主机共用文案）。
  static const tarNameConflictOptions = [
    '拒绝 · 提示同名顶层条目',
    '自动改名 · 同名加 (2)',
  ];

  /// 判断格式是否为复合 TAR（含压缩变体）。
  static bool isTarFormat(String format) {
    final f = format.split('·').first.trim().toLowerCase();
    return f == 'tar' ||
        f == 'tgz' ||
        f == 'tbz2' ||
        f == 'txz' ||
        f == 'tzst' ||
        f.startsWith('tar.');
  }

  /// 归档格式选项（来自后端 `supportedFormats()`）。
  ///
  /// 后端不可用时回退到常见格式，保证向导仍可正常使用。
  static List<String> _formatOptions(BuildContext ctx, {bool plain = false}) {
    List<String> formats;
    try {
      formats = ctx.read<AppState>().archiveFormats;
    } catch (_) {
      formats = const [
        '7z',
        'zip',
        'tar',
        'tar.gz',
        'tar.bz2',
        'tar.xz',
        'tar.zst',
        'gzip',
        'xz',
        'zstd',
      ];
    }
    if (plain) return formats;
    // 带推荐标注的前几个常用格式
    const labeled = {
      '7z': '7z · 推荐',
      'zip': 'ZIP · 通用',
      'zstd': 'ZSTD · 单流',
      'tar': 'TAR',
      'tar.gz': 'TAR.GZ · 通用',
      'tar.bz2': 'TAR.BZ2',
      'tar.xz': 'TAR.XZ',
      'tar.zst': 'TAR.ZST · 新',
      'xz': 'XZ · 单流',
      'gzip': 'GZIP · 单流',
      'rar': 'RAR',
    };
    return formats
        .map((x) => labeled[x] ?? x.toUpperCase())
        .toList(growable: false);
  }

  /// 输出目录默认值：优先取首个已选文件所在目录，其次当前目录。
  ///
  /// 不再使用 `/Users/me/Downloads` 这类与真实环境无关的写死路径。
  static String _defaultOutDir(BuildContext ctx, WizardValues v) {
    final picked = v.paths('f');
    if (picked.isNotEmpty) return _parentOf(picked.first);
    final cur = ctx.read<AppState>().currentDir;
    return (cur.isNotEmpty && cur != '.') ? cur : '';
  }

  static String _volumeLabelFor(int? mb) => switch (mb) {
        null || <= 100 => '100 MB',
        <= 500 => '500 MB',
        <= 1024 => '1 GB',
        <= 2048 => '2 GB',
        _ => '4 GB',
      };

  /// 压缩格式 → 文件扩展名（与 `7-Zip -t<format>` 对齐）。
  static String _extensionFor(String format) {
    const map = {
      '7z': '7z',
      'zip': 'zip',
      'tar': 'tar',
      'tar.gz': 'tar.gz',
      'tar.bz2': 'tar.bz2',
      'tar.xz': 'tar.xz',
      'tar.zst': 'tar.zst',
      'tgz': 'tar.gz',
      'tbz2': 'tar.bz2',
      'txz': 'tar.xz',
      'gzip': 'gz',
      'bzip2': 'bz2',
      'xz': 'xz',
      'zstd': 'zst',
      'lzma': 'lzma',
      'iso': 'iso',
      'cab': 'cab',
      'lzh': 'lzh',
      'arj': 'arj',
      'cpio': 'cpio',
      'rpm': 'rpm',
      'deb': 'deb',
      'wim': 'wim',
      'z': 'z',
    };
    final key = format.toLowerCase().trim().split(' ').first;
    return map[key] ?? key;
  }

  /// 取路径父目录（兼容 Windows 反斜杠）。
  static String _parentOf(String path) {
    final norm = path.replaceAll('\\', '/');
    final i = norm.lastIndexOf('/');
    if (i <= 0) return '/';
    return norm.substring(0, i);
  }

  static WizardSpec? forTool(String name) {
    switch (name) {
      case '专业归档':
        return enterpriseArchiveWizard();
      case '哈希校验':
        return _hash();
      case '基准测试':
        return _benchmark();
      case '功能自检':
        return _selfCheck();
      case '密码本':
        return _vault();
      case '偏好设置':
        return _preferences();
      case '帮助与关于':
        return _help();
      case '分卷压缩':
        return _splitVolume();
      case '合并分卷':
        return _joinVolume();
      case '修复压缩包':
        return _repair();
      case '新建压缩包':
        return _createArchive();
      case '解压缩包':
        return _extract();
      case '密码恢复':
        return _recoverPassword();
      case '跨归档搜索':
        return _searchArchives();
      case '分享优化':
        return _shareOptimize();
      case '批处理命令行':
        return _batchCommand();
      case '预设市场':
        return _presetMarket();
      case '批量解压':
        return _batchExtract();
      default:
        return null;
    }
  }

  // ── 哈希校验 ───────────────────────────────────────────────
  static WizardSpec _hash() => WizardSpec(
        name: '哈希校验',
        cplx: 1,
        sub: '选择文件并计算校验值，用于完整性验证',
        steps: [
          WizardStep(
            title: '配置哈希校验',
            sub: '选择目标文件与需要计算的算法',
            next: '计算',
            body: (ctx, v, onChanged) {
              final f = A7Field(context: ctx, values: v, onChanged: onChanged);
              return Column(
                children: [
                  f.pick('f', '目标文件', hint: '选择要计算校验值的文件'),
                  const SizedBox(height: 16),
                  f.seg('algo', '哈希算法', const ['MD5', 'SHA-1', 'SHA-256'], 2,
                      wide: true),
                ],
              );
            },
          ),
          WizardStep(
            title: '校验完成',
            sub: '文件校验值已生成',
            result: true,
            body: (ctx, v, onChanged) => A7WizardBlocks.hashResult(ctx, v),
          ),
        ],
      );

  // ── 基准测试 ───────────────────────────────────────────────
  static WizardSpec _benchmark() => WizardSpec(
        name: '基准测试',
        cplx: 1,
        sub: '评估当前设备的压缩与解压性能',
        steps: [
          WizardStep(
            title: '基准测试',
            sub: '选择字典规模和算法后开始',
            next: '开始测试',
            body: (ctx, v, onChanged) {
              final f = A7Field(context: ctx, values: v, onChanged: onChanged);
              return Column(
                children: [
                  f.select(
                      'dict',
                      '字典大小',
                      const ['32 KB', '64 KB', '1 MB', '8 MB', '32 MB'],
                      '8 MB'),
                  const SizedBox(height: 16),
                  f.seg('algo', '压缩算法',
                      const ['LZMA2', 'LZMA', 'PPMd', 'Deflate'], 0,
                      wide: true),
                  const SizedBox(height: 16),
                  f.note('基准测试在内存生成随机数据，不会写入磁盘。'),
                ],
              );
            },
          ),
          WizardStep(
            title: '测试结果',
            sub: '设备性能基准（越高越好）',
            result: true,
            // Web 端没有本地文件系统，此处只是降级说明页
            unavailableWhen: (_) => !BenchmarkFactory.instance.supported,
            body: (ctx, v, onChanged) => A7WizardBlocks.benchmarkResult(ctx),
          ),
        ],
      );

  // ── 功能自检 ───────────────────────────────────────────────
  static WizardSpec _selfCheck() => WizardSpec(
        name: '功能自检',
        cplx: 1,
        sub: '检查核心模块与依赖是否完整可用',
        steps: [
          WizardStep(
            title: '功能自检',
            sub: '即将检查以下核心组件',
            next: '开始自检',
            body: (ctx, v, onChanged) {
              final f = A7Field(context: ctx, values: v, onChanged: onChanged);
              return f.summary(const [
                ('压缩内核', 'LZMA / LZMA2 / PPMd'),
                ('加密模块', 'AES-256'),
                ('归档格式', '40+ 种'),
                ('系统权限', '文件读写 / 关联'),
              ]);
            },
          ),
          WizardStep(
            title: '自检完成',
            sub: '全部组件状态正常',
            result: true,
            body: (ctx, v, onChanged) => A7WizardBlocks.selfcheckResult(ctx),
          ),
        ],
      );

  // ── 密码本 ─────────────────────────────────────────────────
  static WizardSpec _vault() => WizardSpec(
        name: '密码本',
        cplx: 2,
        sub: '加密保险库 · 记住密码并自动填充',
        steps: [
          WizardStep(
            title: '密钥环状态',
            sub: '密码由系统密钥环保管，无需额外解锁',
            next: '查看密码',
            body: (ctx, v, onChanged) => A7WizardBlocks.vaultUnlock(ctx),
          ),
          WizardStep(
            title: '密码保险库',
            sub: '以下为系统密钥环中的真实条目',
            result: true,
            body: (ctx, v, onChanged) => A7WizardBlocks.vaultList(ctx),
          ),
        ],
      );

  // ── 偏好设置 ───────────────────────────────────────────────
  //
  // 只提供**真实存在**的开关：主题（明/暗，无系统跟随）、默认压缩级别、
  // 系统集成的三个实际能力。点「保存设置」时通过 onAdvance 真正写入状态。
  static const _levelLabels = [
    '存储 · 1 级',
    '快速 · 3 级',
    '标准 · 5 级',
    '较大 · 7 级',
    '极限 · 9 级',
  ];

  static int _levelOf(String label) {
    final m = RegExp(r'(\d+)\s*级').firstMatch(label);
    return int.tryParse(m?.group(1) ?? '') ?? 5;
  }

  static String _levelLabelFor(int level) {
    // 取最接近的档位
    const levels = [1, 3, 5, 7, 9];
    var best = 0;
    for (var i = 1; i < levels.length; i++) {
      if ((levels[i] - level).abs() < (levels[best] - level).abs()) best = i;
    }
    return _levelLabels[best];
  }

  /// 线程选项上限：本机逻辑处理器数，最多列到 16 避免下拉过长。
  static int _threadOptionMax(BuildContext ctx) {
    final plan = CompressionMemoryPlan.forCurrentSystem();
    return plan.detectedProcessors.clamp(1, 16);
  }

  static List<String> _threadOptions(BuildContext ctx) {
    final st = ctx.read<AppState>();
    final requested = st.compressionMemoryLimitMb;
    final autoPlan = CompressionMemoryPlan.forCurrentSystem(
      requestedLimitMb: requested == 0 ? null : requested,
    );
    final max = _threadOptionMax(ctx);
    return [
      '自动 · 推荐 ${autoPlan.threads} 线程',
      for (var i = 1; i <= max; i++) '$i 线程',
    ];
  }

  static String _threadLabelFor(int threads, BuildContext ctx) {
    if (threads <= 0) return _threadOptions(ctx).first;
    final max = _threadOptionMax(ctx);
    return '${threads.clamp(1, max)} 线程';
  }

  static WizardSpec _preferences() => WizardSpec(
        name: '偏好设置',
        cplx: 1,
        sub: '调整压缩、界面与系统集成行为',
        steps: [
          WizardStep(
            title: '偏好设置',
            sub: '按需调整，保存后立即生效',
            next: '保存设置',
            body: (ctx, v, onChanged) {
              final f = A7Field(context: ctx, values: v, onChanged: onChanged);
              final st = ctx.read<AppState>();
              return Column(
                children: [
                  f.seg(
                    'theme',
                    '主题',
                    const ['深色', '浅色'],
                    st.isDark ? 0 : 1,
                    wide: true,
                  ),
                  const SizedBox(height: 16),
                  f.select(
                    'level',
                    '默认压缩级别',
                    _levelLabels,
                    _levelLabelFor(st.defaultLevel),
                  ),
                  const SizedBox(height: 16),
                  f.checks('sys', '系统集成（会写入桌面文件）', [
                    ('右键菜单集成', '在文件管理器右键压缩 / 解压', st.contextMenu),
                    ('文件管理器扩展', 'Nautilus 右键扩展', st.fileManagerExt),
                    ('拖放打包', '支持拖拽文件到窗口打包', st.dragPack),
                  ]),
                  const SizedBox(height: 10),
                  f.note('保存后立即生效；系统集成项会在 XDG 数据目录写入对应配置。'),
                ],
              );
            },
            onAdvance: (ctx, v) {
              final st = ctx.read<AppState>();
              // 主题
              final theme = v.segment('theme') ?? (st.isDark ? 0 : 1);
              st.setDark(theme == 0);
              // 默认压缩级别
              st.setDefaultLevel(
                  _levelOf(v.get('level') ?? _levelLabelFor(st.defaultLevel)));
              // 系统集成
              final sys = v.checks('sys');
              st.setContextMenu(sys.isNotEmpty && sys[0]);
              st.setFileManagerExt(sys.length > 1 && sys[1]);
              st.setDragPack(sys.length > 2 && sys[2]);
              st.showToast('偏好设置已保存');
            },
          ),
          WizardStep(
            title: '已保存',
            sub: '偏好设置已生效',
            result: true,
            body: (ctx, v, onChanged) {
              final st = ctx.read<AppState>();
              final applied = <String>[
                st.isDark ? '深色主题' : '浅色主题',
                '默认 ${st.defaultLevel} 级压缩',
                if (st.contextMenu) '右键菜单',
                if (st.fileManagerExt) '文件管理器扩展',
                if (st.dragPack) '拖放打包',
              ];
              return A7WizardBlocks.resultBlock(
                ctx,
                '设置已更新',
                '已保存并生效：${applied.join(' · ')}',
              );
            },
          ),
        ],
      );

  // ── 帮助与关于 ─────────────────────────────────────────────
  static WizardSpec _help() => WizardSpec(
        name: '帮助与关于',
        cplx: 1,
        sub: '版本信息与常用快捷键',
        steps: [
          WizardStep(
            title: 'ARCHIVE 7',
            sub: '现代归档工作台',
            result: true,
            body: (ctx, v, onChanged) => A7WizardBlocks.helpBody(ctx),
          ),
        ],
      );

  // ── 分卷压缩 ───────────────────────────────────────────────
  static WizardSpec _splitVolume() => WizardSpec(
        name: '分卷压缩',
        cplx: 2,
        sub: '将大文件切分为多个指定大小的分卷',
        steps: [
          WizardStep(
            title: '选择文件',
            sub: '选择需要分卷压缩的文件',
            next: '下一步',
            body: (ctx, v, onChanged) {
              final f = A7Field(context: ctx, values: v, onChanged: onChanged);
              return Column(
                children: [
                  f.pick('f', '目标文件', multi: true, allowDirectory: true),
                  const SizedBox(height: 14),
                  f.note('程序将自动识别同目录下的其余分卷。'),
                ],
              );
            },
          ),
          WizardStep(
            title: '分卷设置',
            sub: '设置分卷大小与格式',
            next: '下一步',
            body: (ctx, v, onChanged) {
              final f = A7Field(context: ctx, values: v, onChanged: onChanged);
              return Column(
                children: [
                  f.select(
                      'vol',
                      '分卷大小',
                      const ['50 MB', '100 MB', '500 MB', '1 GB', '4 GB'],
                      '500 MB'),
                  const SizedBox(height: 16),
                  f.select(
                      'fmt', '归档格式', _formatOptions(ctx, plain: true), '7z'),
                  const SizedBox(height: 16),
                  f.note('7-Zip 分卷产物不含恢复记录；如需容错请在源文件层面保留备份。'),
                ],
              );
            },
          ),
          WizardStep(
            title: '确认并执行',
            sub: '核对设置后开始分卷压缩',
            next: '开始分卷',
            confirm: true,
            body: (ctx, v, onChanged) {
              final f = A7Field(context: ctx, values: v, onChanged: onChanged);
              return Column(
                children: [
                  f.summary([
                    ('目标文件', v.get('f') ?? '未选择'),
                    ('分卷大小', v.get('vol') ?? '500 MB'),
                    ('归档格式', v.get('fmt') ?? '7z'),
                  ]),
                  const SizedBox(height: 14),
                  f.note('执行后生成多个分卷文件，需全部保留才能解压。'),
                ],
              );
            },
          ),
          WizardStep(
            title: '正在分卷',
            sub: '按真实进度生成分卷',
            progress: true,
            body: (ctx, v, onChanged) =>
                A7WizardBlocks.progressBody(ctx, taskId: v.get('__task')),
          ),
          WizardStep(
            title: '完成',
            sub: '分卷压缩已完成',
            result: true,
            body: (ctx, v, onChanged) => A7WizardBlocks.resultBlock(
              ctx,
              '分卷压缩完成',
              (v.get('__result'))?.isNotEmpty == true
                  ? v.get('__result')!
                  : '任务已结束',
            ),
          ),
        ],
      );

  // ── 合并分卷 ───────────────────────────────────────────────
  static WizardSpec _joinVolume() => WizardSpec(
        name: '合并分卷',
        cplx: 2,
        sub: '将多个分卷合并还原为完整文件',
        steps: [
          WizardStep(
            title: '选择分卷',
            sub: '选择第一个分卷文件（.001 / .part1）',
            next: '下一步',
            body: (ctx, v, onChanged) {
              final f = A7Field(context: ctx, values: v, onChanged: onChanged);
              return Column(
                children: [
                  f.pick('f', '首个分卷', hint: '选择 .001 / .part1 等首个分卷'),
                  const SizedBox(height: 14),
                  f.note('程序将自动识别同目录下的其余分卷。'),
                ],
              );
            },
          ),
          WizardStep(
            title: '输出设置',
            sub: '设置还原后的输出位置',
            next: '下一步',
            body: (ctx, v, onChanged) {
              final f = A7Field(context: ctx, values: v, onChanged: onChanged);
              return Column(
                children: [
                  // 合并的实际动作是「解压首个分卷」，输出的是目录而不是文件名
                  f.path('out', '输出目录', _defaultOutDir(ctx, v)),
                  const SizedBox(height: 16),
                  f.note('合并由 7-Zip 解压首个分卷时自动拼接同目录其余分卷完成；'
                      '输出的是还原后的文件内容（目录），不是重新打包的归档。'),
                ],
              );
            },
          ),
          WizardStep(
            title: '确认并执行',
            sub: '核对信息后开始合并',
            next: '开始合并',
            confirm: true,
            body: (ctx, v, onChanged) {
              final f = A7Field(context: ctx, values: v, onChanged: onChanged);
              return f.summary([
                ('首个分卷', v.get('f') ?? '未选择'),
                ('输出目录', v.get('out') ?? _defaultOutDir(ctx, v)),
              ]);
            },
          ),
          WizardStep(
            title: '正在合并',
            sub: '解压并拼接分卷',
            progress: true,
            body: (ctx, v, onChanged) =>
                A7WizardBlocks.progressBody(ctx, taskId: v.get('__task')),
          ),
          WizardStep(
            title: '完成',
            sub: '分卷已合并',
            result: true,
            body: (ctx, v, onChanged) => A7WizardBlocks.resultBlock(
              ctx,
              '合并完成',
              (v.get('__result'))?.isNotEmpty == true
                  ? v.get('__result')!
                  : '任务已结束',
            ),
          ),
        ],
      );

  // ── 修复压缩包 ─────────────────────────────────────────────
  static WizardSpec _repair() => WizardSpec(
        name: '修复压缩包',
        cplx: 2,
        sub: '重建损坏归档的目录结构与数据',
        steps: [
          WizardStep(
            title: '选择损坏文件',
            sub: '选择需要修复的归档',
            next: '下一步',
            body: (ctx, v, onChanged) {
              final f = A7Field(context: ctx, values: v, onChanged: onChanged);
              return Column(
                children: [
                  f.pick('f', '损坏的归档', hint: '选择需要修复的归档文件'),
                  const SizedBox(height: 14),
                  f.note('修复依赖于归档中残留的恢复记录，成功率取决于损坏程度。'),
                ],
              );
            },
          ),
          WizardStep(
            title: '修复选项',
            sub: '配置修复行为',
            next: '下一步',
            body: (ctx, v, onChanged) {
              final f = A7Field(context: ctx, values: v, onChanged: onChanged);
              return Column(
                children: [
                  f.checks('opt', '修复选项', const [
                    ('保留目录结构', '按归档内层级还原目录', true),
                  ]),
                  const SizedBox(height: 10),
                  f.note('将逐个提取仍可读取的条目；损坏块和缺失数据无法凭空恢复。'),
                  const SizedBox(height: 16),
                  f.path('out', '输出目录', './recovered'),
                ],
              );
            },
          ),
          WizardStep(
            title: '确认并执行',
            sub: '核对后开始提取可恢复数据',
            next: '开始修复',
            confirm: true,
            body: (ctx, v, onChanged) {
              final f = A7Field(context: ctx, values: v, onChanged: onChanged);
              return f.note(
                '将尽力解压可读条目到「${v.get('out') ?? './recovered'}」。'
                '归档不含恢复记录时，无法重建损坏数据，仅提取可读部分。',
              );
            },
          ),
          WizardStep(
            title: '正在修复',
            sub: '正在扫描归档结构并提取数据',
            progress: true,
            body: (ctx, v, onChanged) =>
                A7WizardBlocks.progressBody(ctx, taskId: v.get('__task')),
          ),
          WizardStep(
            title: '修复完成',
            sub: '数据恢复结果',
            result: true,
            body: (ctx, v, onChanged) => A7WizardBlocks.resultBlock(
              ctx,
              '提取完成',
              (v.get('__result'))?.isNotEmpty == true
                  ? v.get('__result')!
                  : '任务已结束',
            ),
          ),
        ],
      );

  // ── 新建压缩包（完整流程） ─────────────────────────────────
  static WizardSpec _createArchive() => WizardSpec(
        name: '新建压缩包',
        cplx: 3,
        sub: '选择文件、配置格式与加密，创建归档',
        steps: [
          WizardStep(
            title: '选择要压缩的文件',
            sub: '添加需要打包的文件或文件夹',
            next: '下一步',
            body: (ctx, v, onChanged) {
              final f = A7Field(context: ctx, values: v, onChanged: onChanged);
              return Column(
                children: [
                  f.pick('f', '目标文件', multi: true, allowDirectory: true),
                  const SizedBox(height: 16),
                  A7WizardBlocks.smartName(ctx, v, (n) {
                    v.setValue('arcname', n);
                    onChanged();
                  }),
                  const SizedBox(height: 14),
                  f.note('可继续添加多个文件，打包进同一归档。名称可按内容智能生成。'),
                ],
              );
            },
          ),
          WizardStep(
            title: '格式与级别',
            sub: '选择归档格式与压缩强度（实时预估）',
            next: '下一步',
            body: (ctx, v, onChanged) {
              final f = A7Field(context: ctx, values: v, onChanged: onChanged);
              final st = ctx.read<AppState>();
              final intent = v.get('intent') ?? 'archive';
              final lvl =
                  (v.range('lvl') ?? st.defaultLevel.toDouble()).round();
              final fmt = v.get('fmt') ??
                  _formatOptions(ctx).firstWhere(
                    (o) => o.split(' ·').first.trim() == st.defaultFormat,
                    orElse: () => '7z · 推荐',
                  );
              return Column(
                children: [
                  A7WizardBlocks.intent(ctx, intent, (val) {
                    v.setValue('intent', val);
                    // 联动参数：分享 → zstd/L3，归档 → LZMA2/L6，极限 → LZMA2/L9
                    switch (val) {
                      case 'share':
                        v.setValue('fmt', 'zstd · 新');
                        v.setRange('lvl', 3);
                      case 'max':
                        v.setValue('fmt', '7z · 推荐');
                        v.setRange('lvl', 9);
                      default:
                        v.setValue('fmt', '7z · 推荐');
                        v.setRange('lvl', 6);
                    }
                    onChanged();
                  }),
                  const SizedBox(height: 16),
                  f.select(
                    'fmt',
                    '归档格式',
                    _formatOptions(ctx),
                    _formatOptions(ctx).firstWhere(
                      (o) => o.split(' ·').first.trim() == st.defaultFormat,
                      orElse: () => '7z · 推荐',
                    ),
                  ),
                  const SizedBox(height: 16),
                  f.range('lvl', '压缩级别', 1, 9, st.defaultLevel, ' 级'),
                  const SizedBox(height: 16),
                  f.select(
                    'thr',
                    '压缩线程数',
                    _threadOptions(ctx),
                    _threadLabelFor(st.compressionThreads, ctx),
                    onSelected: (label) => st.setCompressionThreads(
                      label.startsWith('自动')
                          ? 0
                          : int.tryParse(label.split(' ').first) ?? 0,
                    ),
                  ),
                  const SizedBox(height: 8),
                  f.note(
                    '自动模式按内存预算推荐线程；手动减少线程可在压缩时保留更多 CPU 给其他工作，'
                    '内存保护会按每线程预算自动收缩字典，不会超限。',
                  ),
                  const SizedBox(height: 14),
                  A7WizardBlocks.estimator(
                    ctx,
                    v,
                    level: lvl,
                    fmt: fmt.split(' ·').first,
                  ),
                ],
              );
            },
          ),
          WizardStep(
            title: '高级选项',
            sub: '设置密码、分卷等高级参数',
            next: '下一步',
            body: (ctx, v, onChanged) {
              final f = A7Field(context: ctx, values: v, onChanged: onChanged);
              final st = ctx.read<AppState>();
              final volumeOn = v.checkOr('adv', 2, st.defaultVolumeMb != null);
              final encryptOn = v.checkOr('adv', 0, st.defaultEncrypt) ||
                  v.checkOr('adv', 1, st.defaultEncryptNames);
              return Column(
                children: [
                  f.checks('adv', '高级功能', [
                    ('加密文件内容', '使用 AES-256 强加密', st.defaultEncrypt),
                    ('加密文件名', '隐藏归档内的文件列表（需密码）', st.defaultEncryptNames),
                    ('分卷压缩', '拆分为多个小文件', st.defaultVolumeMb != null),
                    if (Platform.isLinux || Platform.isMacOS)
                      (
                        '保留 POSIX 元数据',
                        'ACL/xattr/硬链接/符号链接写入 .a7-meta 清单（7z/ZIP）',
                        st.defaultPosixMeta
                      ),
                  ]),
                  if (volumeOn) ...[
                    const SizedBox(height: 16),
                    f.select(
                      'vol',
                      '分卷大小',
                      const ['100 MB', '500 MB', '1 GB', '2 GB', '4 GB'],
                      _volumeLabelFor(st.defaultVolumeMb),
                    ),
                  ],
                  if (isTarFormat(v.get('fmt') ?? '7z')) ...[
                    const SizedBox(height: 16),
                    f.select(
                      'tarname',
                      '同名顶层条目',
                      tarNameConflictOptions,
                      tarNameConflictOptions.first,
                    ),
                  ],
                  const SizedBox(height: 16),
                  f.text('pw', '归档密码', '输入密码（留空则不加密）'),
                  if (encryptOn && (v.get('pw') ?? '').isEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 10),
                      child: f.note(
                        '已勾选加密但密码为空，执行时将忽略加密（7-Zip 需要密码才能加密）。',
                        tone: ctx.a7.amber,
                        icon: 'alert',
                      ),
                    ),
                  const SizedBox(height: 12),
                  f.checks('savepw', '保存到密码本', const [
                    ('存入系统密钥环', '解压时自动尝试匹配', false),
                  ]),
                ],
              );
            },
          ),
          WizardStep(
            title: '确认信息',
            sub: '核对以下配置后开始压缩',
            next: '开始压缩',
            confirm: true,
            body: (ctx, v, onChanged) {
              final f = A7Field(context: ctx, values: v, onChanged: onChanged);
              final st = ctx.read<AppState>();
              final sources = v.paths('f');
              final fallbackName = sources.isNotEmpty
                  ? A7WizardBlocks.suggestArchiveName(v)
                  : '';
              final name = (v.get('arcname') ?? '').trim().isNotEmpty
                  ? (v.get('arcname') ?? '').trim()
                  : (fallbackName.isNotEmpty ? fallbackName : '未命名');
              final fmtRaw = (v.get('fmt') ?? '7z').split('·').first.trim();
              final fmt = fmtRaw.toLowerCase();
              final ext = _extensionFor(fmt);

              final encryptContent = v.checkOr('adv', 0, false);
              final encryptNames = v.checkOr('adv', 1, false);
              final volumeOn = v.checkOr('adv', 2, false);
              final pw = (v.get('pw') ?? '').trim();

              final encryptText = (encryptContent || encryptNames) &&
                      pw.isNotEmpty
                  ? (encryptNames ? 'AES-256（含文件名）' : 'AES-256')
                  : '未启用${(encryptContent || encryptNames) ? '（缺少密码）' : ''}';

              return Column(
                children: [
                  f.summary([
                    ('归档名称', '$name.$ext'),
                    (
                      '源文件',
                      sources.isEmpty
                          ? '未选择'
                          : (sources.length > 1
                              ? '${sources.first.split('/').last} 等 ${sources.length} 项'
                              : sources.first.split('/').last)
                    ),
                    (
                      '输出位置',
                      v.get('out') ??
                          (sources.isNotEmpty
                              ? _parentOf(sources.first)
                              : '源文件同级目录')
                    ),
                    ('归档格式', v.get('fmt') ?? '7z · 推荐'),
                    if (isTarFormat(fmtRaw))
                      (
                        '同名顶层条目',
                        tarNameConflictOptions
                                    .indexOf(v.get('tarname') ?? '') ==
                                1
                            ? '自动改名（同名加 (2)）'
                            : '拒绝',
                      ),
                    ('压缩级别', '${(v.range('lvl') ?? 6).round()} 级'),
                    (
                      '线程数',
                      st.compressionThreads == 0
                          ? '自动 · 推荐 '
                              '${CompressionMemoryPlan.forCurrentSystem(requestedLimitMb: st.compressionMemoryLimitMb == 0 ? null : st.compressionMemoryLimitMb).threads} 线程'
                          : '${st.compressionThreads} 线程（手动）'
                    ),
                    ('加密', encryptText),
                    ('分卷', volumeOn ? (v.get('vol') ?? '100 MB') : '未启用'),
                    if (Platform.isLinux || Platform.isMacOS)
                      (
                        'POSIX 元数据',
                        v.checkOr('adv', 3, st.defaultPosixMeta)
                            ? '保留（.a7-meta 清单）'
                            : '不保留'
                      )
                    else
                      ('POSIX 元数据', '当前平台不支持，已跳过'),
                  ]),
                  const SizedBox(height: 12),
                  f.note('点击「开始压缩」后将在本机执行真实压缩，可在任务中心查看进度与产物。'),
                ],
              );
            },
          ),
          WizardStep(
            title: '正在压缩',
            sub: '请稍候，正在处理文件',
            next: '下一步',
            progress: true,
            body: (ctx, v, onChanged) =>
                A7WizardBlocks.progressBody(ctx, taskId: v.get('__task')),
          ),
          WizardStep(
            title: '压缩完成',
            sub: '归档已成功创建',
            result: true,
            body: (ctx, v, onChanged) => A7WizardBlocks.resultBlock(
              ctx,
              '压缩完成',
              v.get('__result') ?? '归档已成功创建',
            ),
          ),
        ],
      );

  // ── 解压缩包 ───────────────────────────────────────────────
  static WizardSpec _extract() => WizardSpec(
        name: '解压缩包',
        cplx: 3,
        sub: '安全解压归档到指定位置',
        steps: [
          WizardStep(
            title: '选择压缩包',
            sub: '选择要解压的归档文件',
            next: '下一步',
            body: (ctx, v, onChanged) {
              final f = A7Field(context: ctx, values: v, onChanged: onChanged);
              return Column(
                children: [
                  f.pick('f', '归档文件', extensions: A7Field.archiveExtensions),
                  const SizedBox(height: 16),
                  A7WizardBlocks.secScan(ctx, v),
                ],
              );
            },
          ),
          WizardStep(
            title: '目标路径',
            sub: '设置解压输出位置',
            next: '下一步',
            body: (ctx, v, onChanged) {
              final f = A7Field(context: ctx, values: v, onChanged: onChanged);
              return Column(
                children: [
                  f.path('out', '输出目录', _defaultOutDir(ctx, v)),
                  const SizedBox(height: 16),
                  f.checks('opt', '路径选项', const [
                    ('保留目录结构', '按归档内文件夹层级解压', true),
                    ('创建独立文件夹', '为归档创建同名文件夹', true),
                  ]),
                  const SizedBox(height: 12),
                  A7WizardBlocks.extractTargetAdvice(ctx, v, onChanged),
                ],
              );
            },
          ),
          WizardStep(
            title: '覆盖与密码',
            sub: '设置冲突处理与密码',
            next: '下一步',
            body: (ctx, v, onChanged) {
              final f = A7Field(context: ctx, values: v, onChanged: onChanged);
              return Column(
                children: [
                  f.select(
                    'ow',
                    '同名文件处理',
                    extractPolicyOptions,
                    extractPolicyOptions.first,
                  ),
                  const SizedBox(height: 12),
                  f.text(
                    'strip',
                    '剥离目录层数',
                    '仅 TAR 有效：去掉归档内前 N 层目录（0 不剥离）',
                  ),
                  const SizedBox(height: 12),
                  A7WizardBlocks.extractCryptoAssist(ctx, v, onChanged),
                  const SizedBox(height: 10),
                  f.text('pw', '解压密码', '如已加密请输入密码'),
                  const SizedBox(height: 12),
                  f.vaultLookup('pw', v.get('f')),
                ],
              );
            },
          ),
          WizardStep(
            title: '确认信息',
            sub: '核对配置后开始解压',
            next: '开始解压',
            confirm: true,
            body: (ctx, v, onChanged) {
              final f = A7Field(context: ctx, values: v, onChanged: onChanged);
              return f.summary([
                ('归档文件', v.get('f') ?? '未选择'),
                ('输出目录', v.get('out') ?? _defaultOutDir(ctx, v)),
                (
                  '同名文件',
                  switch (extractPolicyOptions.indexOf(v.get('ow') ?? '')) {
                    1 => '全部覆盖',
                    2 => '跳过已存在',
                    3 => '保留两者 · 解出文件改名',
                    4 => '保留两者 · 磁盘旧文件改名',
                    _ => '冲突时询问',
                  }
                ),
                ('目录结构', v.checkOr('opt', 0, true) ? '保留' : '平铺'),
                ('独立文件夹', v.checkOr('opt', 1, true) ? '创建' : '不创建'),
                if ((int.tryParse((v.get('strip') ?? '').trim()) ?? 0) > 0)
                  (
                    '剥离目录层数',
                    '${int.tryParse((v.get('strip') ?? '').trim()) ?? 0} 层（仅 TAR）'
                  ),
              ]);
            },
          ),
          WizardStep(
            title: '正在解压',
            sub: '正在提取文件',
            next: '下一步',
            progress: true,
            body: (ctx, v, onChanged) =>
                A7WizardBlocks.progressBody(ctx, taskId: v.get('__task')),
          ),
          WizardStep(
            title: '解压完成',
            sub: '文件已全部提取',
            result: true,
            body: (ctx, v, onChanged) => A7WizardBlocks.resultBlock(
              ctx,
              '解压完成',
              v.get('__result') ?? '文件已全部提取',
            ),
          ),
        ],
      );

  // ── 密码恢复 ───────────────────────────────────────────────
  static WizardSpec _recoverPassword() => WizardSpec(
        name: '密码恢复',
        cplx: 3,
        sub: '通过字典或暴力方式找回归档密码',
        steps: [
          WizardStep(
            title: '选择加密归档',
            sub: '选择需要恢复密码的归档',
            next: '下一步',
            body: (ctx, v, onChanged) {
              final f = A7Field(context: ctx, values: v, onChanged: onChanged);
              return Column(
                children: [
                  f.pick('f', '加密归档', hint: '选择需要恢复密码的归档'),
                  const SizedBox(height: 14),
                  f.note('恢复时间取决于密码复杂度与所选方式。'),
                ],
              );
            },
          ),
          WizardStep(
            title: '恢复方式',
            sub: '选择恢复策略',
            next: '下一步',
            body: (ctx, v, onChanged) {
              final f = A7Field(context: ctx, values: v, onChanged: onChanged);
              return Column(
                children: [
                  f.seg('mode', '恢复方式', const ['字典攻击', '暴力破解', '掩码攻击'], 0,
                      wide: true),
                  const SizedBox(height: 16),
                  f.note('字典攻击最快，暴力破解最全面但耗时极长。'),
                ],
              );
            },
          ),
          WizardStep(
            title: '参数配置',
            sub: '根据恢复方式配置参数',
            next: '下一步',
            body: (ctx, v, onChanged) {
              final f = A7Field(context: ctx, values: v, onChanged: onChanged);
              return Column(
                children: [
                  f.path('dict', '字典文件', '/dictionaries/rockyou.txt'),
                  const SizedBox(height: 16),
                  Row(
                    children: [
                      Expanded(child: f.text('min', '密码最小长度', '4')),
                      const SizedBox(width: 11),
                      Expanded(child: f.text('max', '密码最大长度', '12')),
                    ],
                  ),
                  const SizedBox(height: 16),
                  f.checks('opt', '字符集', const [
                    ('小写字母', 'a-z', true),
                    ('大写字母', 'A-Z', true),
                    ('数字', '0-9', true),
                    ('特殊符号', '!@#\$%', false),
                  ]),
                  const SizedBox(height: 16),
                  f.text('mask', '掩码', '例如 ?l?l?d?d'),
                  const SizedBox(height: 16),
                  f.text('maxattempts', '最大尝试次数', '0 表示不限制'),
                ],
              );
            },
          ),
          WizardStep(
            title: '执行密码恢复',
            sub: '尝试候选密码并显示真实进度',
            result: true,
            body: (ctx, v, onChanged) =>
                A7WizardBlocks.passwordRecovery(ctx, v),
          ),
        ],
      );

  // ── 跨归档搜索 ─────────────────────────────────────────────
  static WizardSpec _searchArchives() => WizardSpec(
        name: '跨归档搜索',
        cplx: 3,
        sub: '在多个归档中检索目标文件',
        steps: [
          WizardStep(
            title: '搜索范围',
            sub: '选择要检索的归档或目录',
            next: '下一步',
            body: (ctx, v, onChanged) {
              final f = A7Field(context: ctx, values: v, onChanged: onChanged);
              return Column(
                children: [
                  f.pick('f', '归档文件（可多选）',
                      multi: true, extensions: A7Field.archiveExtensions),
                  const SizedBox(height: 16),
                  f.note('搜索范围 = 上一步选中的归档；未选择时使用当前目录中的归档。'),
                ],
              );
            },
          ),
          WizardStep(
            title: '搜索条件',
            sub: '按文件名、正文和元数据检索',
            next: '下一步',
            body: (ctx, v, onChanged) {
              final f = A7Field(context: ctx, values: v, onChanged: onChanged);
              return Column(
                children: [
                  f.text('kw', '关键词', '输入文件名或正文关键词'),
                  const SizedBox(height: 16),
                  f.select('type', '文件类型',
                      const ['所有类型', '图像', '文档', '视频', '源代码'], '所有类型'),
                  const SizedBox(height: 16),
                  f.checks('fulltext', '检索范围', const [
                    ('检索正文与媒体元数据', 'PDF / Office / 文本 / ffprobe', true),
                  ]),
                  const SizedBox(height: 16),
                  f.secret('password', '加密归档密码（可选）', '仅用于本次检索'),
                  const SizedBox(height: 16),
                  f.note('首次搜索会建立本地全文索引；归档变化后自动重建。'
                      '加密归档只在本次搜索中使用解析结果，不写明文索引。'),
                  const SizedBox(height: 16),
                  f.range('size', '最小文件大小', 0, 100, 0, ' MB'),
                ],
              );
            },
          ),
          WizardStep(
            title: '搜索结果',
            sub: '真实读取归档内容，可点结果查看条目',
            result: true,
            body: (ctx, v, onChanged) => A7WizardBlocks.searchResult(ctx, v),
          ),
        ],
      );

  // ── 分享优化 ───────────────────────────────────────────────
  static WizardSpec _shareOptimize() => WizardSpec(
        name: '分享优化',
        cplx: 2,
        sub: '生成平台友好的分卷与加密分享链接',
        steps: [
          WizardStep(
            title: '分享目标',
            sub: '选择文件与分享平台，自动匹配平台限制',
            next: '下一步',
            body: (ctx, v, onChanged) {
              final f = A7Field(context: ctx, values: v, onChanged: onChanged);
              return Column(
                children: [
                  f.pick('f', '要分享的文件或文件夹', allowDirectory: true),
                  const SizedBox(height: 16),
                  A7WizardBlocks.sharePlatform(ctx, v.get('sp') ?? 'wechat',
                      (val) {
                    v.setValue('sp', val);
                    v.setValue(
                        'vol',
                        switch (val) {
                          'email' => '25 MB',
                          'cloud' => '2 GB',
                          _ => '100 MB',
                        });
                    onChanged();
                  }),
                ],
              );
            },
          ),
          WizardStep(
            title: '上传到自建服务器',
            sub: '归档上传到你自己的服务器，链接由服务端真实生成',
            result: true,
            body: (ctx, v, onChanged) => A7WizardBlocks.remoteShareResult(
              ctx,
              v.get('f') ?? v.path('f'),
            ),
          ),
        ],
      );

  // ── 批处理命令行 ───────────────────────────────────────────
  static WizardSpec _batchCommand() => WizardSpec(
        name: '批处理命令行',
        cplx: 2,
        sub: '可视化生成 7z CLI 命令与批处理脚本',
        steps: [
          WizardStep(
            title: '操作与文件',
            sub: '选择要执行的操作与目标',
            next: '下一步',
            body: (ctx, v, onChanged) {
              final f = A7Field(context: ctx, values: v, onChanged: onChanged);
              return Column(
                children: [
                  f.seg('op', '操作', const ['压缩 a', '解压 x', '列出 l', '测试 t'], 0,
                      wide: true),
                  const SizedBox(height: 16),
                  f.path(
                      'src',
                      '输入路径 / 通配符',
                      _defaultOutDir(ctx, v).isEmpty
                          ? '输入路径或通配符'
                          : '${_defaultOutDir(ctx, v)}/*'),
                  const SizedBox(height: 16),
                  f.text('out', '输出归档', 'archive.7z'),
                ],
              );
            },
          ),
          WizardStep(
            title: '命令参数',
            sub: '配置算法、级别与开关，实时生成命令',
            next: '生成命令',
            body: (ctx, v, onChanged) {
              final f = A7Field(context: ctx, values: v, onChanged: onChanged);
              return Column(
                children: [
                  f.select('fmt', '格式', _formatOptions(ctx, plain: true), '7z'),
                  const SizedBox(height: 16),
                  f.range('lvl', '压缩级别', 1, 9, 5, ' 级'),
                  const SizedBox(height: 16),
                  f.checks('flg', '常用开关', const [
                    ('递归子目录', '-r', true),
                    ('显示进度', '-bsp1', false),
                    ('覆盖不询问', '-y', true),
                  ]),
                ],
              );
            },
          ),
          WizardStep(
            title: '命令已生成',
            sub: '可直接复制或保存为批处理脚本',
            result: true,
            body: (ctx, v, onChanged) =>
                A7WizardBlocks.cmdResult(ctx, _buildCmd(ctx, v)),
          ),
        ],
      );

  /// 生成 7z CLI 命令。
  ///
  /// 优先调用后端 `buildCommand()`（保证与实际执行路径一致）；
  /// 后端不可用时回退到本地拼装。
  static String _buildCmd(BuildContext ctx, WizardValues v) {
    final op = switch (v.segment('op') ?? 0) {
      1 => 'x',
      2 => 'l',
      3 => 't',
      _ => 'a',
    };
    final src = (v.get('src') ?? '').trim();
    final out = (v.get('out') ?? '').trim().isEmpty
        ? 'archive.7z'
        : (v.get('out') ?? '').trim();
    final fmt = (v.get('fmt') ?? '7z').split(' ·').first.toLowerCase();
    final lvl = (v.range('lvl') ?? 5).round();

    // 输入为空时不生成命令：`7zz a out.7z ""` 是无效命令，会误导用户
    if (src.isEmpty) return '';

    // 开关默认值与规格声明保持一致（之前读的是「用户是否点过」，
    // 没点过就全为 false，与界面上显示的勾选状态不一致）
    final recursive = v.checkOr('flg', 0, true);
    final showProgress = v.checkOr('flg', 1, false);
    final overwrite = v.checkOr('flg', 2, true);

    try {
      return ctx.read<AppState>().buildCommand(
            operation: op,
            source: src,
            output: out,
            format: fmt,
            level: lvl,
            recursive: recursive,
            showProgress: showProgress,
            overwrite: overwrite,
          );
    } catch (_) {
      // 后端不可用时的本地兜底
      final parts = <String>[];
      if (recursive) parts.add('-r');
      if (showProgress) parts.add('-bsp1');
      if (overwrite) parts.add('-y');
      if (fmt == '7z') parts.add('-mx=$lvl');
      parts.add('-t$fmt');
      return '7zz $op ${parts.join(' ')} "$out" "$src"';
    }
  }

  // ── 预设市场 ───────────────────────────────────────────────
  static WizardSpec _presetMarket() => WizardSpec(
        name: '预设市场',
        cplx: 1,
        sub: '内置压缩预设，一键写入新建归档的默认参数',
        steps: [
          WizardStep(
            title: '压缩预设',
            sub: '应用后，新建压缩包将使用该预设的格式与级别',
            result: true,
            body: (ctx, v, onChanged) =>
                A7WizardBlocks.presetMarket(ctx, () => onChanged()),
          ),
        ],
      );

  // ── 批量解压 ───────────────────────────────────────────────
  static WizardSpec _batchExtract() => WizardSpec(
        name: '批量解压',
        cplx: 3,
        sub: '一次处理多个归档并自动分类输出',
        steps: [
          WizardStep(
            title: '选择多个归档',
            sub: '添加需要批量解压的归档',
            next: '下一步',
            body: (ctx, v, onChanged) {
              final f = A7Field(context: ctx, values: v, onChanged: onChanged);
              return Column(
                children: [
                  f.pick('f', '归档文件（可多选）',
                      multi: true, extensions: A7Field.archiveExtensions),
                  const SizedBox(height: 14),
                  f.note('将按归档名称自动创建独立文件夹。'),
                ],
              );
            },
          ),
          WizardStep(
            title: '输出规则',
            sub: '设置批量解压的输出与分类方式',
            next: '下一步',
            body: (ctx, v, onChanged) {
              final f = A7Field(context: ctx, values: v, onChanged: onChanged);
              return Column(
                children: [
                  f.path('out', '根目录', _defaultOutDir(ctx, v)),
                  const SizedBox(height: 16),
                  f.checks('opt', '规则', const [
                    ('按归档名建文件夹', '每个归档独立目录', true),
                    ('跳过已存在', '输出目录已存在时不再重复解压', true),
                    ('按内容类型分类', '图片 / 视频 / 音频 / 文档 / 代码 / 归档', true),
                  ]),
                ],
              );
            },
          ),
          WizardStep(
            title: '确认并执行',
            sub: '核对后开始批量处理',
            next: '开始解压',
            confirm: true,
            body: (ctx, v, onChanged) {
              final f = A7Field(context: ctx, values: v, onChanged: onChanged);
              final count = v.paths('f').length;
              return Column(
                children: [
                  f.summary([
                    ('归档数量', count > 0 ? '$count 个' : '未选择'),
                    ('输出根目录', v.get('out') ?? '未设置'),
                    (
                      '输出结构',
                      v.checkOr('opt', 2, true)
                          ? '按内容类型分类，并保留各归档来源目录'
                          : '按归档名输出'
                    ),
                  ]),
                  const SizedBox(height: 12),
                  f.note('分类模式会把文件移动到图片、视频、音频、文档、代码、'
                      '归档和其他目录，并保留归档内相对路径；'
                      '单个归档失败不会中断其余归档。'),
                ],
              );
            },
          ),
          WizardStep(
            title: '正在解压',
            sub: '按真实进度解压归档',
            progress: true,
            body: (ctx, v, onChanged) =>
                A7WizardBlocks.progressBody(ctx, taskId: v.get('__task')),
          ),
          WizardStep(
            title: '完成',
            sub: '批量解压已完成',
            result: true,
            body: (ctx, v, onChanged) => A7WizardBlocks.resultBlock(
              ctx,
              '解压完成',
              (v.get('__result'))?.isNotEmpty == true
                  ? v.get('__result')!
                  : '任务已结束',
            ),
          ),
        ],
      );
}
