import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../core/router.dart';
import '../../core/state/app_state.dart';
import '../../core/state/models.dart';
import '../../core/state/catalog.dart';
import '../../core/theme/theme_extension.dart';
import '../icons/a7_icons.dart';

class A7CommandPalette extends StatefulWidget {
  const A7CommandPalette({super.key});

  @override
  State<A7CommandPalette> createState() => _A7CommandPaletteState();
}

class _A7CommandPaletteState extends State<A7CommandPalette> {
  final TextEditingController _ctrl = TextEditingController();
  final FocusNode _focus = FocusNode();
  String _q = '';
  int _cursor = 0;

  @override
  void initState() {
    super.initState();
    _ctrl.addListener(() {
      setState(() {
        _q = _ctrl.text.trim();
        _cursor = 0;
      });
    });
    WidgetsBinding.instance.addPostFrameCallback((_) => _focus.requestFocus());
  }

  @override
  void dispose() {
    _ctrl.dispose();
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    final results = _buildResults();

    return Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 60),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 560, maxHeight: 460),
        child: Material(
          color: a7.panel,
          borderRadius: BorderRadius.circular(14),
          clipBehavior: Clip.antiAlias,
          child: Container(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: a7.line),
              boxShadow: a7.shadow3,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                // 输入框
                Container(
                  height: 50,
                  padding: const EdgeInsets.symmetric(horizontal: 15),
                  decoration: BoxDecoration(
                    border: Border(bottom: BorderSide(color: a7.line)),
                  ),
                  child: Row(
                    children: [
                      A7Icon(A7Icons.search, size: 16, color: a7.t3),
                      const SizedBox(width: 11),
                      Expanded(
                        child: TextField(
                          controller: _ctrl,
                          focusNode: _focus,
                          style: TextStyle(
                              fontSize: 13.5,
                              color: a7.t1,
                              fontFamily: 'Inter'),
                          cursorColor: a7.brand,
                          decoration: InputDecoration(
                            isDense: true,
                            border: InputBorder.none,
                            contentPadding: EdgeInsets.zero,
                            hintText: '搜索文件、工具与命令…',
                            hintStyle: TextStyle(
                                fontSize: 13.5,
                                color: a7.t4,
                                fontFamily: 'Inter'),
                          ),
                        ),
                      ),
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 6, vertical: 3),
                        decoration: BoxDecoration(
                          color: a7.panel3,
                          borderRadius: BorderRadius.circular(5),
                          border: Border.all(color: a7.line),
                        ),
                        child: Text(
                          'ESC',
                          style: TextStyle(
                              fontSize: 9.5, color: a7.t3, fontFamily: 'Inter'),
                        ),
                      ),
                    ],
                  ),
                ),
                // 结果
                Flexible(
                  child: results.isEmpty
                      ? Padding(
                          padding: const EdgeInsets.symmetric(vertical: 40),
                          child: Center(
                            child: Text(
                              '没有匹配的结果',
                              style: TextStyle(
                                  fontSize: 12,
                                  color: a7.t3,
                                  fontFamily: 'Inter'),
                            ),
                          ),
                        )
                      : ListView.builder(
                          padding: const EdgeInsets.symmetric(vertical: 6),
                          itemCount: results.length,
                          itemBuilder: (context, i) =>
                              _item(context, results[i], i),
                        ),
                ),
                // 底栏
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 15, vertical: 8),
                  decoration: BoxDecoration(
                    border: Border(top: BorderSide(color: a7.line)),
                  ),
                  child: Row(
                    children: [
                      Text(
                        '↑↓ 选择',
                        style: TextStyle(
                            fontSize: 10, color: a7.t4, fontFamily: 'Inter'),
                      ),
                      const SizedBox(width: 12),
                      Text(
                        '↵ 执行',
                        style: TextStyle(
                            fontSize: 10, color: a7.t4, fontFamily: 'Inter'),
                      ),
                      const Spacer(),
                      Text(
                        '${results.length} 条结果',
                        style: TextStyle(
                            fontSize: 10, color: a7.t4, fontFamily: 'Inter'),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _item(BuildContext context, _PaletteEntry e, int i) {
    final a7 = context.a7;
    final active = i == _cursor;
    final isGroup = e.groupHeader;

    if (isGroup) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(15, 9, 15, 5),
        child: Text(
          e.title,
          style: TextStyle(
            fontSize: 10,
            fontWeight: FontWeight.w700,
            letterSpacing: 0.6,
            color: a7.t4,
            fontFamily: 'Inter',
          ),
        ),
      );
    }

    return InkWell(
      onTap: () => _exec(context, e),
      onHover: (_) => setState(() => _cursor = i),
      child: Container(
        color: active ? a7.soft : Colors.transparent,
        padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 8),
        child: Row(
          children: [
            A7Icon(e.icon, size: 15, color: active ? a7.brand : a7.t3),
            const SizedBox(width: 11),
            Expanded(
              child: Text(
                e.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w500,
                  color: active ? a7.t1 : a7.t2,
                  fontFamily: 'Inter',
                ),
              ),
            ),
            if (e.sub.isNotEmpty) ...[
              const SizedBox(width: 10),
              Text(
                e.sub,
                style: TextStyle(
                    fontSize: 10.5, color: a7.t4, fontFamily: 'Inter'),
              ),
            ],
          ],
        ),
      ),
    );
  }

  /// 文件类型 → 图标（命令面板结果列表用）。
  static String _iconForKind(String kind) => switch (kind) {
        'archive' => A7Icons.archive,
        'image' => A7Icons.image,
        'video' => A7Icons.video,
        'sheet' => A7Icons.sheet,
        'code' => A7Icons.code,
        _ => A7Icons.file,
      };

  List<_PaletteEntry> _buildResults() {
    final q = _q.toLowerCase();
    final out = <_PaletteEntry>[];
    final st = context.read<AppState>();

    // 1. 当前目录的真实文件（原先用 A7Catalog.archiveIndex 假索引，
    //    搜出来的是不存在的文件，点开只弹一条通知）
    final fileHits = q.isEmpty
        ? const <ArchiveFile>[]
        : st.files
            .where((f) =>
                f.fullName.toLowerCase().contains(q) ||
                f.ext.toLowerCase().contains(q))
            .take(8)
            .toList();
    if (fileHits.isNotEmpty) {
      out.add(_PaletteEntry.group('当前目录文件'));
      for (final f in fileHits) {
        out.add(_PaletteEntry(
          icon: _iconForKind(f.kind),
          title: f.fullName,
          sub: f.path,
          act: 'file:${f.fullPath}',
        ));
      }
    }

    // 2. 命令
    final cmds = A7Catalog.commands()
        .where((c) =>
            q.isEmpty ||
            c.title.toLowerCase().contains(q) ||
            c.sub.toLowerCase().contains(q))
        .toList();
    String? lastGroup;
    for (final c in cmds) {
      if (c.group != lastGroup) {
        out.add(_PaletteEntry.group(c.group));
        lastGroup = c.group;
      }
      out.add(_PaletteEntry(
        icon: c.icon,
        title: c.title,
        sub: c.sub,
        act: c.act,
      ));
    }

    return out;
  }

  void _exec(BuildContext context, _PaletteEntry e) {
    final st = context.read<AppState>();
    Navigator.of(context).pop();

    if (e.act.startsWith('tool:')) {
      st.openWizard(e.act.substring(5));
    } else if (e.act.startsWith('view:')) {
      final key = e.act.substring(5);
      st.navigate(switch (key) {
        'browse' => ViewKey.browse,
        'enterpriseArchive' => ViewKey.enterpriseArchive,
        'insights' => ViewKey.insights,
        'sync' => ViewKey.sync,
        'tasks' => ViewKey.tasks,
        'tools' => ViewKey.tools,
        'settings' => ViewKey.settings,
        _ => ViewKey.browse,
      });
    } else if (e.act == 'theme') {
      st.toggleTheme();
    } else if (e.act == 'contrast') {
      st.toggleContrast();
    } else if (e.act.startsWith('file:')) {
      final path = e.act.substring(5);
      final idx = st.files.indexWhere((f) => f.fullPath == path);
      st.navigate(ViewKey.browse);
      if (idx >= 0) st.focusFile(idx);
      st.openLightbox(e.title, path: path.isEmpty ? null : path);
    }
  }
}

class _PaletteEntry {
  final String icon;
  final String title;
  final String sub;
  final String act;
  final bool groupHeader;

  _PaletteEntry({
    required this.icon,
    required this.title,
    required this.sub,
    required this.act,
  }) : groupHeader = false;

  _PaletteEntry.group(this.title)
      : icon = '',
        sub = '',
        act = '',
        groupHeader = true;
}

/// 快捷键辅助：在命令面板打开时处理键盘事件。
class A7PaletteShortcuts extends StatelessWidget {
  final Widget child;
  const A7PaletteShortcuts({super.key, required this.child});

  @override
  Widget build(BuildContext context) {
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): () {
          Navigator.of(context).maybePop();
        },
      },
      child: child,
    );
  }
}
