import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/picker/file_picker.dart';
import '../../core/state/app_state.dart';
import '../../core/theme/theme_extension.dart';
import '../../core/theme/tokens.dart';
import '../icons/a7_icons.dart';
import '../widgets/controls.dart';
import '../widgets/file_picker_dialog.dart';
import './wizard_spec.dart';

class A7Field {
  final BuildContext context;
  final WizardValues values;
  final SetStateCallback onChanged;

  const A7Field({
    required this.context,
    required this.values,
    required this.onChanged,
  });

  // ── pick：文件选择 ──────────────────────────────────────────
  /// 文件/目录选择框。
  ///
  /// [multi] 为 true 时进入多选模式；[extensions] 为 null 表示**不过滤**
  /// （压缩源文件需要能选任意类型），传 [archiveExtensions] 则只列归档。
  /// [allowDirectory] 为 true 时允许把当前目录本身作为选择结果。
  Widget pick(
    String id,
    String label, {
    bool multi = false,
    List<String>? extensions,
    bool allowDirectory = false,
    String? hint,
  }) {
    final a7 = context.a7;
    final picked = values.paths(id);
    final isMulti = multi && picked.length > 1;
    final current =
        picked.isNotEmpty ? picked.first : (values.path(id) ?? values.get(id));

    final display = current == null || current.isEmpty
        ? (hint ?? '点击选择文件，或拖拽到此处')
        : isMulti
            ? '$current 等 ${picked.length} 项'
            : current;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _label(label),
        const SizedBox(height: 7),
        InkWell(
          onTap: () => _pickFile(
            id,
            multi: multi,
            extensions: extensions,
            allowDirectory: allowDirectory,
          ),
          borderRadius: A7Radius.mB,
          child: Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 18),
            decoration: BoxDecoration(
              borderRadius: A7Radius.mB,
              border: Border.all(color: a7.line, style: BorderStyle.solid),
              color: a7.panel2,
            ),
            child: Column(
              children: [
                A7Icon(A7Icons.upload, size: 20, color: a7.brand),
                const SizedBox(height: 9),
                Text(
                  display,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color:
                        current != null && current.isNotEmpty ? a7.t1 : a7.t2,
                    fontFamily: 'Inter',
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  isMulti
                      ? '已选 ${picked.length} 项，可继续追加'
                      : (multi
                          ? '可多选；可点「选当前文件夹」加入整个目录'
                          : (extensions == null
                              ? '支持任意文件类型，也可选择整个文件夹'
                              : '仅显示归档文件（ZIP · 7Z · RAR · TAR 等）')),
                  style: TextStyle(
                      fontSize: 11, color: a7.t4, fontFamily: 'Inter'),
                ),
              ],
            ),
          ),
        ),
        // 已选清单：逐条移除 + 清空。追加式多选必须可逆，
        // 否则选错一个文件只能整组重选。
        if (picked.isNotEmpty) ...[
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: Text(
                  '已选 ${picked.length} 项',
                  style: TextStyle(
                      fontSize: 11, color: a7.t3, fontFamily: 'Inter'),
                ),
              ),
              TextButton(
                onPressed: () {
                  values.setPaths(id, []);
                  values.setValue(id, '');
                  onChanged();
                },
                child: Text(
                  '清空',
                  style: TextStyle(fontSize: 11, color: a7.brand),
                ),
              ),
            ],
          ),
          const SizedBox(height: 2),
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 180),
            child: ListView(
              shrinkWrap: true,
              children: [
                for (final pth in picked)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: Row(
                      children: [
                        A7Icon(A7Icons.file, size: 11, color: a7.t3),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            pth,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                                fontSize: 11,
                                color: a7.t2,
                                fontFamily: 'Inter'),
                          ),
                        ),
                        A7IconButton(
                          icon: A7Icons.x,
                          size: 18,
                          tooltip: '移除该文件',
                          onTap: () {
                            final rest = picked.where((e) => e != pth).toList();
                            values.setPaths(id, rest);
                            values.setValue(id, rest.isEmpty ? '' : rest.first);
                            onChanged();
                          },
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        ],
      ],
    );
  }

  /// 打开真实文件选择器。
  ///
  /// 统一走**应用内**选择器：[A7FilePickerDialog]。
  ///
  /// 为什么不使用系统原生对话框：GNOME 下的 `GtkFileChooserNative`
  /// 会**另开一个独立顶层窗口**（与应用窗口并列，而非应用内浮层），
  /// 导致一次操作弹出两个窗口，且配色与本应用完全割裂。
  /// 应用内选择器直接读取真实文件系统（桌面端走 `dart:io`），
  /// 路径完全可用，视觉与交互也与应用统一。
  ///
  /// 鸿蒙端仍使用 ArkTS `DocumentViewPicker`（系统沙箱要求）。
  Future<void> _pickFile(
    String id, {
    bool multi = false,
    List<String>? extensions,
    bool allowDirectory = false,
  }) async {
    final picked = await A7FilePickerDialog.show(
      context,
      title: multi ? '选择文件（可多选）' : '选择文件',
      mode: multi ? PickerMode.multiple : PickerMode.file,
      extensions: extensions ?? const [],
      allowDirectory: allowDirectory,
    );
    if (picked.isEmpty) return;

    final paths = picked.map((e) => e.path).where((p) => p.isNotEmpty).toList();
    if (paths.isEmpty) return;

    // 多选时累加（允许分多次挑选），单选直接覆盖
    final merged = <String>[
      if (multi) ...values.paths(id).where((p) => !paths.contains(p)),
      ...paths,
    ];

    values.setValue(id, merged.first);
    values.setPaths(id, merged);
    onChanged();
  }

  /// 归档类文件的扩展名过滤器。
  static const List<String> archiveExtensions = [
    'zip',
    '7z',
    'rar',
    'tar',
    'gz',
    'tgz',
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
  ];

  // ── select：下拉选择 ────────────────────────────────────────
  Widget select(
    String id,
    String label,
    List<String> options,
    String initial, {
    void Function(String value)? onSelected,
  }) {
    final a7 = context.a7;
    final current = values.get(id) ?? initial;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _label(label),
        const SizedBox(height: 7),
        Container(
          height: 34,
          padding: const EdgeInsets.symmetric(horizontal: 11),
          decoration: BoxDecoration(
            color: a7.panel2,
            borderRadius: A7Radius.sB,
            border: Border.all(color: a7.line),
          ),
          child: DropdownButtonHideUnderline(
            child: DropdownButton<String>(
              value: options.contains(current) ? current : options.first,
              isExpanded: true,
              dropdownColor: a7.panel,
              borderRadius: A7Radius.sB,
              icon: A7Icon(A7Icons.down, size: 13, color: a7.t3),
              style:
                  TextStyle(fontSize: 12.5, color: a7.t1, fontFamily: 'Inter'),
              items: [
                for (final o in options)
                  DropdownMenuItem(
                    value: o,
                    child:
                        Text(o, style: TextStyle(fontSize: 12.5, color: a7.t1)),
                  ),
              ],
              onChanged: (v) {
                if (v == null) return;
                values.setValue(id, v);
                onSelected?.call(v);
                onChanged();
              },
            ),
          ),
        ),
      ],
    );
  }

  // ── text：文本输入 ──────────────────────────────────────────
  Widget text(String id, String label, String placeholder, {String? initial}) {
    final a7 = context.a7;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _label(label),
        const SizedBox(height: 7),
        Container(
          height: 34,
          padding: const EdgeInsets.symmetric(horizontal: 11),
          decoration: BoxDecoration(
            color: a7.panel2,
            borderRadius: A7Radius.sB,
            border: Border.all(color: a7.line),
          ),
          alignment: Alignment.centerLeft,
          child: _A7ValueField(
            id: id,
            values: values,
            initial: initial ?? '',
            obscure: false,
            placeholder: placeholder,
          ),
        ),
      ],
    );
  }

  /// 密码输入：值仍进入 WizardValues，但屏幕上不以明文显示。
  Widget secret(String id, String label, String placeholder) {
    final a7 = context.a7;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _label(label),
        const SizedBox(height: 7),
        Container(
          height: 34,
          padding: const EdgeInsets.symmetric(horizontal: 11),
          decoration: BoxDecoration(
            color: a7.panel2,
            borderRadius: A7Radius.sB,
            border: Border.all(color: a7.line),
          ),
          alignment: Alignment.centerLeft,
          child: _A7ValueField(
            id: id,
            values: values,
            initial: '',
            obscure: true,
            placeholder: placeholder,
          ),
        ),
      ],
    );
  }

  // ── vaultLookup：从系统密钥环查找密码 ────────────────────────
  ///
  /// [pwId] 是密码字段的 id；[target] 是归档路径（用于匹配已保存的密码）。
  Widget vaultLookup(String pwId, String? target) {
    final a7 = context.a7;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            A7Icon(A7Icons.key, size: 13, color: a7.violet),
            const SizedBox(width: 7),
            Expanded(
              child: Text(
                '从密码本查找',
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                  color: a7.t2,
                  fontFamily: 'Inter',
                ),
              ),
            ),
            A7ToolButton(
              label: '查找',
              icon: A7Icons.search,
              onTap: () => _lookupVault(pwId, target),
            ),
          ],
        ),
        const SizedBox(height: 6),
        Text(
          '已保存的密码存放在系统密钥环中，解压加密归档时可一键填入',
          style: TextStyle(fontSize: 10.5, color: a7.t4, fontFamily: 'Inter'),
        ),
      ],
    );
  }

  /// 从系统密钥环查找并填入密码。
  Future<void> _lookupVault(String pwId, String? target) async {
    final st = context.read<AppState>();

    if (!st.vaultAvailable) {
      st.showToast('系统密钥环不可用');
      return;
    }

    await st.refreshVault();
    final entries = st.vaultEntries;
    if (entries.isEmpty) {
      st.showToast('密码本为空');
      return;
    }

    // 优先精确匹配归档路径，其次取第一条
    String? found;
    if (target != null && target.isNotEmpty) {
      for (final e in entries) {
        if (e.target == target || e.displayName == target.split('/').last) {
          found = e.password;
          break;
        }
      }
    }
    found ??= entries.first.password;

    if (found.isEmpty) {
      st.showToast('未找到匹配的密码');
      return;
    }

    values.setValue(pwId, found);
    onChanged();
    st.showToast('已填入密码');
  }

  // ── path：路径输入（带目录选择按钮）──────────────────────────
  ///
  /// 用于「输出目录」「根目录」等需要选目录的场景。
  /// [mode] 决定选的是目录还是文件。
  Widget path(String id, String label, String placeholder, {String? initial}) {
    final a7 = context.a7;
    final current = values.get(id) ?? initial ?? '';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _label(label),
        const SizedBox(height: 7),
        Row(
          children: [
            Expanded(
              child: Container(
                height: 34,
                padding: const EdgeInsets.symmetric(horizontal: 11),
                decoration: BoxDecoration(
                  color: a7.panel2,
                  borderRadius: A7Radius.sB,
                  border: Border.all(color: a7.line),
                ),
                alignment: Alignment.centerLeft,
                child: TextFormField(
                  key: ValueKey('path-$id-$current'),
                  initialValue: current,
                  style: TextStyle(
                    fontSize: 12.5,
                    color: a7.t1,
                    fontFamily: 'Inter',
                  ),
                  cursorColor: a7.brand,
                  decoration: InputDecoration(
                    isDense: true,
                    border: InputBorder.none,
                    contentPadding: EdgeInsets.zero,
                    hintText: placeholder,
                    hintStyle: TextStyle(
                      fontSize: 12.5,
                      color: a7.t4,
                      fontFamily: 'Inter',
                    ),
                  ),
                  onChanged: (v) => values.setValue(id, v),
                ),
              ),
            ),
            const SizedBox(width: 8),
            A7ToolButton(
              label: '浏览',
              icon: A7Icons.folderopen,
              onTap: () => _pickDirectory(id),
            ),
          ],
        ),
      ],
    );
  }

  /// 选择目录并写回字段。
  ///
  /// 与 [_pickFile] 一致，统一使用应用内选择器，避免弹出独立系统窗口。
  Future<void> _pickDirectory(String id) async {
    final picked = await A7FilePickerDialog.show(
      context,
      mode: PickerMode.directory,
      title: '选择目录',
    );
    if (picked.isEmpty) return;
    final p = picked.first.path;
    if (p.isEmpty) return;

    values.setValue(id, p);
    onChanged();
  }

  // ── seg：分段选择 ───────────────────────────────────────────
  Widget seg(String id, String label, List<String> options, int def,
      {bool wide = false}) {
    final a7 = context.a7;
    final cur = values.segment(id) ?? def;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _label(label),
        const SizedBox(height: 7),
        Container(
          padding: const EdgeInsets.all(3),
          decoration: BoxDecoration(
            color: a7.panel2,
            borderRadius: A7Radius.sB,
            border: Border.all(color: a7.line),
          ),
          child: Row(
            children: [
              for (var i = 0; i < options.length; i++)
                Expanded(
                  child: GestureDetector(
                    onTap: () {
                      values.setSegment(id, i);
                      onChanged();
                    },
                    child: Container(
                      height: 26,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: i == cur ? a7.brand : Colors.transparent,
                        borderRadius: A7Radius.xsB,
                      ),
                      child: Text(
                        options[i],
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                          fontFamily: 'Inter',
                          color: i == cur ? Colors.white : a7.t2,
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }

  // ── range：滑块 ─────────────────────────────────────────────
  Widget range(
      String id, String label, int min, int max, int initial, String unit) {
    final a7 = context.a7;
    final cur = (values.range(id) ?? initial.toDouble()).round();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _label(label),
        const SizedBox(height: 4),
        Row(
          children: [
            Expanded(
              child: SliderTheme(
                data: SliderTheme.of(context).copyWith(
                  trackHeight: 4,
                  thumbShape:
                      const RoundSliderThumbShape(enabledThumbRadius: 8),
                  overlayShape:
                      const RoundSliderOverlayShape(overlayRadius: 16),
                  activeTrackColor: a7.brand,
                  inactiveTrackColor: a7.line,
                  thumbColor: a7.brand,
                  overlayColor: a7.softStrong,
                ),
                child: Slider(
                  value: cur.toDouble().clamp(min.toDouble(), max.toDouble()),
                  min: min.toDouble(),
                  max: max.toDouble(),
                  onChanged: (v) {
                    values.setRange(id, v);
                    onChanged();
                  },
                ),
              ),
            ),
            Container(
              width: 48,
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: a7.panel2,
                borderRadius: A7Radius.xsB,
                border: Border.all(color: a7.line),
              ),
              child: Text(
                '$cur$unit',
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                  color: a7.t1,
                  fontFamily: 'JetBrains Mono',
                  fontFamilyFallback: const ['Menlo', 'Consolas', 'monospace'],
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }

  // ── checks：多选列表 ────────────────────────────────────────
  Widget checks(String id, String label, List<(String, String, bool)> items) {
    final a7 = context.a7;
    // 用声明里的默认值初始化，保证「默认勾选」真的生效
    final state = values.checksWithDefaults(
      id,
      items.map((e) => e.$3).toList(),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _label(label),
        const SizedBox(height: 7),
        for (var i = 0; i < items.length; i++)
          InkWell(
            onTap: () {
              final on = i < state.length && state[i];
              values.setCheck(id, i, !on);
              onChanged();
            },
            borderRadius: A7Radius.sB,
            child: Container(
              margin: const EdgeInsets.only(bottom: 6),
              padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
              decoration: BoxDecoration(
                borderRadius: A7Radius.sB,
                border: Border.all(color: a7.line),
                color: (i < state.length && state[i]) ? a7.soft : a7.panel2,
              ),
              child: Row(
                children: [
                  Container(
                    width: 16,
                    height: 16,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(4),
                      color: (i < state.length && state[i])
                          ? a7.brand
                          : Colors.transparent,
                      border: Border.all(
                        color:
                            (i < state.length && state[i]) ? a7.brand : a7.line,
                      ),
                    ),
                    child: (i < state.length && state[i])
                        ? const A7Icon(A7Icons.check,
                            size: 11, color: Colors.white)
                        : null,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          items[i].$1,
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: a7.t1,
                            fontFamily: 'Inter',
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          items[i].$2,
                          style: TextStyle(
                            fontSize: 10.5,
                            color: a7.t3,
                            fontFamily: 'Inter',
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }

  // ── note：提示 ──────────────────────────────────────────────
  Widget note(String text, {Color? tone, String icon = 'info'}) {
    final a7 = context.a7;
    final c = tone ?? a7.brand;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
      decoration: BoxDecoration(
        color: c.withValues(alpha: 0.09),
        borderRadius: A7Radius.sB,
        border: Border.all(color: c.withValues(alpha: 0.25)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          A7Icon(icon, size: 14, color: c),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              style: TextStyle(
                fontSize: 11.5,
                height: 1.55,
                color: a7.t2,
                fontFamily: 'Inter',
              ),
            ),
          ),
        ],
      ),
    );
  }

  // ── summary：确认摘要 ───────────────────────────────────────
  Widget summary(List<(String, String)> rows) {
    final a7 = context.a7;
    return Container(
      decoration: BoxDecoration(
        borderRadius: A7Radius.mB,
        border: Border.all(color: a7.line),
        color: a7.panel2,
      ),
      child: Column(
        children: [
          for (var i = 0; i < rows.length; i++)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
              decoration: BoxDecoration(
                border: i < rows.length - 1
                    ? Border(bottom: BorderSide(color: a7.line2))
                    : null,
              ),
              child: Row(
                children: [
                  Expanded(
                    flex: 2,
                    child: Text(
                      rows[i].$1,
                      style: TextStyle(
                          fontSize: 11.5, color: a7.t3, fontFamily: 'Inter'),
                    ),
                  ),
                  Expanded(
                    flex: 3,
                    child: Text(
                      rows[i].$2,
                      textAlign: TextAlign.right,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: a7.t1,
                        fontFamily: 'Inter',
                      ),
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _label(String text) => Text(
        text,
        style: TextStyle(
          fontSize: 11.5,
          fontWeight: FontWeight.w600,
          color: context.a7.t2,
          fontFamily: 'Inter',
        ),
      );
}

/// 与 WizardValues 双向同步的输入框。
///
/// TextFormField.initialValue 只在首建生效：密码本查找等外部写值
/// 触发重建后输入框仍显示旧内容（"查到了却没填入"的根因）。
/// 此组件在外部值与控制器不一致时同步控制器，用户键入不受影响。
class _A7ValueField extends StatefulWidget {
  const _A7ValueField({
    required this.id,
    required this.values,
    required this.initial,
    required this.obscure,
    required this.placeholder,
  });

  final String id;
  final WizardValues values;
  final String initial;
  final bool obscure;
  final String placeholder;

  @override
  State<_A7ValueField> createState() => _A7ValueFieldState();
}

class _A7ValueFieldState extends State<_A7ValueField> {
  late final TextEditingController _controller = TextEditingController(
    text: widget.values.get(widget.id) ?? widget.initial,
  );

  @override
  void didUpdateWidget(covariant _A7ValueField oldWidget) {
    super.didUpdateWidget(oldWidget);
    final external = widget.values.get(widget.id) ?? '';
    if (external != _controller.text) {
      _controller.text = external;
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    return TextField(
      controller: _controller,
      obscureText: widget.obscure,
      style: TextStyle(fontSize: 12.5, color: a7.t1, fontFamily: 'Inter'),
      cursorColor: a7.brand,
      decoration: InputDecoration(
        isDense: true,
        border: InputBorder.none,
        contentPadding: EdgeInsets.zero,
        hintText: widget.placeholder,
        hintStyle: TextStyle(fontSize: 12.5, color: a7.t4, fontFamily: 'Inter'),
      ),
      onChanged: (v) => widget.values.setValue(widget.id, v),
    );
  }
}
