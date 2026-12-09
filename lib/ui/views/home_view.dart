import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/state/app_state.dart';
import '../../core/state/models.dart';
import '../../core/theme/theme_extension.dart';
import '../icons/a7_icons.dart';
import '../widgets/controls.dart';
import '../widgets/file_table.dart';
import '../../core/theme/tokens.dart';
import '../../core/router.dart';
import '../widgets/stat_strip.dart';

class A7HomeView extends StatelessWidget {
  const A7HomeView({super.key});

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    final st = context.watch<AppState>();
    final narrow = MediaQuery.of(context).size.width < 760;

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 18, 16, 24),
      children: [
        // 问候语
        Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    _greeting(),
                    style: TextStyle(
                      fontSize: 20,
                      fontWeight: FontWeight.w700,
                      letterSpacing: -0.4,
                      color: a7.t1,
                      fontFamily: 'Inter',
                    ),
                  ),
                  const SizedBox(height: 5),
                  Text(
                    '你的归档工作台已就绪，今天想处理什么？',
                    style: TextStyle(
                        fontSize: 12.5, color: a7.t2, fontFamily: 'Inter'),
                  ),
                ],
              ),
            ),
            if (!narrow)
              Text(
                _today(),
                style:
                    TextStyle(fontSize: 12, color: a7.t3, fontFamily: 'Inter'),
              ),
          ],
        ),
        const SizedBox(height: 18),

        // 三大快捷操作
        LayoutBuilder(builder: (context, c) {
          final cols = c.maxWidth < 640 ? 1 : 3;
          const gap = 12.0;
          final w = (c.maxWidth - gap * (cols - 1)) / cols;
          return Wrap(
            spacing: gap,
            runSpacing: gap,
            children: [
              SizedBox(
                width: w,
                child: _bigOp(context, 'a', A7Icons.archive, '新建压缩包',
                    '选择文件，配置格式与加密，一键打包', () => st.openWizard('新建压缩包')),
              ),
              SizedBox(
                width: w,
                child: _bigOp(context, 'b', A7Icons.upload, '解压缩包',
                    '智能识别格式，安全解压到指定位置', () => st.openWizard('解压缩包')),
              ),
              SizedBox(
                width: w,
                child: _bigOp(context, 'c', A7Icons.layers, '批量解压',
                    '一次处理多个归档，自动分类输出', () => st.openWizard('批量解压')),
              ),
            ],
          );
        }),
        const SizedBox(height: 6),

        const A7StatStrip(),

        // 智能建议卡（取第一条）
        if (st.suggestions.isNotEmpty) ...[
          const SizedBox(height: 6),
          _suggestCard(context, 0),
        ],

        const SizedBox(height: 18),

        // 最近文件
        A7SectionHeader(
          title: '最近文件',
          icon: A7Icons.clock,
          action: GestureDetector(
            onTap: () => st.navigate(ViewKey.browse),
            child: Text(
              '查看全部 →',
              style: TextStyle(
                  fontSize: A7Type.caption,
                  color: a7.brand,
                  fontFamily: 'Inter'),
            ),
          ),
        ),
        const SizedBox(height: 9),
        A7Panel(
          padding: EdgeInsets.zero,
          child: Column(
            children: [
              // 真实打开历史（recentFiles），而不是当前目录的前 5 条
              if (st.recentFileEntries.isEmpty)
                Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 13, vertical: 16),
                  child: Row(
                    children: [
                      A7Icon(A7Icons.clock, size: 14, color: a7.t4),
                      const SizedBox(width: 9),
                      Expanded(
                        child: Text(
                          '还没有打开记录 · 在浏览页双击文件后会出现在这里',
                          style: TextStyle(
                              fontSize: A7Type.caption,
                              color: a7.t3,
                              fontFamily: 'Inter'),
                        ),
                      ),
                    ],
                  ),
                )
              else
                for (var i = 0; i < st.recentFileEntries.length; i++)
                  _recentRow(context, st.recentFileEntries[i], i),
            ],
          ),
        ),

        const SizedBox(height: 20),

        // 快捷工具
        const A7SectionHeader(title: '快捷工具', icon: A7Icons.zap),
        const SizedBox(height: 10),
        LayoutBuilder(builder: (context, c) {
          final cols = c.maxWidth < 560 ? 3 : 6;
          const gap = 9.0;
          final w = (c.maxWidth - gap * (cols - 1)) / cols;
          const tools = [
            ['hash', '哈希校验'],
            ['gauge', '基准测试'],
            ['key', '密码本'],
            ['layers', '分卷压缩'],
            ['searcharc', '跨归档搜索'],
            ['wrench', '修复压缩包'],
          ];
          return Wrap(
            spacing: gap,
            runSpacing: gap,
            children: [
              for (final t in tools)
                SizedBox(
                  width: w,
                  child: _quickTool(context, t[0], t[1]),
                ),
            ],
          );
        }),
      ],
    );
  }

  Widget _bigOp(
    BuildContext context,
    String variant,
    String icon,
    String title,
    String desc,
    VoidCallback onTap,
  ) {
    final a7 = context.a7;
    final (c1, c2) = switch (variant) {
      'a' => (a7.brand, a7.brand2),
      'b' => (a7.cyan, a7.brand),
      _ => (a7.violet, a7.cyan),
    };

    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: A7Radius.lB,
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            borderRadius: A7Radius.lB,
            border: Border.all(color: a7.line),
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [
                Color.alphaBlend(c1.withValues(alpha: 0.14), a7.panel),
                a7.panel,
              ],
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: 38,
                height: 38,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(10),
                  gradient: LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [c1, c2],
                  ),
                ),
                child: A7Icon(icon, size: 19, color: Colors.white),
              ),
              const SizedBox(height: 12),
              Text(
                title,
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w700,
                  color: a7.t1,
                  fontFamily: 'Inter',
                ),
              ),
              const SizedBox(height: 5),
              Text(
                desc,
                style: TextStyle(
                  fontSize: A7Type.caption,
                  height: 1.5,
                  color: a7.t3,
                  fontFamily: 'Inter',
                ),
              ),
              const SizedBox(height: 8),
              Align(
                alignment: Alignment.centerRight,
                child: A7Icon(A7Icons.right, size: 15, color: a7.t4),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _suggestCard(BuildContext context, int i) {
    final a7 = context.a7;
    final st = context.watch<AppState>();
    final s = st.suggestions[i];
    final tone = _toneColor(a7, s.tone);

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        borderRadius: A7Radius.lB,
        border: Border.all(
            color: s.applied ? a7.green.withValues(alpha: 0.3) : a7.line),
        color: s.applied ? a7.greenSoft : a7.panel,
      ),
      child: Row(
        children: [
          A7Icon(s.icon, size: 18, color: tone),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        '空间优化建议',
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                          color: a7.t1,
                          fontFamily: 'Inter',
                        ),
                      ),
                    ),
                    const SizedBox(width: 7),
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 6, vertical: 2),
                      decoration: BoxDecoration(
                        color: a7.softStrong,
                        borderRadius: BorderRadius.circular(5),
                      ),
                      child: Text(
                        '规则',
                        style: TextStyle(
                          fontSize: 9,
                          fontWeight: FontWeight.w700,
                          color: a7.brand,
                          fontFamily: 'Inter',
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  '${s.title}，${s.desc}。',
                  style: TextStyle(
                    fontSize: A7Type.caption,
                    height: 1.55,
                    color: a7.t2,
                    fontFamily: 'Inter',
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 12),
          A7PrimaryButton(
            label: s.applied ? '已应用 ✓' : '一键应用',
            dense: true,
            onTap: s.applied ? null : () => st.applySuggestion(i),
          ),
        ],
      ),
    );
  }

  /// 按当前时段生成问候语。
  String _greeting() {
    final h = DateTime.now().hour;
    if (h < 6) return '凌晨好';
    if (h < 12) return '上午好';
    if (h < 14) return '中午好';
    if (h < 18) return '下午好';
    return '晚上好';
  }

  /// 当前日期。
  String _today() {
    final d = DateTime.now();
    return '${d.year} 年 ${d.month} 月 ${d.day} 日';
  }

  Widget _recentRow(BuildContext context, ArchiveFile f, int i) {
    final a7 = context.a7;
    final st = context.read<AppState>();
    return InkWell(
      onTap: () {
        st.navigate(ViewKey.browse);
        st.openLightbox(f.fullName,
            path: f.fullPath.isEmpty ? null : f.fullPath,
            candidates: st.recentFileEntries);
      },
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 9),
        decoration: BoxDecoration(
          border: Border(bottom: BorderSide(color: a7.line2)),
        ),
        child: Row(
          children: [
            A7FileBadge(file: f, size: 22),
            const SizedBox(width: 10),
            Expanded(
              child: Text.rich(
                TextSpan(
                  children: [
                    TextSpan(
                      text: f.name,
                      style: TextStyle(
                        fontSize: 12,
                        color: a7.t2,
                        fontFamily: 'Inter',
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                    TextSpan(
                      text: '.${f.ext}',
                      style: TextStyle(
                          fontSize: 12, color: a7.t3, fontFamily: 'Inter'),
                    ),
                  ],
                ),
                overflow: TextOverflow.ellipsis,
              ),
            ),
            const SizedBox(width: 10),
            Text(f.size,
                style:
                    TextStyle(fontSize: 11, color: a7.t3, fontFamily: 'Inter')),
            const SizedBox(width: 14),
            Text(f.date.split(' ').first,
                style:
                    TextStyle(fontSize: 11, color: a7.t4, fontFamily: 'Inter')),
          ],
        ),
      ),
    );
  }

  Widget _quickTool(BuildContext context, String icon, String label) {
    final a7 = context.a7;
    final st = context.read<AppState>();
    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: A7Radius.mB,
        onTap: () => st.openWizard(label),
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 13),
          decoration: BoxDecoration(
            borderRadius: A7Radius.mB,
            border: Border.all(color: a7.line),
            color: a7.panel,
          ),
          child: Column(
            children: [
              A7Icon(icon, size: 18, color: a7.brand),
              const SizedBox(height: 7),
              Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style:
                    TextStyle(fontSize: 11, color: a7.t2, fontFamily: 'Inter'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  static Color _toneColor(dynamic a7, String tone) => switch (tone) {
        'amber' => a7.amber,
        'cyan' => a7.cyan,
        'violet' => a7.violet,
        'green' => a7.green,
        'red' => a7.red,
        _ => a7.brand,
      };
}
