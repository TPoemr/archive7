import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/state/app_state.dart';
import '../../core/state/models.dart';
import '../../core/theme/theme_extension.dart';
import '../icons/a7_icons.dart';
import '../widgets/controls.dart';
import '../../core/theme/tokens.dart';
import '../../core/router.dart';
import '../widgets/stat_strip.dart';
import '../widgets/task_file_preview_dialog.dart';

class A7TasksView extends StatelessWidget {
  const A7TasksView({super.key});

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    final st = context.watch<AppState>();
    final wideHeader = MediaQuery.of(context).size.width >= 760;

    return Column(
      children: [
        // 头部
        Container(
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
          child: Row(
            children: [
              Text(
                '任务中心',
                style: TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.w700,
                  letterSpacing: -0.3,
                  color: a7.t1,
                  fontFamily: 'Inter',
                ),
              ),
              const SizedBox(width: 12),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 7,
                    height: 7,
                    decoration: BoxDecoration(
                      color: st.runningTasks > 0 ? a7.green : a7.t4,
                      shape: BoxShape.circle,
                      boxShadow: st.runningTasks > 0
                          ? [
                              BoxShadow(
                                color: a7.green.withValues(alpha: 0.5),
                                blurRadius: 6,
                                spreadRadius: 2,
                              )
                            ]
                          : null,
                    ),
                  ),
                  const SizedBox(width: 6),
                  Text(
                    '${st.runningTasks} 个进行中',
                    style: TextStyle(
                      fontSize: 12,
                      color: a7.t2,
                      fontFamily: 'Inter',
                    ),
                  ),
                ],
              ),
              const Spacer(),
              if (wideHeader) ...[
                _globalSpeedControl(context, st),
                const SizedBox(width: 10),
              ],
              A7IconButton(
                icon: A7Icons.trash,
                tooltip: '清理已完成任务',
                onTap: st.clearDoneTasks,
              ),
            ],
          ),
        ),
        Expanded(
          child: st.tasks.isEmpty && st.taskHistory.isEmpty
              ? _empty(context)
              : ListView.builder(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
                  itemCount: st.tasks.length +
                      (st.taskHistory.isEmpty ? 0 : 1) +
                      (st.tasks.isEmpty && st.taskHistory.isNotEmpty ? 1 : 0),
                  itemBuilder: (context, i) {
                    if (i < st.tasks.length) {
                      return _taskCard(context, st.tasks[i]);
                    }
                    final historyIndex = st.tasks.length;
                    if (i == historyIndex && st.taskHistory.isNotEmpty) {
                      return _historyPanel(context, st);
                    }
                    return _idleGuide(context, st);
                  },
                ),
        ),
      ],
    );
  }

  Widget _empty(BuildContext context) {
    final a7 = context.a7;
    final st = context.read<AppState>();
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 78,
            height: 62,
            decoration: BoxDecoration(
              color: a7.panel2,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: a7.line),
            ),
            child: Center(
              child: A7Icon(A7Icons.archive, size: 28, color: a7.t4),
            ),
          ),
          const SizedBox(height: 15),
          Text(
            '没有任务',
            style: TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w700,
              color: a7.t1,
              fontFamily: 'Inter',
            ),
          ),
          const SizedBox(height: 6),
          Text(
            '创建一个压缩包任务，它会在这里实时显示进度。',
            style: TextStyle(fontSize: 12, color: a7.t3, fontFamily: 'Inter'),
          ),
          const SizedBox(height: 16),
          A7PrimaryButton(
            label: '新建压缩包',
            icon: A7Icons.plus,
            onTap: () => st.openWizard('新建压缩包'),
          ),
        ],
      ),
    );
  }

  /// 最近完成记录（真实任务执行后写入 taskHistory）。
  /// 有历史任务但当前空闲时的引导卡，避免下半屏大片空白。
  Widget _idleGuide(BuildContext context, AppState st) {
    final a7 = context.a7;
    return Container(
      margin: const EdgeInsets.only(top: 4),
      padding: const EdgeInsets.fromLTRB(16, 18, 16, 16),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: a7.line),
        color: a7.panel2,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 36,
            height: 36,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(10),
              color: a7.soft,
            ),
            child: Center(
              child: A7Icon(A7Icons.archive, size: 18, color: a7.brand),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '当前空闲',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                    color: a7.t1,
                    fontFamily: 'Inter',
                  ),
                ),
                const SizedBox(height: 5),
                Text(
                  '没有正在执行的任务。可以新建压缩包，或回到文件浏览继续处理归档。',
                  style: TextStyle(
                    fontSize: A7Type.caption,
                    height: 1.5,
                    color: a7.t2,
                    fontFamily: A7Type.family,
                  ),
                ),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 9,
                  runSpacing: 8,
                  children: [
                    A7PrimaryButton(
                      label: '新建压缩包',
                      dense: true,
                      onTap: () => st.openWizard('新建压缩包'),
                    ),
                    A7ToolButton(
                      icon: A7Icons.folder,
                      label: '浏览文件',
                      onTap: () => st.navigate(ViewKey.browse),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _historyPanel(BuildContext context, AppState st) {
    final a7 = context.a7;
    final rows = st.taskHistory.take(6).toList();
    return Container(
      margin: const EdgeInsets.only(top: 4, bottom: 12),
      padding: const EdgeInsets.fromLTRB(13, 11, 13, 6),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(11),
        border: Border.all(color: a7.line),
        color: a7.panel2,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              A7Icon(A7Icons.clock, size: 13, color: a7.t3),
              const SizedBox(width: 7),
              Text(
                '最近完成',
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w700,
                  color: a7.t2,
                  fontFamily: 'Inter',
                ),
              ),
              const Spacer(),
              Text(
                '共 ${st.taskHistory.length} 条',
                style: TextStyle(
                    fontSize: 10.5, color: a7.t4, fontFamily: 'Inter'),
              ),
            ],
          ),
          const SizedBox(height: 6),
          for (final h in rows)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 5),
              child: Row(
                children: [
                  A7Icon(
                    h.ok ? A7Icons.check : A7Icons.alert,
                    size: 12,
                    color: h.ok ? a7.green : a7.amber,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      h.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          fontSize: 11.5, color: a7.t2, fontFamily: 'Inter'),
                    ),
                  ),
                  Text(
                    h.at,
                    style: TextStyle(
                        fontSize: 10.5, color: a7.t4, fontFamily: 'Inter'),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _taskCard(BuildContext context, ArcTask t) {
    final a7 = context.a7;
    final st = context.read<AppState>();
    final done = t.state == TaskState.done;
    final paused = t.state == TaskState.paused;
    final failed = t.state == TaskState.failed;
    final cancelled = t.state == TaskState.cancelled;

    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        borderRadius: A7Radius.lB,
        border: Border.all(color: a7.line),
        color: a7.panel,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // 顶部：图标 + 名称 + 状态
          Row(
            children: [
              Container(
                width: 32,
                height: 32,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: done
                      ? a7.greenSoft
                      : (failed
                          ? a7.red.withValues(alpha: 0.12)
                          : (cancelled
                              ? a7.soft
                              : t.color.withValues(alpha: 0.15))),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: A7Icon(
                  done
                      ? A7Icons.check
                      : (failed
                          ? A7Icons.alert
                          : (cancelled
                              ? A7Icons.x
                              : (paused ? A7Icons.pause : A7Icons.archive))),
                  size: 16,
                  color: done
                      ? a7.green
                      : (failed ? a7.red : (cancelled ? a7.t3 : t.color)),
                ),
              ),
              const SizedBox(width: 11),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      t.name,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: a7.t1,
                        fontFamily: 'Inter',
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      t.sub,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          fontSize: 11, color: a7.t3, fontFamily: 'Inter'),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 10),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: done
                      ? a7.greenSoft
                      : (failed
                          ? a7.red.withValues(alpha: 0.12)
                          : (cancelled
                              ? a7.soft
                              : (paused ? a7.amberSoft : a7.soft))),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  t.stateLabel,
                  style: TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w700,
                    color: done
                        ? a7.green
                        : (failed
                            ? a7.red
                            : (cancelled
                                ? a7.t3
                                : (paused ? a7.amber : a7.brand))),
                    fontFamily: 'Inter',
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 13),

          // 中部：速度/剩余 + 速率曲线
          Row(
            children: [
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _kv(context, '速度', t.speed),
                  const SizedBox(height: 6),
                  _kv(context, '剩余', t.eta),
                ],
              ),
              const Spacer(),
              A7Sparkline(
                points: t.chart,
                color: done ? a7.green : (failed ? a7.red : a7.brand),
                width: 120,
                height: 42,
              ),
            ],
          ),
          const SizedBox(height: 12),

          // 进度条
          Container(
            height: 5,
            decoration: BoxDecoration(
              color: a7.line,
              borderRadius: BorderRadius.circular(4),
            ),
            child: FractionallySizedBox(
              alignment: Alignment.centerLeft,
              widthFactor: (t.pct / 100).clamp(0.0, 1.0),
              child: Container(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(4),
                  gradient: LinearGradient(
                    colors: done
                        ? [a7.green, a7.green]
                        : (failed ? [a7.red, a7.red] : [a7.brand, a7.brand2]),
                  ),
                ),
              ),
            ),
          ),

          // 可解释进度（P0-3）
          if (!done && !failed) ...[
            const SizedBox(height: 9),
            Row(
              children: [
                A7Icon(A7Icons.file, size: 12, color: a7.t4),
                const SizedBox(width: 6),
                Flexible(
                  child: Text(
                    t.curFile.isEmpty ? t.name : t.curFile,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                        fontSize: 11, color: a7.t3, fontFamily: 'Inter'),
                  ),
                ),
                const SizedBox(width: 7),
                Text('·',
                    style: TextStyle(
                        fontSize: 11, color: a7.t4, fontFamily: 'Inter')),
                const SizedBox(width: 7),
                Text(
                  t.doneN.isEmpty ? '—' : t.doneN,
                  style: TextStyle(
                      fontSize: 11, color: a7.t3, fontFamily: 'Inter'),
                ),
                const Spacer(),
                Flexible(
                  child: Text(
                    t.why,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.right,
                    style: TextStyle(
                        fontSize: 11, color: a7.t4, fontFamily: 'Inter'),
                  ),
                ),
              ],
            ),
          ],

          const SizedBox(height: 11),

          // 底部：百分比 + 操作
          Row(
            children: [
              Text(
                '${t.pct.round()}%',
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w700,
                  color: done
                      ? a7.green
                      : (failed ? a7.red : (cancelled ? a7.t3 : a7.brand)),
                  fontFamily: 'JetBrains Mono',
                  fontFamilyFallback: const ['Menlo', 'Consolas', 'monospace'],
                ),
              ),
              const Spacer(),
              if (done) ...[
                _miniBtn(context, A7Icons.eye, '预览', () {
                  final path = t.resultPath ?? t.source;
                  if (path == null || path.isEmpty) {
                    st.showToast('该任务没有可预览的文件');
                    return;
                  }
                  showDialog<void>(
                    context: context,
                    builder: (_) => TaskFilePreviewDialog(
                      path: path,
                      label: t.resultPath != null ? '任务产物' : '任务源文件',
                    ),
                  );
                }),
                const SizedBox(width: 6),
                _miniBtn(context, A7Icons.folderopen, '定位', () {
                  final path = t.resultPath;
                  if (path != null && path.isNotEmpty) {
                    st.revealFileInBrowser(path);
                  } else {
                    st.navigate(ViewKey.browse);
                  }
                }),
              ] else if (failed) ...[
                if (t.source != null && t.source!.isNotEmpty) ...[
                  _miniBtn(context, A7Icons.eye, '预览源文件', () {
                    showDialog<void>(
                      context: context,
                      builder: (_) => TaskFilePreviewDialog(
                        path: t.source!,
                        label: '任务源文件',
                      ),
                    );
                  }),
                  const SizedBox(width: 6),
                ],
                _miniBtn(context, A7Icons.refresh, '重新创建', () {
                  st.openWizard(
                    t.op == 'extract' ? '解压缩包' : '新建压缩包',
                  );
                }),
              ] else if (cancelled) ...[
                if (t.source != null && t.source!.isNotEmpty) ...[
                  _miniBtn(context, A7Icons.eye, '预览源文件', () {
                    showDialog<void>(
                      context: context,
                      builder: (_) => TaskFilePreviewDialog(
                        path: t.source!,
                        label: '任务源文件',
                      ),
                    );
                  }),
                  const SizedBox(width: 6),
                ],
                _miniBtn(context, A7Icons.refresh, '重新处理', () {
                  st.openWizard(
                    t.op == 'repair'
                        ? '修复压缩包'
                        : (t.op == 'extract' ? '解压缩包' : '新建压缩包'),
                  );
                }),
              ] else
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _miniBtn(
                      context,
                      paused ? A7Icons.play : A7Icons.pause,
                      paused ? '继续' : '暂停',
                      () => st.toggleTask(t.id),
                    ),
                    const SizedBox(width: 6),
                    _miniBtn(
                      context,
                      A7Icons.x,
                      '取消',
                      () => st.cancelTask(t.id),
                    ),
                  ],
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _kv(BuildContext context, String k, String v) {
    final a7 = context.a7;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(k,
            style:
                TextStyle(fontSize: 10.5, color: a7.t4, fontFamily: 'Inter')),
        const SizedBox(width: 6),
        Text(
          v,
          style: TextStyle(
            fontSize: 11.5,
            fontWeight: FontWeight.w600,
            color: a7.t2,
            fontFamily: 'Inter',
          ),
        ),
      ],
    );
  }

  Widget _globalSpeedControl(BuildContext context, AppState st) {
    final a7 = context.a7;
    return Tooltip(
      message: '所有运行任务共享的工作占空比。100% 为全速，25% 表示'
          '所有任务合计只运行四分之一时间；不是精确的 MB/s 带宽。',
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            '全局工作占空比 ${st.speedLimit}%',
            style: TextStyle(fontSize: 11, color: a7.t3, fontFamily: 'Inter'),
          ),
          const SizedBox(width: 6),
          SizedBox(
            width: 96,
            child: SliderTheme(
              data: SliderTheme.of(context).copyWith(
                trackHeight: 3,
                thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
                overlayShape: const RoundSliderOverlayShape(overlayRadius: 12),
                activeTrackColor: a7.brand,
                inactiveTrackColor: a7.line,
                thumbColor: a7.brand,
                overlayColor: a7.softStrong,
              ),
              child: Slider(
                value: st.speedLimit.toDouble(),
                min: 10,
                max: 100,
                onChanged: (v) => st.setSpeedLimit(v.round()),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _miniBtn(
      BuildContext context, String icon, String label, VoidCallback onTap) {
    final a7 = context.a7;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(6),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(6),
            border: Border.all(color: a7.line),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              A7Icon(icon, size: 12, color: a7.t2),
              const SizedBox(width: 5),
              Text(
                label,
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: a7.t2,
                  fontFamily: 'Inter',
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
