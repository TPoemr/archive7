import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/state/app_state.dart';
import '../../core/router.dart';
import '../../core/theme/motion.dart';
import '../../core/theme/theme_extension.dart';
import '../icons/a7_icons.dart';
import 'file_picker_dialog.dart';

/// 悬浮快速入口条。
///
/// 特性：
/// - **可拖动**：按住拖拽移动位置
/// - **位置持久化**：拖动后保存偏移，下次启动恢复
/// - **可折叠**：收起为单个圆形按钮，展开为操作条
/// - **真实动作**：每个按钮都调用真实的 AppState 能力
///
/// 定位：始终浮在主界面之上，位于右下角。
class A7QuickEntryBar extends StatefulWidget {
  /// 初始折叠状态。
  final bool initiallyCollapsed;

  /// 上次保存的位置（相对右下角的偏移）。
  final Offset initialOffset;

  const A7QuickEntryBar({
    super.key,
    this.initiallyCollapsed = false,
    this.initialOffset = Offset.zero,
  });

  @override
  State<A7QuickEntryBar> createState() => _A7QuickEntryBarState();
}

class _A7QuickEntryBarState extends State<A7QuickEntryBar> {
  /// 是否折叠。
  late bool _collapsed = widget.initiallyCollapsed;

  /// 拖动偏移（相对右下角锚点）。
  Offset _offset = Offset.zero;

  /// 拖动起点。
  Offset? _dragStart;

  /// 拖动时的原始偏移。
  Offset _dragOrigin = Offset.zero;

  /// 快速操作项。
  static const List<(String, String)> _actions = [
    (A7Icons.plus, '新建压缩包'),
    (A7Icons.upload, '解压缩包'),
    (A7Icons.folderopen, '打开归档'),
    (A7Icons.hash, '校验完整性'),
  ];

  @override
  void initState() {
    super.initState();
    _offset = widget.initialOffset;
  }

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    final st = context.watch<AppState>();

    if (!st.quickEntry) return const SizedBox.shrink();

    return Positioned(
      right: 18 + _offset.dx,
      bottom: 18 + _offset.dy,
      child: GestureDetector(
        onPanStart: (d) {
          _dragStart = d.globalPosition;
          _dragOrigin = _offset;
        },
        onPanUpdate: (d) {
          if (_dragStart == null) return;
          setState(() {
            _offset = _dragOrigin + (d.globalPosition - _dragStart!);
          });
        },
        onPanEnd: (_) {
          _dragStart = null;
          st.setQuickEntryOffset(_offset);
        },
        child: AnimatedContainer(
          duration: context.motion(const Duration(milliseconds: 220)),
          curve: Curves.easeOut,
          padding: EdgeInsets.all(_collapsed ? 6 : 7),
          decoration: BoxDecoration(
            color: a7.panel,
            borderRadius: BorderRadius.circular(_collapsed ? 22 : 12),
            border: Border.all(color: a7.line),
            boxShadow: a7.shadow3,
          ),
          child: _collapsed
              ? _collapseButton(context, a7)
              : _expandedBar(context, a7, st),
        ),
      ),
    );
  }

  /// 折叠态：单个圆形按钮。
  Widget _collapseButton(BuildContext context, dynamic a7) {
    return Tooltip(
      message: '快速入口',
      child: InkWell(
        borderRadius: BorderRadius.circular(20),
        onTap: () => setState(() => _collapsed = false),
        child: Container(
          width: 36,
          height: 36,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [a7.brand, a7.brand2],
            ),
            borderRadius: BorderRadius.circular(20),
          ),
          child: const A7Icon(
            A7Icons.zap,
            size: 17,
            color: Colors.white,
          ),
        ),
      ),
    );
  }

  /// 展开态：操作按钮条。
  Widget _expandedBar(BuildContext context, dynamic a7, AppState st) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 0; i < _actions.length; i++) ...[
          if (i > 0) const SizedBox(width: 4),
          _actionButton(context, a7, st, _actions[i]),
        ],
        const SizedBox(width: 4),
        Container(width: 1, height: 20, color: a7.line),
        const SizedBox(width: 4),
        Tooltip(
          message: '收起',
          child: InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: () => setState(() => _collapsed = true),
            child: Padding(
              padding: const EdgeInsets.all(5),
              child: A7Icon(A7Icons.minus, size: 13, color: a7.t3),
            ),
          ),
        ),
      ],
    );
  }

  /// 单个动作按钮。
  Widget _actionButton(
    BuildContext context,
    dynamic a7,
    AppState st,
    (String, String) action,
  ) {
    return Tooltip(
      message: action.$2,
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: () => _perform(context, st, action.$2),
        child: Padding(
          padding: const EdgeInsets.all(7),
          child: A7Icon(action.$1, size: 16, color: a7.t2),
        ),
      ),
    );
  }

  /// 执行快捷动作。
  Future<void> _perform(
    BuildContext context,
    AppState st,
    String name,
  ) async {
    switch (name) {
      case '新建压缩包':
        st.openWizard('新建压缩包');
      case '解压缩包':
        st.openWizard('解压缩包');
      case '打开归档':
        final picked = await A7FilePickerDialog.show(
          context,
          title: '打开归档',
          extensions: const [
            '7z',
            'zip',
            'rar',
            'tar',
            'gz',
            'bz2',
            'xz',
            'zst',
            'iso',
            'cab',
            'lzh',
            'arj',
            'cpio',
            'rpm',
            'deb',
            'wim',
            'z',
            'lzma',
          ],
        );
        if (!context.mounted) return;
        if (picked.isNotEmpty && picked.first.path.isNotEmpty) {
          await st.openArchiveAt(picked.first.path);
        }
      case '校验完整性':
        final picked = await A7FilePickerDialog.show(
          context,
          title: '校验归档',
          extensions: const [
            '7z',
            'zip',
            'rar',
            'tar',
            'gz',
            'bz2',
            'xz',
            'zst',
            'iso',
            'cab',
            'lzh',
            'arj',
            'cpio',
            'rpm',
            'deb',
            'wim',
            'z',
            'lzma',
          ],
        );
        if (!context.mounted) return;
        if (picked.isEmpty || picked.first.path.isEmpty) return;
        final p = picked.first;
        final task = st.addTask(
          name: '校验 ${p.name}',
          sub: '正在校验',
          color: context.a7.brand,
          op: 'test',
          source: p.path,
          total: 1,
        );
        st.navigate(ViewKey.tasks);
        st.runTask(task);
    }
  }
}
