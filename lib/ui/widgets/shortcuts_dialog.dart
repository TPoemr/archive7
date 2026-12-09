import 'package:flutter/material.dart';

import '../../core/theme/theme_extension.dart';
import '../icons/a7_icons.dart';
import 'controls.dart';

/// 快捷键面板：列出全部键盘操作。
///
/// 通过 `Ctrl+/` 或 `⌘/` 打开。
class A7ShortcutsDialog extends StatelessWidget {
  const A7ShortcutsDialog({super.key});

  /// 快捷键分组。
  static const List<(String, List<(String, String)>)> _groups = [
    (
      '全局',
      [
        ('Ctrl/⌘ K', '打开命令面板'),
        ('Ctrl/⌘ N', '新建压缩包'),
        ('Ctrl/⌘ O', '打开归档文件'),
        ('Ctrl/⌘ E', '解压缩包'),
        ('Ctrl/⌘ /', '显示本快捷键面板'),
        ('ESC', '关闭当前浮层'),
      ],
    ),
    (
      '导航',
      [
        ('Ctrl/⌘ J', '文件浏览'),
        ('Ctrl/⌘ T', '工具箱'),
        ('Ctrl/⌘ I', '数据画像'),
        ('Ctrl/⌘ ,', '设置'),
      ],
    ),
    (
      '文件表',
      [
        ('↑ ↓', '上下移动光标'),
        ('Home / End', '跳到首行 / 末行'),
        ('Enter', '打开选中项'),
        ('Space', '预览选中项'),
        ('Tab', '在控件间移动焦点'),
      ],
    ),
    (
      '视图',
      [
        ('Ctrl/⌘ S', '切换明暗主题'),
        ('Ctrl/⌘ F', '切换列表 / 网格'),
      ],
    ),
    (
      '灯箱',
      [
        ('滚轮 / ±', '缩放'),
        ('拖拽 / 方向键', '平移'),
        ('R', '旋转 90°'),
        ('0 / 1', '适应窗口 / 原始大小'),
        ('双击', '切换适应与 1:1'),
      ],
    ),
  ];

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;

    return Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.all(24),
      child: Container(
        width: 560,
        constraints: const BoxConstraints(maxHeight: 620),
        decoration: BoxDecoration(
          color: a7.panel,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: a7.line),
          boxShadow: a7.shadow3,
        ),
        clipBehavior: Clip.antiAlias,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // 标题栏
            Container(
              height: 50,
              padding: const EdgeInsets.symmetric(horizontal: 16),
              decoration: BoxDecoration(
                color: a7.panel2,
                border: Border(bottom: BorderSide(color: a7.line)),
              ),
              child: Row(
                children: [
                  A7Icon(A7Icons.command, size: 16, color: a7.brand),
                  const SizedBox(width: 9),
                  Text(
                    '键盘快捷键',
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w600,
                      color: a7.t1,
                      fontFamily: 'Inter',
                    ),
                  ),
                  const Spacer(),
                  A7IconButton(
                    icon: A7Icons.x,
                    size: 30,
                    tooltip: '关闭',
                    onTap: () => Navigator.pop(context),
                  ),
                ],
              ),
            ),

            // 内容
            Flexible(
              child: ListView(
                padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
                children: [
                  for (final (title, items) in _groups) ...[
                    Text(
                      title,
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 0.6,
                        color: a7.brand,
                        fontFamily: 'Inter',
                      ),
                    ),
                    const SizedBox(height: 8),
                    for (final (key, desc) in items)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 7),
                        child: Row(
                          children: [
                            Container(
                              constraints: const BoxConstraints(minWidth: 74),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 4,
                              ),
                              alignment: Alignment.center,
                              decoration: BoxDecoration(
                                color: a7.panel2,
                                borderRadius: BorderRadius.circular(6),
                                border: Border.all(color: a7.line),
                              ),
                              child: Text(
                                key,
                                style: TextStyle(
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w600,
                                  color: a7.t1,
                                  fontFamily: 'JetBrains Mono',
                                  fontFamilyFallback: const [
                                    'Menlo',
                                    'Consolas',
                                    'monospace',
                                  ],
                                ),
                              ),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Text(
                                desc,
                                style: TextStyle(
                                  fontSize: 11.5,
                                  color: a7.t2,
                                  fontFamily: 'Inter',
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    const SizedBox(height: 14),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
