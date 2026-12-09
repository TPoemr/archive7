import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/state/app_state.dart';
import '../../core/theme/theme_extension.dart';
import '../icons/a7_icons.dart';

/// 拖拽打包接收区。
///
/// 行为：
/// - 桌面端从文件管理器拖入 → 原生插件接收 `text/uri-list`
/// - 拖入文件后打开压缩向导并预填真实路径
///
/// 拖入后调用 [onDrop] 回调，由上层决定后续动作
/// （通常是打开「新建压缩包」向导并预填路径）。
class A7DropZone extends StatefulWidget {
  /// 子内容。
  final Widget child;

  /// 拖入回调（参数为路径列表）。
  final void Function(List<String> paths) onDrop;

  /// 空状态提示（未拖入时覆盖显示）。
  final String? hint;

  const A7DropZone({
    super.key,
    required this.child,
    required this.onDrop,
    this.hint,
  });

  @override
  State<A7DropZone> createState() => _A7DropZoneState();
}

class _A7DropZoneState extends State<A7DropZone> {
  /// 是否正在拖入。
  bool _hovering = false;

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    final st = context.watch<AppState>();

    return DropTarget(
      enable: st.dragPack,
      onDragEntered: (_) => setState(() => _hovering = true),
      onDragExited: (_) => setState(() => _hovering = false),
      onDragDone: (details) {
        setState(() => _hovering = false);
        final paths = details.files
            .map((f) => f.path)
            .where((p) => p.isNotEmpty)
            .toList(growable: false);
        if (paths.isNotEmpty) widget.onDrop(paths);
      },
      child: Stack(
        children: [
          widget.child,
          if (_hovering)
            Positioned.fill(
              child: Container(
                color: a7.brand.withValues(alpha: 0.10),
                decoration: BoxDecoration(
                  border: Border.all(color: a7.brand, width: 2),
                  borderRadius: BorderRadius.circular(11),
                ),
                alignment: Alignment.center,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 18,
                    vertical: 12,
                  ),
                  decoration: BoxDecoration(
                    color: a7.panel,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: a7.brand),
                    boxShadow: a7.shadow3,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      A7Icon(A7Icons.package, size: 18, color: a7.brand),
                      const SizedBox(width: 9),
                      Text(
                        '松开即可打包',
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          color: a7.t1,
                          fontFamily: 'Inter',
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
