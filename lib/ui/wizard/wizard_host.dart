import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';

import '../../core/picker/dir_reader_entry.dart';
import '../../core/picker/file_probe_entry.dart';
import '../../core/responsive/responsive.dart';
import '../../core/security/archive_security.dart';
import '../../core/state/models.dart';
import '../../core/state/app_state.dart';
import '../../core/theme/theme_extension.dart';
import '../../engine/archive_engine.dart';
import '../../engine/archive_service.dart';
import '../../core/theme/tokens.dart';
import '../icons/a7_icons.dart';
import '../widgets/controls.dart';
import 'wizard_spec.dart';
import 'wizard_blocks.dart';
import './wizard_specs.dart';

class A7WizardHost extends StatefulWidget {
  const A7WizardHost({super.key, this.specBuilder});

  /// 允许测试或嵌入式入口注入受控向导规格；生产环境使用统一规格表。
  final WizardSpec? Function(String tool)? specBuilder;

  static String resolveArchivePath({
    required List<String> sources,
    required String out,
    required String archiveName,
    required String format,
  }) {
    final outDir = out.isNotEmpty
        ? out
        : (sources.isNotEmpty ? A7WizardHost._parentDir(sources.first) : '');
    return outDir.isEmpty
        ? '$archiveName.$format'
        : p.join(outDir, '$archiveName.$format');
  }

  static String _parentDir(String path) => p.dirname(path);

  @override
  State<A7WizardHost> createState() => _A7WizardHostState();
}

class _A7WizardHostState extends State<A7WizardHost> {
  int _step = 0;
  final WizardValues _values = WizardValues();

  /// 已消费预填路径（避免重复消费）。
  bool _prefilled = false;
  bool _minimized = false;
  String? _activeTool;

