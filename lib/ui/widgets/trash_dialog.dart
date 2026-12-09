import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/state/app_state.dart';
import '../../core/theme/theme_extension.dart';
import '../../core/trash/trash_entry.dart';
import '../../core/trash/trash_models.dart';
import '../icons/a7_icons.dart';
import 'controls.dart';

/// 回收站对话框：列出 XDG 回收站内容，支持还原与彻底删除。
class A7TrashDialog extends StatefulWidget {
  const A7TrashDialog({super.key});

  @override
  State<A7TrashDialog> createState() => _A7TrashDialogState();
}

class _A7TrashDialogState extends State<A7TrashDialog> {
  /// 回收站条目。
  List<TrashItem> _items = const [];

  /// 是否加载中。
  bool _loading = true;

  /// 回收站根目录。
  late final String _root = TrashEntry.root();

  @override
  void initState() {
    super.initState();
    _load();
  }

  /// 重新读取回收站。
  Future<void> _load() async {
    setState(() => _loading = true);
    final items = await TrashEntry.list();
    if (!mounted) return;
    setState(() {
      _items = items;
      _loading = false;
    });
  }

  /// 还原一个条目。
  Future<void> _restore(TrashItem item) async {
    final st = context.read<AppState>();
    final ok = await st.restoreFromTrash(item);
    if (!mounted) return;
    if (!ok) {
      // 无签名旧条目/原路径不可用时，提供显式目标目录的手动还原。
      await _manualRestore(item, st);
    }
    await _load();
  }

  /// 手动还原：由用户显式指定目标目录，不依赖原路径元数据。
  Future<void> _manualRestore(TrashItem item, AppState st) async {
    final controller = TextEditingController();
    final picked = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('手动还原'),
        content: SizedBox(
          width: 380,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                '该条目无法自动还原（原路径元数据缺失或不可用）。'
                '请指定一个目标目录，文件将以原文件名还原到该目录。',
                style: TextStyle(fontSize: 12),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: controller,
                decoration: const InputDecoration(
                  labelText: '目标目录绝对路径',
                  hintText: '/home/user/Downloads',
                  isDense: true,
                ),
                autofocus: true,
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () {
              final v = controller.text.trim();
              if (v.isNotEmpty) Navigator.pop(ctx, v);
            },
            child: const Text('还原'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (picked == null || !mounted) return;
    final ok = await st.restoreFromTrashTo(item, picked);
    if (!mounted) return;
    st.showToast(ok ? '已还原到 $picked' : '还原失败：目标目录无效或不可写');
  }

  /// 彻底删除一个条目。
  Future<void> _purge(TrashItem item) async {
    final st = context.read<AppState>();
    await st.purgeFromTrash(item);
    await _load();
  }

  /// 清空回收站。
  Future<void> _empty() async {
    final st = context.read<AppState>();
    final n = await st.emptyTrash();
    if (!mounted) return;
    if (n == 0) st.showToast('回收站已是空的');
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;

    return Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.all(24),
      child: Container(
        width: 680,
        height: 520,
        decoration: BoxDecoration(
          color: a7.panel,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: a7.line),
          boxShadow: a7.shadow3,
        ),
        clipBehavior: Clip.antiAlias,
        child: Column(
          children: [
            _header(context),
            const Divider(height: 1, color: Color(0x1AFFFFFF)),
            Expanded(child: _body(context)),
            _footer(context),
          ],
        ),
      ),
    );
  }

