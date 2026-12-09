import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/state/app_state.dart';
import '../../core/state/models.dart';
import '../../core/state/catalog.dart';
import '../../core/theme/theme_extension.dart';
import 'usb_flash_wizard.dart';
import '../icons/a7_icons.dart';
import '../../core/theme/tokens.dart';

class A7ToolsView extends StatefulWidget {
  const A7ToolsView({super.key});

  @override
  State<A7ToolsView> createState() => _A7ToolsViewState();
}

class _A7ToolsViewState extends State<A7ToolsView> {
  final TextEditingController _search = TextEditingController();
  String _query = '';

  @override
  void initState() {
    super.initState();
    _search.addListener(() => setState(() => _query = _search.text.trim()));
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    final groups = _query.isEmpty
        ? A7Catalog.toolGroups
        : A7Catalog.toolGroups
            .map((g) => ToolGroup(
                  name: g.name,
                  color: g.color,
                  icon: g.icon,
                  tools: g.tools
                      .where((t) =>
                          t.name.contains(_query) || t.desc.contains(_query))
                      .toList(),
                ))
            .where((g) => g.tools.isNotEmpty)
            .toList();

    return Column(
      children: [
        // 工具搜索栏
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 10),
          child: Container(
            height: 34,
            padding: const EdgeInsets.symmetric(horizontal: 11),
            decoration: BoxDecoration(
              color: a7.panel,
              borderRadius: BorderRadius.circular(9),
              border: Border.all(color: a7.line),
            ),
            child: Row(
              children: [
                A7Icon(A7Icons.search, size: 14, color: a7.t4),
                const SizedBox(width: 9),
                Expanded(
                  child: TextField(
                    controller: _search,
                    style: TextStyle(
                        fontSize: 12.5, color: a7.t1, fontFamily: 'Inter'),
                    cursorColor: a7.brand,
                    decoration: InputDecoration(
                      isDense: true,
                      border: InputBorder.none,
                      contentPadding: EdgeInsets.zero,
                      hintText: '搜索全部工具…',
                      hintStyle: TextStyle(
                          fontSize: 12.5, color: a7.t4, fontFamily: 'Inter'),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        Expanded(
          child: groups.isEmpty
              ? _empty(context)
              : ListView(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
                  children: [
                    for (final g in groups) _group(context, g),
                  ],
                ),
        ),
      ],
    );
  }

  Widget _empty(BuildContext context) {
    final a7 = context.a7;
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          A7Icon(A7Icons.search, size: 30, color: a7.t4),
          const SizedBox(height: 10),
          Text('没有匹配的工具',
              style:
                  TextStyle(fontSize: 12.5, color: a7.t3, fontFamily: 'Inter')),
        ],
      ),
    );
  }

  Widget _group(BuildContext context, ToolGroup g) {
    final a7 = context.a7;
    return Padding(
      padding: const EdgeInsets.only(bottom: 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 26,
                height: 26,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: g.color.withValues(alpha: 0.15),
                  borderRadius: BorderRadius.circular(7),
                ),
                child: A7Icon(g.icon, size: 14, color: g.color),
              ),
              const SizedBox(width: 9),
              Text(
                g.name,
                style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w700,
                  color: a7.t1,
                  fontFamily: 'Inter',
                ),
              ),
              const SizedBox(width: 7),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                decoration: BoxDecoration(
                  color: a7.panel3,
                  borderRadius: BorderRadius.circular(5),
                ),
                child: Text(
                  '${g.tools.length}',
                  style: TextStyle(
                    fontSize: 10,
                    fontWeight: FontWeight.w600,
                    color: a7.t3,
                    fontFamily: 'Inter',
                  ),
                ),
              ),
              const SizedBox(width: 11),
              Expanded(child: Container(height: 1, color: a7.line)),
            ],
          ),
          const SizedBox(height: 11),
          LayoutBuilder(builder: (context, c) {
            final cols = c.maxWidth < 620 ? 1 : 2;
            const gap = 10.0;
            final w = (c.maxWidth - gap * (cols - 1)) / cols;
            return Wrap(
              spacing: gap,
              runSpacing: gap,
              children: [
                for (final t in g.tools)
                  SizedBox(width: w, child: _toolCard(context, g, t)),
              ],
            );
          }),
        ],
      ),
    );
  }

  Widget _toolCard(BuildContext context, ToolGroup g, ToolItem t) {
    final a7 = context.a7;
    final st = context.read<AppState>();
    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: A7Radius.mB,
        onTap: () {
          if (t.name == '制作启动盘') {
            UsbFlashWizardDialog.show(context);
            return;
          }
          st.openWizard(t.name);
        },
        child: Container(
          padding: const EdgeInsets.all(13),
          decoration: BoxDecoration(
            borderRadius: A7Radius.mB,
            border: Border.all(color: a7.line),
            color: a7.panel,
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: 32,
                height: 32,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: g.color.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: A7Icon(t.icon, size: 16, color: g.color),
              ),
              const SizedBox(width: 11),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      t.name,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: a7.t1,
                        fontFamily: 'Inter',
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      t.desc,
                      style: TextStyle(
                        fontSize: 11,
                        height: 1.45,
                        color: a7.t3,
                        fontFamily: 'Inter',
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 9),
              _cplxTag(context, t.cplx),
            ],
          ),
        ),
      ),
    );
  }

  /// 复杂度标签：语义统一为「即时 / 向导 / 全流程」，并用 tooltip 解释含义。
  Widget _cplxTag(BuildContext context, int cplx) {
    final a7 = context.a7;
    final (label, color, hint) = switch (cplx) {
      1 => ('即时', a7.green, '单步完成，无需额外配置'),
      2 => ('向导', a7.cyan, '多步配置，按提示完成'),
      _ => ('全流程', a7.amber, '完整流程，包含多个阶段'),
    };
    return Tooltip(
      message: hint,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.11),
          borderRadius: BorderRadius.circular(6),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: A7Type.micro,
            fontWeight: FontWeight.w700,
            color: color,
            fontFamily: A7Type.family,
          ),
        ),
      ),
    );
  }
}