  @override
  Widget build(BuildContext context) {
    final st = context.watch<AppState>();
    if (!st.wizardOpen || st.wizardTool == null) {
      _values.reset();
      _step = 0;
      _prefilled = false;
      _minimized = false;
      _activeTool = null;
      return const SizedBox.shrink();
    }
    if (_activeTool != st.wizardTool) {
      _activeTool = st.wizardTool;
      _minimized = false;
    }

    // 消费拖拽打包传入的待预填路径
    if (!_prefilled) {
      final pending = st.takePendingWizardPaths();
      if (pending.isNotEmpty) {
        _prefilled = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          setState(() {
            _values.setValue('f', pending.first);
            _values.setPaths('f', pending);
          });
        });
      }
    }

    final spec = widget.specBuilder?.call(st.wizardTool!) ??
        A7WizardSpecs.forTool(st.wizardTool!);
    if (spec == null) return const SizedBox.shrink();

    // 形态由**设备可用宽度**推导（非浏览器视口媒体查询），
    // 规避内嵌 WebView 误报 viewport 的问题。
    final width = MediaQuery.of(context).size.width;
    final form = DeviceFormX.fromWidth(width);
    if (_minimized) return _minimizedOverlay(context, spec);
    return _buildHost(context, spec, form);
  }

  Widget _buildHost(BuildContext context, WizardSpec spec, DeviceForm form) {
    final a7 = context.a7;

    // phone → 全屏 Sheet
    if (form.isPhone) {
      return Material(
        color: a7.bg,
        child: SafeArea(
          child: Column(
            children: [
              _phoneHeader(context, spec),
              Expanded(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
                  child: _stepBody(context, spec),
                ),
              ),
              _phoneFooter(context, spec),
            ],
          ),
        ),
      );
    }

    // desktop / tablet → 居中浮层
    final width =
        form.isDesktop ? A7Metrics.wizardDesktopW : A7Metrics.wizardTabletW;
    final maxH = MediaQuery.of(context).size.height * 0.86;
    return Material(
      // 原型 .mask：rgba(6,9,16,.66) + backdrop-filter blur(10px)
      color: const Color(0xA8060910),
      child: Center(
        child: Container(
          width: width,
          height: maxH,
          constraints: BoxConstraints(maxHeight: maxH),
          decoration: BoxDecoration(
            color: a7.panel,
            borderRadius: BorderRadius.circular(18),
            border: Border.all(color: a7.line),
            boxShadow: a7.shadow3,
          ),
          clipBehavior: Clip.antiAlias,
          child: form.isDesktop
              ? _desktopLayout(context, spec)
              : _tabletLayout(context, spec),
        ),
      ),
    );
  }

  Widget _minimizedOverlay(BuildContext context, WizardSpec spec) {
    final a7 = context.a7;
    final st = context.watch<AppState>();
    final taskId = _values.get('__task') ?? '';
    final task = taskId.isEmpty ? null : st.taskById(taskId);
    final percent = task?.pct.round().clamp(0, 100) ?? _step.clamp(0, 100);
    final paused = task?.state == TaskState.paused;
    final terminal = task == null ||
        task.state == TaskState.done ||
        task.state == TaskState.failed ||
        task.state == TaskState.cancelled;
    return Align(
      alignment: Alignment.bottomRight,
      child: Padding(
        padding: const EdgeInsets.only(right: 22, bottom: 48),
        child: Material(
          color: Colors.transparent,
          child: Container(
            key: const ValueKey('wizard-collapsed'),
            width: (MediaQuery.sizeOf(context).width - 44)
                .clamp(260.0, 430.0)
                .toDouble(),
            padding: const EdgeInsets.fromLTRB(13, 11, 11, 11),
            decoration: BoxDecoration(
              color: a7.panel,
              borderRadius: BorderRadius.circular(13),
              border: Border.all(color: a7.line),
              boxShadow: a7.shadow3,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Container(
                      width: 30,
                      height: 30,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(8),
                        color: a7.brand.withValues(alpha: 0.15),
                      ),
                      child: A7Icon(A7Icons.archive, size: 15, color: a7.brand),
                    ),
                    const SizedBox(width: 9),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            spec.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w700,
                              color: a7.t1,
                              fontFamily: 'Inter',
                            ),
                          ),
                          Text(
                            task == null
                                ? '尚未开始'
                                : paused
                                    ? '已暂停'
                                    : terminal
                                        ? '任务已结束'
                                        : '$percent% · ${task.curFile}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 10,
                              color: paused ? a7.amber : a7.t3,
                              fontFamily: 'Inter',
                            ),
                          ),
                        ],
                      ),
                    ),
                    A7IconButton(
                      key: const ValueKey('wizard-expand'),
                      icon: A7Icons.maximize,
                      size: 26,
                      tooltip: '展开向导',
                      onTap: () => setState(() => _minimized = false),
                    ),
                    A7IconButton(
                      key: const ValueKey('wizard-close-background'),
                      icon: A7Icons.x,
                      size: 26,
                      tooltip: '关闭向导（任务继续）',
                      onTap: st.closeWizard,
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                ClipRRect(
                  borderRadius: BorderRadius.circular(3),
                  child: LinearProgressIndicator(
                    value: percent / 100,
                    minHeight: 4,
                    backgroundColor: a7.line,
                    valueColor: AlwaysStoppedAnimation(a7.brand),
                  ),
                ),
                const SizedBox(height: 9),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    if (!terminal) ...[
                      KeyedSubtree(
                        key: const ValueKey('wizard-toggle-task'),
                        child: A7ToolButton(
                          label: paused ? '继续' : '暂停',
                          icon: paused ? A7Icons.play : A7Icons.pause,
                          onTap: () => st.toggleTask(taskId),
                        ),
                      ),
                      const SizedBox(width: 7),
                      SizedBox(
                        key: const ValueKey('wizard-cancel-task'),
                        width: 110,
                        child: _dangerBtn(
                          context,
                          '取消任务',
                          () => _confirmAndCancel(context, spec, taskId),
                        ),
                      ),
                    ] else
                      A7ToolButton(
                        label: '查看结果',
                        icon: A7Icons.right,
                        onTap: () => setState(() => _minimized = false),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  // ── desktop：左步骤条 + 右内容 ─────────────────────────────
  Widget _desktopLayout(BuildContext context, WizardSpec spec) {
    return Row(
      children: [
        SizedBox(width: 186, child: _sideSteps(context, spec)),
        Expanded(child: _content(context, spec)),
      ],
    );
  }

  Widget _sideSteps(BuildContext context, WizardSpec spec) {
    final a7 = context.a7;
    return Container(
      decoration: BoxDecoration(
        color: a7.panel2,
        border: Border(right: BorderSide(color: a7.line)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 14, 12),
            child: Row(
              children: [
                Container(
                  width: 30,
                  height: 30,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(8),
                    gradient: LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: [a7.brand, a7.brand2],
                    ),
                  ),
                  child: const A7Icon(A7Icons.archive,
                      size: 16, color: Colors.white),
                ),
                const SizedBox(width: 9),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        spec.name,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w700,
                          color: a7.t1,
                          fontFamily: 'Inter',
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        spec.cplxLabel,
                        style: TextStyle(
                            fontSize: 10, color: a7.t3, fontFamily: 'Inter'),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          Divider(height: 1, color: a7.line),
          Expanded(
            child: ListView.builder(
              padding: const EdgeInsets.symmetric(vertical: 10),
              itemCount: spec.steps.length,
              itemBuilder: (context, i) {
                final active = i == _step;
                final done = i < _step;
                final failedHere =
                    spec.steps[i].result && _values.get('__failed') == '1';
                return InkWell(
                  onTap: () => setState(() => _step = i),
                  child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
                    child: Row(
                      children: [
                        Container(
                          width: 20,
                          height: 20,
                          alignment: Alignment.center,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: failedHere
                                ? a7.red.withValues(alpha: 0.12)
                                : (active
                                    ? a7.brand
                                    : (done ? a7.greenSoft : a7.panel3)),
                            border: active || done || failedHere
                                ? null
                                : Border.all(color: a7.line),
                          ),
                          child: failedHere
                              ? A7Icon(A7Icons.alert, size: 11, color: a7.red)
                              : (done
                                  ? A7Icon(A7Icons.check,
                                      size: 11, color: a7.green)
                                  : Text(
                                      '${i + 1}',
                                      style: TextStyle(
                                        fontSize: 9.5,
                                        fontWeight: FontWeight.w700,
                                        color: active ? Colors.white : a7.t3,
                                        fontFamily: 'Inter',
                                      ),
                                    )),
                        ),
                        const SizedBox(width: 9),
                        Expanded(
                          child: Text(
                            _stepTitle(spec.steps[i]),
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight:
                                  active ? FontWeight.w700 : FontWeight.w500,
                              color: active ? a7.t1 : a7.t3,
                              fontFamily: 'Inter',
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _content(BuildContext context, WizardSpec spec) {
    final a7 = context.a7;
    final step = spec.steps[_step.clamp(0, spec.steps.length - 1)];
    return Column(
      children: [
        // 标题区
        Container(
          padding: const EdgeInsets.fromLTRB(20, 16, 14, 13),
          decoration: BoxDecoration(
            border: Border(bottom: BorderSide(color: a7.line)),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _stepTitle(step),
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                        color: a7.t1,
                        fontFamily: 'Inter',
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      _stepSub(step),
                      style: TextStyle(
                          fontSize: 11.5, color: a7.t3, fontFamily: 'Inter'),
                    ),
                  ],
                ),
              ),
              _collapseButton(step.progress),
              A7IconButton(
                icon: A7Icons.x,
                size: 26,
                tooltip: step.progress ? '后台运行（任务继续）' : '关闭',
                onTap: context.read<AppState>().closeWizard,
              ),
            ],
          ),
        ),
        // 内容区
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 16),
            child: _stepBody(context, spec),
          ),
        ),
        // 底部操作条
        _footer(context, spec),
      ],
    );
  }

  // ── tablet：顶部横排步骤条 ────────────────────────────────
  Widget _tabletLayout(BuildContext context, WizardSpec spec) {
    final a7 = context.a7;
    final step = spec.steps[_step.clamp(0, spec.steps.length - 1)];
    return Column(
      children: [
        // 顶部横排步骤
        Container(
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
          decoration: BoxDecoration(
            border: Border(bottom: BorderSide(color: a7.line)),
          ),
          child: Column(
            children: [
              Row(
                children: [
                  Container(
                    width: 26,
                    height: 26,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(7),
                      gradient: LinearGradient(
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                        colors: [a7.brand, a7.brand2],
                      ),
                    ),
                    child: const A7Icon(A7Icons.archive,
                        size: 14, color: Colors.white),
                  ),
                  const SizedBox(width: 9),
                  Expanded(
                    child: Text(
                      spec.name,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                        color: a7.t1,
                        fontFamily: 'Inter',
                      ),
                    ),
                  ),
                  _collapseButton(step.progress),
                  A7IconButton(
                    icon: A7Icons.x,
                    size: 26,
                    tooltip: step.progress ? '后台运行（任务继续）' : '关闭',
                    onTap: context.read<AppState>().closeWizard,
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  for (var i = 0; i < spec.steps.length; i++)
                    Expanded(
                      child: GestureDetector(
                        onTap: () => setState(() => _step = i),
                        child: Container(
                          margin: EdgeInsets.only(
                              right: i < spec.steps.length - 1 ? 6 : 0),
                          padding: const EdgeInsets.symmetric(vertical: 6),
                          alignment: Alignment.center,
                          decoration: BoxDecoration(
                            color: i == _step ? a7.brand : a7.panel2,
                            borderRadius: BorderRadius.circular(7),
                            border: Border.all(
                                color: i == _step ? a7.brand : a7.line),
                          ),
                          child: Text(
                            '${i + 1}. ${spec.steps[i].title}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 10.5,
                              fontWeight: FontWeight.w600,
                              fontFamily: 'Inter',
                              color: i == _step ? Colors.white : a7.t3,
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ],
          ),
        ),
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
            child: _stepBody(context, spec),
          ),
        ),
        _footer(context, spec),
      ],
    );
  }

  // ── phone：全屏 Sheet ──────────────────────────────────────
  Widget _phoneHeader(BuildContext context, WizardSpec spec) {
    final a7 = context.a7;
    final step = spec.steps[_step.clamp(0, spec.steps.length - 1)];
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 12, 12, 10),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: a7.line)),
      ),
      child: Column(
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  _stepTitle(step),
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                    color: a7.t1,
                    fontFamily: 'Inter',
                  ),
                ),
              ),
              _collapseButton(step.progress),
              A7IconButton(
                icon: A7Icons.x,
                size: 26,
                tooltip: step.progress ? '后台运行（任务继续）' : '关闭',
                onTap: context.read<AppState>().closeWizard,
              ),
            ],
          ),
          const SizedBox(height: 3),
          Align(
            alignment: Alignment.centerLeft,
            child: Text(
              _stepSub(step),
              style:
                  TextStyle(fontSize: 11.5, color: a7.t3, fontFamily: 'Inter'),
            ),
          ),
          const SizedBox(height: 11),
          // 紧凑 stepper
          Row(
            children: [
              for (var i = 0; i < spec.steps.length; i++) ...[
                Expanded(
                  child: GestureDetector(
                    onTap: () => setState(() => _step = i),
                    child: Container(
                      height: 3,
                      margin: EdgeInsets.only(
                          right: i < spec.steps.length - 1 ? 4 : 0),
                      decoration: BoxDecoration(
                        color: i <= _step ? a7.brand : a7.line,
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 7),
          Align(
            alignment: Alignment.centerLeft,
            child: Text(
              '第 ${_step + 1} / ${spec.steps.length} 步 · ${spec.name}',
              style:
                  TextStyle(fontSize: 10.5, color: a7.t4, fontFamily: 'Inter'),
            ),
          ),
        ],
      ),
    );
  }

  Widget _phoneFooter(BuildContext context, WizardSpec spec) {
    final a7 = context.a7;
    final step = spec.steps[_step.clamp(0, spec.steps.length - 1)];
    if (step.progress) return _progressFooter(context, spec);
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 11, 16, 14),
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: a7.line)),
        color: a7.panel,
      ),
      child: Row(
        children: [
          if (_step > 0)
            Expanded(
              child: _outlineBtn(context, '上一步', () {
                setState(() => _step--);
              }),
            ),
          if (_step > 0) const SizedBox(width: 10),
          Expanded(
            flex: 2,
            child: _primaryBtn(context, spec, () => _advance(spec)),
          ),
        ],
      ),
    );
  }

  // ── 公共组件 ───────────────────────────────────────────────

  Widget _collapseButton(bool visible) {
    if (!visible) return const SizedBox.shrink();
    return A7IconButton(
      key: const ValueKey('wizard-collapse'),
      icon: A7Icons.down,
      size: 26,
      tooltip: '收起当前页面',
      onTap: () => setState(() => _minimized = true),
    );
  }

  /// 结果步骤的标题/副标题必须反映真实结局：失败时绝不能继续
  /// 显示「压缩完成 / 归档已成功创建」。
  String _stepTitle(WizardStep step) {
    if (step.result && _values.get('__failed') == '1') return '操作失败';
    if (step.result && _values.get('__cancelled') == '1') return '已取消';
    return step.title;
  }

  String _stepSub(WizardStep step) {
    if (step.result && _values.get('__failed') == '1') {
      return '任务未完成，请查看错误详情后重试';
    }
    if (step.result && _values.get('__cancelled') == '1') {
      return '任务已取消，未写入任何产物';
    }
    return step.sub;
  }

  Widget _stepBody(BuildContext context, WizardSpec spec) {
    final step = spec.steps[_step.clamp(0, spec.steps.length - 1)];
    if (step.result && _values.get('__failed') == '1') {
      return KeyedSubtree(
        key: ValueKey('${spec.name}-$_step-failed'),
        child: A7WizardBlocks.failureResult(
          context,
          message: _values.get('__result')?.isNotEmpty == true
              ? _values.get('__result')!
              : '归档后端返回了失败结果',
        ),
      );
    }
    if (step.result && _values.get('__cancelled') == '1') {
      return KeyedSubtree(
        key: ValueKey('${spec.name}-$_step-cancelled'),
        child: A7WizardBlocks.cancelledResult(
          context,
          message: _values.get('__result')?.isNotEmpty == true
              ? _values.get('__result')!
              : '任务已取消',
        ),
      );
    }
    return KeyedSubtree(
      key: ValueKey('${spec.name}-$_step'),
      child: step.body(context, _values, () => setState(() {})),
    );
  }

  Widget _footer(BuildContext context, WizardSpec spec) {
    final a7 = context.a7;
    final step = spec.steps[_step.clamp(0, spec.steps.length - 1)];
    if (step.progress) return _progressFooter(context, spec);
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 11, 16, 13),
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: a7.line)),
        color: a7.panel,
      ),
      child: Row(
        children: [
          if (_step > 0) ...[
            _outlineBtn(context, '上一步', () => setState(() => _step--)),
            const SizedBox(width: 10),
          ],
          Expanded(child: _primaryBtn(context, spec, () => _advance(spec))),
        ],
      ),
    );
  }

  Widget _progressFooter(BuildContext context, WizardSpec spec) {
    final a7 = context.a7;
    final st = context.watch<AppState>();
    final taskId = _values.get('__task') ?? '';
    final task = taskId.isEmpty ? null : st.taskById(taskId);
    final terminal = task == null ||
        task.state == TaskState.done ||
        task.state == TaskState.failed ||
        task.state == TaskState.cancelled;
    if (terminal &&
        taskId.isNotEmpty &&
        _values.get('__completedTask') != taskId) {
      _values.setValue('__completedTask', taskId);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final resultIndex = spec.steps.indexWhere((item) => item.result);
        if (resultIndex < 0) return;
        setState(() {
          if (task?.state == TaskState.done) {
            _values.setValue('__result', _describeResult(task!));
            _values.setValue('__failed', '0');
            _values.setValue('__cancelled', '0');
          } else if (task?.state == TaskState.cancelled) {
            _values.setValue('__result', '任务已取消，未继续处理剩余文件');
            _values.setValue('__failed', '0');
            _values.setValue('__cancelled', '1');
          } else {
            _values.setValue('__failed', '1');
            _values.setValue('__result', task?.why ?? '任务失败');
          }
          _step = resultIndex;
          _minimized = false;
        });
      });
    }
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 11, 16, 13),
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: a7.line)),
        color: a7.panel,
      ),
      child: Row(
        children: [
          Expanded(
            child: _outlineBtn(
              context,
              task?.state == TaskState.paused
                  ? '继续任务'
                  : (task?.supportsPause == false ? '暂不支持暂停' : '暂停任务'),
              terminal || !task.supportsPause
                  ? () {}
                  : () => st.toggleTask(taskId),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            flex: 2,
            child: _dangerBtn(
              context,
              terminal ? '任务已结束' : (spec.name == '专业归档' ? '取消入库' : '取消压缩'),
              terminal ? null : () => _confirmAndCancel(context, spec, taskId),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _confirmAndCancel(
    BuildContext context,
    WizardSpec spec,
    String taskId,
  ) async {
    final st = context.read<AppState>();
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('取消当前任务？'),
        content: Text(
          '将终止“${spec.name}”的真实归档进程。'
          '已经写入的临时或半成品会按任务类型清理，剩余文件不再处理。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('继续运行'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: context.a7.red),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('取消任务'),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      await st.cancelTask(taskId);
    }
  }

  Widget _dangerBtn(
    BuildContext context,
    String label,
    VoidCallback? onTap,
  ) {
    final a7 = context.a7;
    return Material(
      color: onTap == null ? a7.panel3 : a7.red,
      borderRadius: BorderRadius.circular(8),
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: onTap,
        child: Container(
          height: 36,
          alignment: Alignment.center,
          child: Text(
            label,
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
              color: onTap == null ? a7.t4 : Colors.white,
              fontFamily: 'Inter',
            ),
          ),
        ),
      ),
    );
  }

  Widget _primaryBtn(
      BuildContext context, WizardSpec spec, VoidCallback onTap) {
    final a7 = context.a7;
    final step = spec.steps[_step.clamp(0, spec.steps.length - 1)];
    final isLast = _step >= spec.steps.length - 1;
    final failed = step.result && _values.get('__failed') == '1';
    final cancelled = step.result && _values.get('__cancelled') == '1';
    final label = _isUnavailable(step) || failed || cancelled
        ? '关闭'
        : (step.result ? '完成' : (step.next ?? (isLast ? '完成' : '下一步')));

    return Material(
      color: a7.brand,
      borderRadius: BorderRadius.circular(8),
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: onTap,
        child: Container(
          height: 36,
          alignment: Alignment.center,
          child: Text(
            label,
            style: const TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
              color: Colors.white,
              fontFamily: 'Inter',
            ),
          ),
        ),
      ),
    );
  }

  Widget _outlineBtn(BuildContext context, String label, VoidCallback onTap) {
    final a7 = context.a7;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: onTap,
        child: Container(
          height: 36,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: a7.line),
          ),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
              color: a7.t2,
              fontFamily: 'Inter',
            ),
          ),
        ),
      ),
    );
  }

  /// 当前步骤是否处于「功能未开放」的降级态。
  bool _isUnavailable(WizardStep step) {
    if (step.unavailable) return true;
    final when = step.unavailableWhen;
    return when != null && when(_values);
  }

  void _advance(WizardSpec spec) {
    final st = context.read<AppState>();
    final step = spec.steps[_step.clamp(0, spec.steps.length - 1)];

    if (step.canAdvance?.call(_values) == false) {
      st.showToast(step.blockedHint?.call(_values) ?? '请先完成当前步骤');
      return;
    }

    // 结果步骤 → 关闭向导并落任务
    if (step.result) {
      st.closeWizard();
      // 「功能未开放」说明页不是一次成功执行，不能提示「完成」
      if (!_isUnavailable(step)) st.showToast('${spec.name} 完成');
      return;
    }

    // 进度步骤：任务已在进入该步骤时启动，这里只等待完成
    if (step.progress) {
      return;
    }

    // 确认步骤 → 立即启动真实任务，并推进到进度步骤
    if (step.confirm) {
      if (step.onConfirm != null) {
        unawaited(_runConfirmedStep(spec, step));
      } else {
        _startRealTask(spec);
      }
      return;
    }

    // 普通步骤 → 先把需要落地的表单值写进状态，再前进
    step.onAdvance?.call(context, _values);
    if (_step < spec.steps.length - 1) {
      setState(() => _step++);
    } else {
      st.closeWizard();
    }
  }

  Future<void> _runConfirmedStep(WizardSpec spec, WizardStep step) async {
    if (_values.get('__starting') == '1') return;
    _values.setValue('__starting', '1');
    try {
      await step.onConfirm!(context, _values);
      final progressIndex = spec.steps.indexWhere((item) => item.progress);
      if (mounted &&
          progressIndex >= 0 &&
          (_values.get('__task') ?? '').isNotEmpty) {
        setState(() => _step = progressIndex);
      }
    } catch (error) {
      if (!mounted) return;
      _values.setValue('__failed', '1');
      _values.setValue('__result', '$error');
      final resultIndex = spec.steps.indexWhere((item) => item.result);
      if (resultIndex >= 0) setState(() => _step = resultIndex);
    } finally {
      _values.setValue('__starting', '0');
    }
  }

  /// 启动真实任务，并把向导推进到进度步骤。
  Future<void> _startRealTask(WizardSpec spec) async {
    final st = context.read<AppState>();

    final src = _values.get('f') ?? '';
    final paths = _values.paths('f');
    final out = _values.get('out') ?? '';
    final fmtRaw = (_values.get('fmt') ?? '7z').split('·').first.trim();
    final fmt = _normalizeFormat(fmtRaw);
    final lvl = (_values.range('lvl') ?? 6).round();

    // 压缩输入集合：优先多选路径，退化为单值
    final sources = paths.isNotEmpty
        ? paths
        : (src.isNotEmpty ? <String>[src] : const <String>[]);

    // 归档名：用户输入优先，其次按源文件名生成，最后回退日期名
    final inputName = (_values.get('arcname') ?? '').trim();
    final fallbackName = A7WizardBlocks.suggestArchiveName(_values);
    final archiveName = _sanitizeArchiveName(
      inputName.isNotEmpty ? inputName : fallbackName,
    );
    final outDir = out.isNotEmpty
        ? out
        : (sources.isNotEmpty ? A7WizardHost._parentDir(sources.first) : '');
    final archivePath = A7WizardHost.resolveArchivePath(
      sources: sources,
      out: out,
      archiveName: archiveName,
      format: fmt,
    );

    // 加密选项：没有密码时后端会拒绝加密，这里同步降级并如实反馈
    final wantsEncryptContent = _values.checkOr('adv', 0, false);
    final wantsEncryptNames = _values.checkOr('adv', 1, false);
    final password = _values.get('pw') ?? '';
    final hasPassword = password.isNotEmpty;
    final encryptContent = wantsEncryptContent && hasPassword;
    final encryptNames = wantsEncryptNames && hasPassword;
    if ((wantsEncryptContent || wantsEncryptNames) && !hasPassword) {
      st.showToast('已勾选加密，请先填写密码');
      return;
    }

    final volumeSize = resolveWizardVolumeSize(spec.name, _values);

    // ── 组装真实执行参数 ──────────────────────────────────────
    String? op, source, output;
    final isCompress = spec.name == '新建压缩包' || spec.name == '分卷压缩';
    final isExtract = spec.name == '解压缩包' ||
        // 合并分卷：7-Zip 解压首个分卷时会自动拼接同目录其余分卷。
        spec.name == '合并分卷';
    final isRepair = spec.name == '修复压缩包';
    // 批量解压：多个归档逐个解压到各自子目录，结果汇总
    final isBatchExtract = spec.name == '批量解压';

    if (isCompress && sources.isNotEmpty) {
      op = 'compress';
      source = sources.first;
      output = archivePath;
    } else if (isBatchExtract && sources.isNotEmpty) {
      op = 'extractBatch';
      source = sources.first;
      output = outDir.isEmpty ? A7WizardHost._parentDir(sources.first) : outDir;
    } else if (isExtract && sources.isNotEmpty) {
      op = 'extract';
      source = sources.first;
      output = outDir.isEmpty ? A7WizardHost._parentDir(sources.first) : outDir;
    } else if (isRepair && sources.isNotEmpty) {
      op = 'repair';
      source = sources.first;
      output = out.isEmpty ? './recovered' : out;
    } else if (sources.isNotEmpty) {
      op = 'test';
      source = sources.first;
      output = out;
    } else {
      st.showToast('请先选择要处理的文件');
      return;
    }

    // 目标已存在且损坏（上次压缩被中断的残留）：7-Zip 会尝试
    // “更新”它并报出难懂错误。先让用户明确选择，绝不静默覆盖。
    if (op == 'compress' &&
        await File(archivePath).exists() &&
        await st.service.isCorruptArchive(archivePath)) {
      if (!mounted) return;
      final overwrite = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (ctx) => AlertDialog(
          title: const Text('目标归档已损坏'),
          content: Text(
            '$archivePath\n\n'
            '该文件不是有效归档，可能是上次压缩被中断留下的残留。'
            '继续压缩需要先处理它。\n\n'
            '「覆盖重建」会把损坏文件移入回收站（可恢复），然后重新创建归档。',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消压缩'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('覆盖重建'),
            ),
          ],
        ),
      );
      if (overwrite != true) {
        st.showToast('已取消压缩，未改动损坏文件');
        return;
      }
      final moved = await st.moveToTrash([archivePath]);
      if (moved == 0) {
        st.showToast('无法移走损坏文件，已取消压缩');
        return;
      }
      st.showToast('损坏文件已移入回收站');
    }

    // 密码：优先用户输入，否则从系统密钥环按归档路径自动匹配
    var realPassword = password;
    if (realPassword.isEmpty && op == 'extract' && source.isNotEmpty) {
      final found = await st.lookupVaultEntry(source);
      if (found != null && found.isNotEmpty) {
        realPassword = found;
        st.showToast('已自动从密码本填入密码');
      }
    }

    // 压缩时：若勾选「保存到密码本」，把密码存入系统密钥环
    final saveToVault = _values.checkOr('savepw', 0, false);
    if (op == 'compress' && realPassword.isNotEmpty && saveToVault) {
      final ok = await st.saveVaultEntry(output, realPassword, note: spec.name);
      if (ok) {
        st.showToast('密码已保存到系统密钥环');
      }
    }

    // 解压参数：缺失时使用规格里的默认值（保留结构 / 建独立目录）
    // 批量解压的 opt 语义不同：[0]=按归档名建文件夹，[1]=跳过已存在
    final isBatch = spec.name == '批量解压';
    final keepStructure = isBatch ? true : _values.checkOr('opt', 0, true);
    final createSubFolder = isBatch
        ? _values.checkOr('opt', 0, true)
        : _values.checkOr('opt', 1, true);
    final skipExisting = isBatch && _values.checkOr('opt', 1, true);
    final batchClassify = isBatch && _values.checkOr('opt', 2, true);
    final owIdx = A7WizardSpecs.extractPolicyOptions
        .indexOf(_values.get('ow') ?? A7WizardSpecs.extractPolicyOptions.first);
    var overwrite = switch (owIdx) {
      1 => OverwritePolicy.overwriteAll,
      2 => OverwritePolicy.skip,
      3 => OverwritePolicy.renameExtracted,
      4 => OverwritePolicy.renameExisting,
      _ => OverwritePolicy.ask,
    };

    // “询问”必须是真交互：在执行前检查目标文件，用户明确选择后才启动。
    if (isExtract && overwrite == OverwritePolicy.ask && source.isNotEmpty) {
      final targetRoot =
          output.isEmpty ? A7WizardHost._parentDir(source) : output;
      final conflicts = await st.service.extractConflicts(
        archivePath: source,
        outputDir: targetRoot,
        createSubFolder: createSubFolder,
        password: realPassword.isEmpty ? null : realPassword,
      );
      if (conflicts.isNotEmpty) {
        if (!mounted) return;
        final decision = await showDialog<OverwritePolicy>(
          context: context,
          barrierDismissible: false,
          builder: (ctx) => SimpleDialog(
            title: Text('目标中已有 ${conflicts.length} 个同名文件'),
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
                child: Text(
                  '例如：\n${conflicts.take(5).join('\n')}'
                  '${conflicts.length > 5 ? '\n…' : ''}\n\n'
                  '选择本次解压的处理方式：',
                  style: TextStyle(fontSize: 12, height: 1.5, color: ctx.a7.t2),
                ),
              ),
              SimpleDialogOption(
                onPressed: () =>
                    Navigator.pop(ctx, OverwritePolicy.renameExtracted),
                child: const Text('保留两者 · 解出的文件自动改名（推荐）'),
              ),
              SimpleDialogOption(
                onPressed: () =>
                    Navigator.pop(ctx, OverwritePolicy.renameExisting),
                child: const Text('保留两者 · 磁盘旧文件自动改名'),
              ),
              SimpleDialogOption(
                onPressed: () =>
                    Navigator.pop(ctx, OverwritePolicy.overwriteAll),
                child: const Text('覆盖全部（旧文件内容将被替换）'),
              ),
              SimpleDialogOption(
                onPressed: () => Navigator.pop(ctx, OverwritePolicy.skip),
                child: const Text('跳过已存在（保留磁盘旧文件）'),
              ),
              SimpleDialogOption(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('取消解压'),
              ),
            ],
          ),
        );
        if (decision == null) {
          st.showToast('已取消解压');
          return;
        }
        overwrite = decision;
      }
    }

    if (isExtract && source.isNotEmpty) {
      final security = await const ArchiveSecurityScanner().scan(
        st.service,
        source,
        password: realPassword.isEmpty ? null : realPassword,
      );
      if (security.blocking) {
        if (!mounted) return;
        final proceed = await showDialog<bool>(
          context: context,
          barrierDismissible: false,
          builder: (ctx) => AlertDialog(
            title: const Text('安全扫描发现高风险'),
            content: Text(
              '${security.findings.where((f) => f.severity == SecuritySeverity.danger).map((f) => '${f.label}：${f.detail}').join('\n\n')}\n\n'
              '继续解压可能覆盖文件或执行恶意内容。是否仍要继续？',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('取消解压'),
              ),
              FilledButton(
                style: FilledButton.styleFrom(
                  backgroundColor: ctx.a7.red,
                ),
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('仍要继续'),
              ),
            ],
          ),
        );
        if (proceed != true) {
          st.showToast('已因安全风险取消解压');
          return;
        }
      }
    }

    // 复合 TAR 选项：同名顶层条目策略与剥离目录层数。
    final tarNameConflict = _values.get('tarname') == '自动改名 · 同名加 (2)'
        ? TarNameConflictPolicy.autoRename
        : TarNameConflictPolicy.reject;
    final stripComponents =
        int.tryParse((_values.get('strip') ?? '').trim()) ?? 0;

    // 前面已有 await；读主题色前确认仍挂载，避免卸载后访问 context。
    if (!mounted) return;
    final brandColor = context.a7.brand;

    // 输入总字节数（用于展示压缩比）
    final inputBytes = await _sumSizes(sources);

    final task = st.addTask(
      name: _taskName(spec),
      sub: op == 'compress' ? '正在压缩' : (op == 'extract' ? '正在解压' : '正在处理'),
      color: brandColor,
      total: sources.length,
      silent: true,
      op: op,
      source: source,
      output: output,
      format: fmt,
      level: lvl,
      password: realPassword.isEmpty ? null : realPassword,
      sources: sources,
      encryptContent: encryptContent,
      encryptNames: encryptNames,
      volumeSize: volumeSize,
      threads: st.compressionThreads == 0 ? null : st.compressionThreads,
      preservePosixMeta: op == 'compress' &&
          (Platform.isLinux || Platform.isMacOS) &&
          _values.checkOr('adv', 3, st.defaultPosixMeta),
      keepStructure: keepStructure,
      createSubFolder: createSubFolder,
      skipExisting: skipExisting,
      batchClassify: batchClassify,
      overwrite: overwrite,
      tarNameConflict: tarNameConflict,
      stripComponents: stripComponents,
      inputBytes: inputBytes,
    );

    // 记录任务 id，进度页据此绑定真实状态
    _values.setValue('__task', task.id);
    _values.setValue('__result', '');
    _values.setValue('__failed', '0');
    _values.setValue('__cancelled', '0');

    // 推进到进度步骤
    final progressIndex = spec.steps.indexWhere((s) => s.progress);
    setState(() {
      _step = progressIndex >= 0 ? progressIndex : (_step + 1);
    });

    // 交由状态层统一执行（有真实参数 → 调后端）
    st.runTask(task, onDone: (t) {
      if (!mounted) return;
      if (t.state == TaskState.done) {
        st.showToast('${spec.name} 完成');
        _values.setValue('__result', _describeResult(t));
        _values.setValue('__failed', '0');
        final resultIndex = spec.steps.indexWhere((s) => s.result);
        if (resultIndex >= 0) {
          setState(() {
            _step = resultIndex;
            _minimized = false;
          });
        }
      } else if (t.state == TaskState.cancelled) {
        _values.setValue('__cancelled', '1');
        _values.setValue('__failed', '0');
        _values.setValue('__result', '任务已取消，未继续处理剩余文件');
        st.showToast('${spec.name} 已取消');
        final resultIndex = spec.steps.indexWhere((s) => s.result);
        if (resultIndex >= 0) {
          setState(() {
            _step = resultIndex;
            _minimized = false;
          });
        }
      } else {
        _values.setValue('__failed', '1');
        _values.setValue(
          '__result',
          t.why.isEmpty ? '${spec.name} 失败' : t.why,
        );
        st.showToast(t.why.isEmpty ? '${spec.name} 失败' : t.why);
        final resultIndex = spec.steps.indexWhere((s) => s.result);
        if (resultIndex >= 0) {
          setState(() {
            _step = resultIndex;
            _minimized = false;
          });
        }
      }
    });
  }

  /// 把归档格式规范化为 7-Zip 支持的格式名。
  static String _normalizeFormat(String raw) {
    final base = raw.toLowerCase().trim().split(' ').first;
    const alias = <String, String>{
      'zip': 'zip',
      '7z': '7z',
      'tar': 'tar',
      'tar.gz': 'tar.gz',
      'tar.bz2': 'tar.bz2',
      'tar.xz': 'tar.xz',
      'tar.zst': 'tar.zst',
      'tgz': 'tar.gz',
      'tbz2': 'tar.bz2',
      'txz': 'tar.xz',
      'gzip': 'gzip',
      'xz': 'xz',
      'zstd': 'zstd',
      'bzip2': 'bzip2',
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
    return alias[base] ?? base;
  }

  /// 累加一组路径的字节数（文件取自身大小，目录递归统计）。
  static Future<int> _sumSizes(List<String> paths) async {
    var total = 0;
    for (final p in paths) {
      final s = await FileProbeFactory.instance.size(p);
      if (s > 0) {
        total += s;
      } else {
        final r = await DirReaderFactory.instance.list(p);
        total += r.fold<int>(0, (a, e) => a + e.size);
      }
    }
    return total;
  }

  /// 生成真实结果描述（按操作类型给出有意义的指标）。
  ///
  /// 只有压缩才有「原始 → 归档 → 节省率」；解压输出的是目录，
  /// 不能套用压缩比，否则会显示成 100%。
  String _describeResult(ArcTask t) {
    final parts = <String>[];
    final path = t.resultPath ?? '';
    final leaf = path.isEmpty ? '' : path.replaceAll('\\', '/').split('/').last;

    switch (t.op) {
      case 'compress':
        final packed = t.resultBytes ?? 0;
        final original = t.inputBytes;
        if (leaf.isNotEmpty) parts.add('输出 $leaf');
        if (original > 0 && packed > 0) {
          parts.add(
            '${AppStateBytes.format(original)} → ${AppStateBytes.format(packed)}',
          );
        } else if (packed > 0) {
          parts.add('归档 ${AppStateBytes.format(packed)}');
        }
        if (t.resultRatio != null) {
          parts.add(formatVolumeChange(t.resultRatio!));
        }
      case 'extract':
        if (leaf.isNotEmpty) parts.add('解压到 $leaf');
      case 'extractBatch':
        if (t.resultNote != null && t.resultNote!.isNotEmpty) {
          parts.add(t.resultNote!);
        } else if (leaf.isNotEmpty) {
          parts.add('解压到 $leaf');
        }
      case 'test':
        parts.add('校验通过');
      case 'repair':
        if (t.resultNote != null && t.resultNote!.isNotEmpty) {
          parts.add(t.resultNote!);
        }
      default:
        if (leaf.isNotEmpty) parts.add('输出 $leaf');
    }
    parts.add('用时 ${t.why.replaceFirst('用时 ', '')}');
    return parts.join(' · ');
  }

  /// 把归档名规范为安全的文件名：去掉路径分隔符与非法字符，
  /// 并剥掉用户误填的归档扩展名（避免出现 `备份.7z.7z`）。
  static String _sanitizeArchiveName(String raw) {
    var name = raw.trim();
    if (name.isEmpty) return '归档';
    name = name.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
    name = name.replaceFirst(
      RegExp(
        r'\.(7z|zip|tar|gz|tgz|bz2|xz|zst|lzma|iso|cab|lzh|arj|cpio|rpm|deb|wim|z)$',
        caseSensitive: false,
      ),
      '',
    );
    name = name.trim();
    return name.isEmpty ? '归档' : name;
  }

  /// 任务名（显示在任务中心与通知里），使用真实源文件名与归档名。
  String _taskName(WizardSpec spec) {
    final paths = _values.paths('f');
    String baseName(String p) {
      final norm = p.replaceAll('\\', '/');
      final i = norm.lastIndexOf('/');
      return i < 0 ? norm : norm.substring(i + 1);
    }

    switch (spec.name) {
      case '新建压缩包':
      case '分卷压缩':
        final typed = (_values.get('arcname') ?? '').trim();
        final base = _sanitizeArchiveName(
          typed.isNotEmpty ? typed : A7WizardBlocks.suggestArchiveName(_values),
        );
        final fmt = _normalizeFormat(
          (_values.get('fmt') ?? '7z').split('·').first.trim(),
        );
        return '$base.$fmt';
      case '批量解压':
        return '批量解压 ${paths.length} 个归档';
      case '解压缩包':
      case '合并分卷':
      case '修复压缩包':
        return paths.isNotEmpty ? baseName(paths.first) : spec.name;
      default:
        return spec.name;
    }
  }
}

/// 根据工具类型解析真实分卷大小。
///
/// “分卷压缩”工具的 `vol` 始终生效；普通压缩只有勾选高级选项后生效。
int? resolveWizardVolumeSize(String tool, WizardValues values) {
  final enabled = tool == '分卷压缩' || values.checkOr('adv', 2, false);
  return enabled ? _WizardVolumeParser.parse(values.get('vol')) : null;
}

class _WizardVolumeParser {
  static int? parse(String? label) {
    if (label == null || label.isEmpty) return null;
    final m = RegExp(r'(\d+)\s*(MB|GB)').firstMatch(label.toUpperCase());
    if (m == null) return null;
    final n = int.tryParse(m.group(1) ?? '') ?? 0;
    if (n <= 0) return null;
    return m.group(2) == 'GB' ? n * 1024 : n;
  }
}