  Widget _header(BuildContext context) {
    final a7 = context.a7;
    return Container(
      height: 52,
      padding: const EdgeInsets.symmetric(horizontal: 16),
      decoration: BoxDecoration(
        color: a7.panel2,
        border: Border(bottom: BorderSide(color: a7.line)),
      ),
      child: Row(
        children: [
          A7Icon(A7Icons.trash, size: 16, color: a7.brand),
          const SizedBox(width: 9),
          Text(
            '回收站',
            style: TextStyle(
              fontSize: 13.5,
              fontWeight: FontWeight.w600,
              color: a7.t1,
              fontFamily: 'Inter',
            ),
          ),
          const SizedBox(width: 10),
          if (_root.isNotEmpty)
            Expanded(
              child: Text(
                _root,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 10.5,
                  color: a7.t4,
                  fontFamily: 'JetBrains Mono',
                  fontFamilyFallback: const ['Menlo', 'Consolas', 'monospace'],
                ),
              ),
            )
          else
            const Spacer(),
          A7IconButton(
            icon: A7Icons.refresh,
            size: 30,
            tooltip: '刷新',
            onTap: _load,
          ),
          const SizedBox(width: 4),
          A7IconButton(
            icon: A7Icons.x,
            size: 30,
            tooltip: '关闭',
            onTap: () => Navigator.pop(context),
          ),
        ],
      ),
    );
  }

  Widget _body(BuildContext context) {
    final a7 = context.a7;

    if (_loading) {
      return const Center(
        child: SizedBox(
          height: 22,
          width: 22,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
      );
    }

    if (_items.isEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            A7Icon(A7Icons.trash, size: 26, color: a7.t4),
            const SizedBox(height: 10),
            Text(
              '回收站是空的',
              style:
                  TextStyle(fontSize: 12.5, color: a7.t3, fontFamily: 'Inter'),
            ),
            const SizedBox(height: 4),
            Text(
              '被回收的文件会出现在这里，可随时还原',
              style: TextStyle(fontSize: 11, color: a7.t4, fontFamily: 'Inter'),
            ),
          ],
        ),
      );
    }

    return ListView.separated(
      padding: const EdgeInsets.symmetric(vertical: 6),
      itemCount: _items.length,
      separatorBuilder: (_, __) => Divider(height: 1, color: a7.line),
      itemBuilder: (ctx, i) {
        final it = _items[i];
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
          child: Row(
            children: [
              A7Icon(A7Icons.file, size: 14, color: a7.t3),
              const SizedBox(width: 9),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      it.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12.5,
                        color: a7.t1,
                        fontFamily: 'Inter',
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      it.originalPath.isEmpty ? '原路径未知' : it.originalPath,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 10.5,
                        color: a7.t4,
                        fontFamily: 'JetBrains Mono',
                        fontFamilyFallback: const [
                          'Menlo',
                          'Consolas',
                          'monospace'
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Text(
                _fmtSize(it.size),
                style:
                    TextStyle(fontSize: 11, color: a7.t3, fontFamily: 'Inter'),
              ),
              const SizedBox(width: 10),
              A7IconButton(
                icon: A7Icons.left,
                size: 28,
                color: a7.green,
                tooltip: '还原',
                onTap: () => _restore(it),
              ),
              const SizedBox(width: 2),
              A7IconButton(
                icon: A7Icons.trash,
                size: 28,
                color: a7.red,
                tooltip: '彻底删除',
                onTap: () => _purge(it),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _footer(BuildContext context) {
    final a7 = context.a7;
    final totalSize = _items.fold<int>(0, (s, e) => s + e.size);
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
      decoration: BoxDecoration(
        color: a7.panel2,
        border: Border(top: BorderSide(color: a7.line)),
      ),
      child: Row(
        children: [
          Text(
            '${_items.length} 项 · ${_fmtSize(totalSize)}',
            style: TextStyle(fontSize: 11.5, color: a7.t3, fontFamily: 'Inter'),
          ),
          const Spacer(),
          if (_items.isNotEmpty)
            A7ToolButton(
              label: '清空回收站',
              icon: A7Icons.trash,
              onTap: _empty,
            ),
          const SizedBox(width: 7),
          A7ToolButton(
            label: '关闭',
            icon: A7Icons.x,
            onTap: () => Navigator.pop(context),
          ),
        ],
      ),
    );
  }

  static String _fmtSize(int b) {
    if (b < 0) return '—';
    if (b < 1024) return '$b B';
    if (b < 1024 * 1024) return '${(b / 1024).toStringAsFixed(1)} KB';
    if (b < 1024 * 1024 * 1024) {
      return '${(b / 1024 / 1024).toStringAsFixed(1)} MB';
    }
    return '${(b / 1024 / 1024 / 1024).toStringAsFixed(2)} GB';
  }
}
