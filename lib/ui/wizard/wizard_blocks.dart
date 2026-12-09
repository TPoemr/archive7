import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../core/picker/file_picker.dart';
import '../../core/picker/file_picker_factory.dart';
import '../../core/remote/models.dart';
import '../../core/bench/benchmark.dart';
import '../../core/bench/benchmark_entry.dart';
import '../../core/picker/text_saver_entry.dart';
import '../../engine/archive_engine.dart';
import '../../engine/compression_memory_guard.dart';
import '../../engine/engine_factory.dart';
import '../../core/search/archive_search_query.dart';
import '../../core/search/archive_content_search.dart';
import '../../core/security/archive_security.dart';
import '../../core/recovery/password_recovery.dart';
import '../../core/state/app_state.dart';
import '../../core/update/version.dart';
import '../../core/state/models.dart';
import 'wizard_spec.dart';
import '../../core/theme/theme_extension.dart';
import '../../core/theme/tokens.dart';
import '../icons/a7_icons.dart';
import '../widgets/archive_entry_preview_dialog.dart';
import '../widgets/controls.dart';

class A7WizardBlocks {
  const A7WizardBlocks._();

  // ── 通用结果块 ─────────────────────────────────────────────
  /// 归档条目是否全部落在单一根目录下；是则返回根名，否则 null。
  ///
  /// 顶层散文件视为平铺；目录条目（无斜杠）作为根候选参与判断。
  static String? singleRootOf(List<ArchiveEntry> entries) {
    String? root;
    for (final e in entries) {
      final p = e.path.replaceAll('\\', '/');
      if (p.isEmpty || p == '.' || p == '..') continue;
      final seg = p.split('/').first;
      if (!e.isDirectory && !p.contains('/')) return null;
      root ??= seg;
      if (seg != root) return null;
    }
    return root;
  }

  /// 解压目标智能建议：识别套娃/散落的结构风险，给出可一键应用的
  /// 「创建独立文件夹」开关建议；加密归档无法预读时静默隐藏。
  /// 解压密码 assist：加密自动探测 + 密码本自动填入 + 诚实提示。
  static Widget extractCryptoAssist(
    BuildContext ctx,
    WizardValues v,
    VoidCallback onChanged,
  ) =>
      _ExtractCryptoAssist(values: v, onChanged: onChanged);

  static Widget extractTargetAdvice(
    BuildContext ctx,
    WizardValues v,
    VoidCallback onChanged,
  ) {
    final src = v.path('f');
    if (src == null || src.isEmpty) return const SizedBox.shrink();
    final st = ctx.read<AppState>();
    return FutureBuilder<List<ArchiveEntry>>(
      future: st.service.listInside(src),
      builder: (ctx, snap) {
        if (snap.hasError || !snap.hasData || snap.data!.isEmpty) {
          return const SizedBox.shrink();
        }
        final a7 = ctx.a7;
        final root = singleRootOf(snap.data!);
        final stem = src.split('/').last.replaceFirst(RegExp(r'\.[^.]+$'), '');
        final subOn = v.checkOr('opt', 1, true);
        String? text;
        bool? applyTo;
        if (root != null && root == stem && subOn) {
          text = '归档内容都在 «$root/» 下，与归档同名。再创建独立文件夹会'
              '变成 «$stem/$root/…» 套娃；建议关闭「创建独立文件夹」。';
          applyTo = false;
        } else if (root != null && root != stem && subOn) {
          text = '归档内容都在 «$root/» 下。开启独立文件夹会得到 '
              '«$stem/$root/…» 两层；关闭则直接解出 «$root/…» 一层'
              '（目标已有同名目录时会冲突，可选“保留两者”）。';
          applyTo = false;
        } else if (root == null && !subOn) {
          text = '归档没有统一根目录，关闭独立文件夹会把文件散落进目标目录；'
              '建议开启「创建独立文件夹」。';
          applyTo = true;
        }
        if (text == null) return const SizedBox.shrink();
        return Container(
          padding: const EdgeInsets.all(11),
          decoration: BoxDecoration(
            color: a7.soft,
            borderRadius: A7Radius.sB,
            border: Border.all(color: a7.line),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              A7Icon(A7Icons.gauge, size: 13, color: a7.brand),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  text,
                  style: TextStyle(
                    fontSize: 11,
                    height: 1.55,
                    color: a7.t2,
                    fontFamily: 'Inter',
                  ),
                ),
              ),
              const SizedBox(width: 8),
              TextButton(
                onPressed: () {
                  v.setCheck('opt', 1, applyTo!);
                  onChanged();
                },
                child: Text(
                  applyTo! ? '开启' : '关闭',
                  style: TextStyle(fontSize: 11.5, color: a7.brand),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  static Widget resultBlock(BuildContext context, String title, String desc) {
    final a7 = context.a7;
    return Column(
      children: [
        Container(
          width: 54,
          height: 54,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: a7.greenSoft,
          ),
          child: A7Icon(A7Icons.check, size: 26, color: a7.green),
        ),
        const SizedBox(height: 14),
        Text(
          title,
          style: TextStyle(
            fontSize: 16,
            fontWeight: FontWeight.w700,
            color: a7.t1,
            fontFamily: 'Inter',
          ),
        ),
        const SizedBox(height: 7),
        Text(
          desc,
          textAlign: TextAlign.center,
          style: TextStyle(
            fontSize: 12,
            height: 1.6,
            color: a7.t2,
            fontFamily: 'Inter',
          ),
        ),
      ],
    );
  }

  // ── 未实现功能：诚实降级 ────────────────────────────────────
  /// 明确告知该功能尚无真实后端，不展示伪造的成功结果。
  static Widget unavailableResult(
    BuildContext context, {
    required String feature,
    required String reason,
  }) {
    final a7 = context.a7;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          width: 46,
          height: 46,
          alignment: Alignment.center,
          decoration: BoxDecoration(shape: BoxShape.circle, color: a7.soft),
          child: A7Icon(A7Icons.alert, size: 22, color: a7.amber),
        ),
        const SizedBox(height: 14),
        Text(
          '$feature 尚未开放',
          style: TextStyle(
            fontSize: 16,
            fontWeight: FontWeight.w700,
            color: a7.t1,
            fontFamily: 'Inter',
          ),
        ),
        const SizedBox(height: 10),
        Text(
          reason,
          style: TextStyle(
              fontSize: 12, height: 1.6, color: a7.t2, fontFamily: 'Inter'),
        ),
      ],
    );
  }

  /// 分享优化向导的结果块：有自建服务器时真实上传并生成链接。
  static Widget remoteShareResult(BuildContext context, String? sourcePath) =>
      _RemoteShareResult(sourcePath: sourcePath);

  /// 真实执行失败的结果块。
  static Widget failureResult(
    BuildContext context, {
    required String message,
  }) {
    final a7 = context.a7;
    return Column(
      children: [
        Container(
          width: 54,
          height: 54,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: a7.red.withValues(alpha: 0.12),
          ),
          child: A7Icon(A7Icons.alert, size: 26, color: a7.red),
        ),
        const SizedBox(height: 14),
        Text(
          '操作失败',
          style: TextStyle(
            fontSize: 16,
            fontWeight: FontWeight.w700,
            color: a7.t1,
            fontFamily: 'Inter',
          ),
        ),
        const SizedBox(height: 7),
        Text(
          message,
          textAlign: TextAlign.center,
          style: TextStyle(
            fontSize: 12,
            height: 1.6,
            color: a7.t2,
            fontFamily: 'Inter',
          ),
        ),
      ],
    );
  }

  static Widget cancelledResult(
    BuildContext context, {
    required String message,
  }) {
    final a7 = context.a7;
    return Column(
      children: [
        Container(
          width: 54,
          height: 54,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: a7.soft,
          ),
          child: A7Icon(A7Icons.x, size: 24, color: a7.t2),
        ),
        const SizedBox(height: 14),
        Text(
          '任务已取消',
          style: TextStyle(
            fontSize: 16,
            fontWeight: FontWeight.w700,
            color: a7.t1,
            fontFamily: 'Inter',
          ),
        ),
        const SizedBox(height: 7),
        Text(
          message,
          textAlign: TextAlign.center,
          style: TextStyle(
            fontSize: 12,
            height: 1.6,
            color: a7.t2,
            fontFamily: 'Inter',
          ),
        ),
      ],
    );
  }

  // ── 哈希结果 ───────────────────────────────────────────────
  static Widget hashResult(BuildContext context, WizardValues values) =>
      _HashResult(values: values);

  static Widget _hashResultBox(
      BuildContext context, String algo, String value) {
    final a7 = context.a7;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(algo,
            style:
                TextStyle(fontSize: 10.5, color: a7.t3, fontFamily: 'Inter')),
        const SizedBox(height: 4),
        _hashBox(context, value),
      ],
    );
  }

  static Widget _hashBox(BuildContext context, String value) {
    final a7 = context.a7;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
      decoration: BoxDecoration(
        borderRadius: A7Radius.sB,
        border: Border.all(color: a7.line2),
        color: a7.panel2,
      ),
      child: Text(
        value,
        style: TextStyle(
          fontSize: 11,
          color: a7.t2,
          fontFamily: 'JetBrains Mono',
          fontFamilyFallback: const ['Menlo', 'Consolas', 'monospace'],
        ),
      ),
    );
  }

  // ── 基准测试结果 ───────────────────────────────────────────
  static Widget benchmarkResult(BuildContext context) =>
      const _BenchmarkResult();

  static Widget _stat(BuildContext context, String v, String label, Color c) {
    final a7 = context.a7;
    return Expanded(
      child: Column(
        children: [
          Text(
            v,
            style: TextStyle(
              fontSize: 24,
              fontWeight: FontWeight.w800,
              color: c,
              fontFamily: 'JetBrains Mono',
              fontFamilyFallback: const ['Menlo', 'Consolas', 'monospace'],
            ),
          ),
          const SizedBox(height: 4),
          Text(
            label,
            style: TextStyle(fontSize: 11, color: a7.t3, fontFamily: 'Inter'),
          ),
        ],
      ),
    );
  }

  // ── 自检结果 ───────────────────────────────────────────────
  static Widget selfcheckResult(BuildContext context) =>
      const _SelfCheckResult();

  // ── 密码保险库（真实：系统密钥环，无主密码/生物识别） ───────
  static Widget vaultUnlock(BuildContext context) {
    final a7 = context.a7;
    final st = context.watch<AppState>();
    final available = st.vaultAvailable;
    return Column(
      children: [
        Container(
          width: 60,
          height: 60,
          alignment: Alignment.center,
          decoration:
              BoxDecoration(shape: BoxShape.circle, color: a7.violetSoft),
          child: A7Icon(available ? A7Icons.key : A7Icons.alert,
              size: 26, color: available ? a7.violet : a7.amber),
        ),
        const SizedBox(height: 13),
        Text(
          available ? '密码由系统密钥环保管' : '未检测到系统密钥环',
          textAlign: TextAlign.center,
          style: TextStyle(
            fontSize: 12,
            height: 1.6,
            color: a7.t2,
            fontFamily: 'Inter',
          ),
        ),
        const SizedBox(height: 15),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          decoration: BoxDecoration(
            borderRadius: A7Radius.sB,
            border: Border.all(
                color:
                    (available ? a7.violet : a7.amber).withValues(alpha: 0.4)),
            color: available ? a7.violetSoft : a7.amberSoft,
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              A7Icon(A7Icons.shield,
                  size: 15, color: available ? a7.violet : a7.amber),
              const SizedBox(width: 7),
              Text(
                available ? '已接入系统密钥环' : '不可用',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: available ? a7.violet : a7.amber,
                  fontFamily: 'Inter',
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        A7Note(
          text: available
              ? '密码保存在操作系统的密钥环（Linux libsecret / macOS Keychain），'
                  '应用不自行存储明文，也不需要额外的主密码或指纹。'
                  '解压加密归档时会按路径自动匹配填入。'
              : '当前环境未提供系统密钥环（如 Web 或缺少 secret-tool），'
                  '无法安全保存密码。请在桌面系统安装 libsecret 后重试。',
        ),
      ],
    );
  }

  /// 密码本列表（真实数据，来自系统密钥环）。
  static Widget vaultList(BuildContext context) {
    final a7 = context.a7;
    final st = context.watch<AppState>();
    final entries = st.vaultEntries;

    if (!st.vaultAvailable) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          A7Note(
            text: '当前系统未提供可用的密钥环服务。\n'
                'Linux 需安装 libsecret（提供 secret-tool），macOS 使用系统 Keychain。',
            tone: a7.amber,
            icon: A7Icons.alert,
          ),
        ],
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
          decoration: BoxDecoration(
            borderRadius: A7Radius.sB,
            border: Border.all(color: a7.green.withValues(alpha: 0.3)),
            color: a7.greenSoft,
          ),
          child: Row(
            children: [
              A7Icon(A7Icons.check, size: 14, color: a7.green),
              const SizedBox(width: 8),
              Text(
                '已接入系统密钥环',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: a7.green,
                  fontFamily: 'Inter',
                ),
              ),
              const Spacer(),
              Text(
                '${entries.length} 条',
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                  color: a7.t3,
                  fontFamily: 'Inter',
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 11),
        if (entries.isEmpty)
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(vertical: 26),
            alignment: Alignment.center,
            decoration: BoxDecoration(
              borderRadius: A7Radius.mB,
              border: Border.all(color: a7.line),
              color: a7.panel2,
            ),
            child: Column(
              children: [
                A7Icon(A7Icons.key, size: 22, color: a7.t4),
                const SizedBox(height: 9),
                Text(
                  '尚未保存任何归档密码',
                  style: TextStyle(
                    fontSize: 12,
                    color: a7.t3,
                    fontFamily: 'Inter',
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  '在「新建压缩包 / 解压缩包」中勾选「保存到密码本」即可添加',
                  style: TextStyle(
                    fontSize: 10.5,
                    color: a7.t4,
                    fontFamily: 'Inter',
                  ),
                ),
              ],
            ),
          )
        else
          Container(
            decoration: BoxDecoration(
              borderRadius: A7Radius.mB,
              border: Border.all(color: a7.line),
              color: a7.panel2,
            ),
            child: Column(
              children: [
                for (var i = 0; i < entries.length; i++)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 9,
                    ),
                    decoration: BoxDecoration(
                      border: i == entries.length - 1
                          ? null
                          : Border(bottom: BorderSide(color: a7.line2)),
                    ),
                    child: Row(
                      children: [
                        A7Icon(A7Icons.key, size: 13, color: a7.violet),
                        const SizedBox(width: 8),
                        Expanded(
                          flex: 3,
                          child: Text(
                            entries[i].displayName,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11.5,
                              color: a7.t2,
                              fontFamily: 'Inter',
                            ),
                          ),
                        ),
                        Expanded(
                          flex: 2,
                          child: Text(
                            '••••••••',
                            textAlign: TextAlign.right,
                            style: TextStyle(
                              fontSize: 11,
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
                        const SizedBox(width: 7),
                        A7IconButton(
                          icon: A7Icons.x,
                          size: 24,
                          color: a7.t4,
                          tooltip: '删除',
                          onTap: () async {
                            final ok = await st.removeVaultEntry(
                              entries[i].target,
                            );
                            st.showToast(ok ? '已删除密码' : '删除失败');
                          },
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        const SizedBox(height: 14),
        const A7Note(
          text: '密码保存在操作系统密钥环中（Linux Keyring / macOS Keychain），'
              '不写入应用自身的配置文件。解压加密归档时会自动尝试匹配。',
          tone: Color(0xFFfbbf24),
          icon: 'zap',
        ),
      ],
    );
  }

  // ── 帮助 ───────────────────────────────────────────────────
  /// 帮助与关于。
  ///
  /// 快捷键必须与 `app_shell.dart` 里真实的 `CallbackShortcuts` 绑定一致，
  /// 否则用户按文档操作无效（旧版把「切换主题」写成 ⇧D，实际是 ⌘S）。
  static Widget helpBody(BuildContext context) {
    final a7 = context.a7;
    final st = context.watch<AppState>();
    final rows = <(String, String)>[
      ('版本', 'v${AppVersion.current} (build ${AppVersion.currentBuild})'),
      ('Ctrl/⌘ K', '打开命令面板'),
      ('Ctrl/⌘ N', '新建压缩包'),
      ('Ctrl/⌘ E', '解压缩包'),
      ('Ctrl/⌘ O', '打开文件'),
      ('Ctrl/⌘ S', '切换明暗主题'),
      ('Ctrl/⌘ F', '切换网格 / 列表视图'),
      ('Ctrl/⌘ J T I ,', '浏览 / 工具 / 洞察 / 设置'),
      ('Ctrl/⌘ /', '快捷键总览'),
      ('Esc', '关闭预览或浮层'),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          decoration: BoxDecoration(
            borderRadius: A7Radius.mB,
            border: Border.all(color: a7.line),
            color: a7.panel2,
          ),
          child: Column(
            children: [
              for (var i = 0; i < rows.length; i++)
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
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
                              fontSize: 11.5,
                              color: a7.t3,
                              fontFamily: 'Inter'),
                        ),
                      ),
                      Expanded(
                        flex: 3,
                        child: Text(
                          rows[i].$2,
                          textAlign: TextAlign.right,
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
        ),
        const SizedBox(height: 10),
        Text(
          st.keyboardNav
              ? '除 Ctrl/⌘ K、Ctrl/⌘ N 与 Esc 外，其余快捷键受「键盘导航」开关控制。'
                  'macOS 用 ⌘，Windows / Linux 用 Ctrl。'
              : '当前已关闭「键盘导航」，仅 Ctrl/⌘ K、Ctrl/⌘ N 与 Esc 生效；可在设置中重新开启。',
          style: TextStyle(
              fontSize: 10.5, height: 1.55, color: a7.t4, fontFamily: 'Inter'),
        ),
      ],
    );
  }

  // ── 跨归档搜索结果 ─────────────────────────────────────────
  static Widget searchResult(BuildContext context, WizardValues values) =>
      _ArchiveSearch(values: values);

  static Widget _searchRow(
    BuildContext context, {
    required String name,
    required String archive,
    required String size,
    String detail = '',
    String matchLabel = '文件名',
    VoidCallback? onTap,
  }) {
    final a7 = context.a7;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: A7Radius.sB,
        onTap: onTap,
        child: Container(
          margin: const EdgeInsets.only(bottom: 7),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
          decoration: BoxDecoration(
            borderRadius: A7Radius.sB,
            border: Border.all(color: a7.line2),
            color: a7.panel2,
          ),
          child: Row(
            children: [
              A7Icon(A7Icons.file, size: 14, color: a7.brand),
              const SizedBox(width: 9),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      name,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: a7.t1,
                        fontFamily: 'Inter',
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      detail.isEmpty ? archive : '$archive · $detail',
                      overflow: TextOverflow.ellipsis,
                      maxLines: 2,
                      style: TextStyle(
                          fontSize: 10, color: a7.t3, fontFamily: 'Inter'),
                    ),
                  ],
                ),
              ),
              if (matchLabel.isNotEmpty)
                Container(
                  margin: const EdgeInsets.only(left: 8),
                  padding:
                      const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  decoration: BoxDecoration(
                    color: a7.brand.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(4),
                  ),
                  child: Text(
                    matchLabel,
                    style: TextStyle(
                      fontSize: 9.5,
                      color: a7.brand,
                      fontFamily: 'Inter',
                    ),
                  ),
                ),
              Text(
                size,
                style: TextStyle(
                  fontSize: 10.5,
                  color: a7.t3,
                  fontFamily: 'JetBrains Mono',
                  fontFamilyFallback: const ['Menlo', 'Consolas', 'monospace'],
                ),
              ),
              if (onTap != null) ...[
                const SizedBox(width: 6),
                A7Icon(A7Icons.eye, size: 12, color: a7.brand),
              ],
            ],
          ),
        ),
      ),
    );
  }

  // ── 批处理命令结果 ─────────────────────────────────────────

  /// 保存命令为批处理脚本。
  ///
  /// 桌面/鸿蒙：弹出系统「另存为」→ 真实写盘；
  /// Web：无磁盘写权限，降级为复制命令到剪贴板。
  static Future<void> _saveBatchScript(BuildContext context, String cmd) async {
    final st = context.read<AppState>();
    final saver = TextSaverFactory.instance;
    final windows = defaultTargetPlatform == TargetPlatform.windows;
    final ext = windows ? 'bat' : 'sh';
    final content =
        windows ? '@echo off\r\n$cmd\r\n' : '#!/bin/sh\nset -eu\n$cmd\n';

    if (!saver.supported) {
      await Clipboard.setData(ClipboardData(text: cmd));
      st.showToast('Web 不支持写盘，命令已复制到剪贴板');
      return;
    }

    final picked = await FilePickerFactory.instance.pick(
      PickerRequest(
        extensions: const ['bat', 'cmd', 'sh'],
        title: '保存批处理脚本',
        suggestedName: 'archive7_commands.$ext',
        confirmLabel: '保存',
      ),
      PickerMode.save,
    );
    if (picked.isEmpty || picked.first.path.isEmpty) return;

    final result = await saver.save(picked.first.path, content);
    st.showToast(
      result.ok ? '脚本已保存：${result.path}' : '保存失败：${result.message}',
    );
  }

  static Widget cmdResult(BuildContext context, String cmd) {
    final a7 = context.a7;
    final scriptExt =
        defaultTargetPlatform == TargetPlatform.windows ? 'bat' : 'sh';

    // 没有输入路径时不生成命令，也不给「复制 / 保存」按钮，
    // 避免复制出一条 `7zz a out.7z ""` 这样的无效命令
    if (cmd.trim().isEmpty) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 14),
        decoration: BoxDecoration(
          borderRadius: A7Radius.mB,
          border: Border.all(color: a7.line2),
          color: a7.panel2,
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            A7Icon(A7Icons.info, size: 14, color: a7.t3),
            const SizedBox(width: 9),
            Expanded(
              child: Text(
                '还没有可生成的命令：请返回上一步填写「输入路径 / 通配符」。',
                style: TextStyle(
                    fontSize: 11.5,
                    height: 1.5,
                    color: a7.t3,
                    fontFamily: 'Inter'),
              ),
            ),
          ],
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          width: double.infinity,
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            borderRadius: A7Radius.sB,
            border: Border.all(color: a7.line),
            color: const Color(0xFF0b0f19),
          ),
          child: SelectableText(
            cmd,
            style: TextStyle(
              fontSize: 11.5,
              height: 1.6,
              color: a7.green,
              fontFamily: 'JetBrains Mono',
              fontFamilyFallback: const ['Menlo', 'Consolas', 'monospace'],
            ),
          ),
        ),
        const SizedBox(height: 11),
        Row(
          children: [
            A7PrimaryButton(
              label: '复制命令',
              icon: A7Icons.copy,
              dense: true,
              onTap: () async {
                await Clipboard.setData(ClipboardData(text: cmd));
                if (context.mounted) {
                  context.read<AppState>().showToast('命令已复制到剪贴板');
                }
              },
            ),
            const SizedBox(width: 9),
            A7PrimaryButton(
              label: '保存为 .$scriptExt',
              icon: A7Icons.file,
              dense: true,
              onTap: () => _saveBatchScript(context, cmd),
            ),
          ],
        ),
      ],
    );
  }

  // ── 压缩预设 ───────────────────────────────────────────────
  static Widget presetMarket(BuildContext context, VoidCallback onPick) {
    final a7 = context.a7;
    final st = context.watch<AppState>();
    return LayoutBuilder(builder: (context, c) {
      final cols = c.maxWidth < 560 ? 1 : 2;
      const gap = 10.0;
      final w = (c.maxWidth - gap * (cols - 1)) / cols;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  st.presetMarketUrl.isEmpty
                      ? '当前显示内置预设；可连接远程 JSON 预设源'
                      : '远程源：${st.presetMarketUrl}',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 10.5,
                    color: a7.t3,
                    fontFamily: 'Inter',
                  ),
                ),
              ),
              const SizedBox(width: 8),
              A7PrimaryButton(
                label: st.presetMarketLoading ? '刷新中…' : '配置远程源',
                icon: A7Icons.wifi,
                dense: true,
                onTap: st.presetMarketLoading
                    ? null
                    : () => _configurePresetMarket(context, st),
              ),
            ],
          ),
          if (st.presetMarketError != null) ...[
            const SizedBox(height: 8),
            A7Note(
              text: '远程预设刷新失败：${st.presetMarketError}',
              tone: a7.amber,
              icon: A7Icons.alert,
            ),
          ],
          const SizedBox(height: 12),
          Wrap(
            spacing: gap,
            runSpacing: gap,
            children: [
              for (final p in st.marketPresets)
                SizedBox(
                  width: w,
                  child: Material(
                    color: Colors.transparent,
                    child: InkWell(
                      borderRadius: A7Radius.mB,
                      onTap: () {
                        st.applyPreset(p);
                        onPick();
                      },
                      child: Container(
                        padding: const EdgeInsets.all(13),
                        decoration: BoxDecoration(
                          borderRadius: A7Radius.mB,
                          border: Border.all(color: a7.line),
                          color: a7.panel2,
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Container(
                                  width: 28,
                                  height: 28,
                                  alignment: Alignment.center,
                                  decoration: BoxDecoration(
                                    color: p.color.withValues(alpha: 0.15),
                                    borderRadius: BorderRadius.circular(7),
                                  ),
                                  child:
                                      A7Icon(p.icon, size: 14, color: p.color),
                                ),
                                const SizedBox(width: 9),
                                Expanded(
                                  child: Text(
                                    p.name,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 12.5,
                                      fontWeight: FontWeight.w700,
                                      color: a7.t1,
                                      fontFamily: 'Inter',
                                    ),
                                  ),
                                ),
                                if (st.defaultFormat == p.fmt &&
                                    st.defaultLevel == p.lvl &&
                                    st.defaultEncrypt == p.encryptContent &&
                                    st.defaultEncryptNames == p.encryptNames &&
                                    st.defaultVolumeMb == p.volumeMb)
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 6, vertical: 2),
                                    decoration: BoxDecoration(
                                      color: a7.greenSoft,
                                      borderRadius: BorderRadius.circular(4),
                                    ),
                                    child: Text(
                                      '已应用',
                                      style: TextStyle(
                                        fontSize: 9.5,
                                        fontWeight: FontWeight.w700,
                                        color: a7.green,
                                        fontFamily: 'Inter',
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                            const SizedBox(height: 8),
                            Text(
                              p.desc,
                              style: TextStyle(
                                fontSize: 11,
                                height: 1.5,
                                color: a7.t3,
                                fontFamily: 'Inter',
                              ),
                            ),
                            const SizedBox(height: 9),
                            Wrap(
                              spacing: 5,
                              runSpacing: 5,
                              children: [
                                for (final t in p.tags)
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 6, vertical: 2),
                                    decoration: BoxDecoration(
                                      color: a7.panel3,
                                      borderRadius: BorderRadius.circular(4),
                                    ),
                                    child: Text(
                                      t,
                                      style: TextStyle(
                                          fontSize: 9.5,
                                          color: a7.t3,
                                          fontFamily: 'Inter'),
                                    ),
                                  ),
                              ],
                            ),
                            const SizedBox(height: 8),
                            Row(
                              children: [
                                Expanded(
                                  child: Text(
                                    p.summary,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 10.5,
                                      fontWeight: FontWeight.w600,
                                      color: a7.brand,
                                      fontFamily: 'Inter',
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 8),
                                GestureDetector(
                                  onTap: () {
                                    st.applyPreset(p);
                                    onPick();
                                  },
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 9, vertical: 4),
                                    decoration: BoxDecoration(
                                      color: a7.soft,
                                      borderRadius: BorderRadius.circular(6),
                                      border: Border.all(
                                          color:
                                              a7.brand.withValues(alpha: 0.3)),
                                    ),
                                    child: Text(
                                      '应用',
                                      style: TextStyle(
                                        fontSize: 10.5,
                                        fontWeight: FontWeight.w700,
                                        color: a7.brand,
                                        fontFamily: 'Inter',
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ],
      );
    });
  }

  static Future<void> _configurePresetMarket(
    BuildContext context,
    AppState st,
  ) async {
    final controller = TextEditingController(text: st.presetMarketUrl);
    final url = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('远程预设源'),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(
            labelText: 'JSON 地址',
            hintText: 'https://example.com/archive7-presets.json',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, controller.text.trim()),
            child: const Text('刷新'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (url == null || url.isEmpty || !context.mounted) return;
    final ok = await st.refreshPresetMarket(url);
    if (context.mounted) {
      st.showToast(ok ? '远程预设已更新' : '远程预设更新失败');
    }
  }

  // ── 进度块 ─────────────────────────────────────────────────
  /// 真实进度块：数据来自正在运行的归档任务，而非静态占位。
  ///
  /// 通过 [taskId] 定位 [AppState] 中的任务，实时展示
  /// 百分比、当前文件、已处理量、速度与剩余时间。
  static Widget progressBody(BuildContext context, {String? taskId}) {
    final a7 = context.a7;
    final st = context.watch<AppState>();
    final task = taskId == null ? null : st.taskById(taskId);

    // 任务尚未创建（如刚进入该步骤）：显示准备中
    if (task == null) {
      return Column(
        children: [
          _progressBar(a7, 0),
          const SizedBox(height: 14),
          Row(
            children: [
              Text(
                '0%',
                style: TextStyle(
                  fontSize: 20,
                  fontWeight: FontWeight.w800,
                  color: a7.t3,
                  fontFamily: 'JetBrains Mono',
                  fontFamilyFallback: const ['Menlo', 'Consolas', 'monospace'],
                ),
              ),
              const Spacer(),
              Text(
                '正在准备…',
                style: TextStyle(
                    fontSize: 11.5, color: a7.t3, fontFamily: 'Inter'),
              ),
            ],
          ),
        ],
      );
    }

    final pct = task.pct.clamp(0, 100).toDouble();
    final failed = task.state == TaskState.failed;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _progressBar(a7, pct / 100, error: failed),
        const SizedBox(height: 14),
        Row(
          children: [
            Text(
              '${pct.toStringAsFixed(0)}%',
              style: TextStyle(
                fontSize: 20,
                fontWeight: FontWeight.w800,
                color: failed ? a7.red : a7.brand,
                fontFamily: 'JetBrains Mono',
                fontFamilyFallback: const ['Menlo', 'Consolas', 'monospace'],
              ),
            ),
            const Spacer(),
            Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Text(
                  task.speed,
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    color: a7.t2,
                    fontFamily: 'Inter',
                  ),
                ),
                Text(
                  task.eta,
                  style: TextStyle(
                      fontSize: 10.5, color: a7.t3, fontFamily: 'Inter'),
                ),
              ],
            ),
          ],
        ),
        const SizedBox(height: 12),
        Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
          decoration: BoxDecoration(
            borderRadius: A7Radius.sB,
            border: Border.all(color: a7.line2),
            color: a7.panel2,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (final l in _progressLines(task, failed))
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 2),
                  child: Row(
                    children: [
                      A7Icon(
                        failed ? A7Icons.alert : A7Icons.file,
                        size: 11,
                        color: failed ? a7.red : a7.t4,
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          l,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 10.5,
                            color: failed ? a7.red : a7.t3,
                            fontFamily: 'Inter',
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }

  /// 进度条。
  static Widget _progressBar(dynamic a7, double factor, {bool error = false}) {
    return Container(
      height: 8,
      decoration: BoxDecoration(
        color: a7.line,
        borderRadius: BorderRadius.circular(5),
      ),
      child: FractionallySizedBox(
        alignment: Alignment.centerLeft,
        widthFactor: factor.clamp(0.0, 1.0),
        child: Container(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(5),
            gradient: LinearGradient(
              colors: error ? [a7.red, a7.red] : [a7.brand, a7.brand2],
            ),
          ),
        ),
      ),
    );
  }

  /// 进度明细行（全部来自真实任务状态）。
  static List<String> _progressLines(ArcTask task, bool failed) {
    if (failed) {
      return [task.why];
    }
    final lines = <String>[];
    if (task.curFile.isNotEmpty) {
      lines.add('正在处理 ${task.curFile}');
    }
    if (task.doneN.isNotEmpty && task.doneN != '已完成') {
      lines.add(task.doneN);
    }
    if (task.total > 0) {
      lines.add('${task.sub} · 共 ${task.total} 个条目');
    }
    if (lines.isEmpty) {
      lines.add(task.why.isEmpty ? '正在执行…' : task.why);
    }
    return lines;
  }

  // ── 实时预估器 ─────────────────────────────────────────────
  static Widget estimator(
    BuildContext context,
    WizardValues values, {
    int level = 6,
    String fmt = '7z',
  }) =>
      _LiveEstimator(values: values, level: level, format: fmt);

  // ── 意图预设 ───────────────────────────────────────────────
  static Widget intent(
      BuildContext context, String current, ValueChanged<String> onPick) {
    final a7 = context.a7;
    const intents = [
      ('share', 'rocket', '为分享', '体积适中\n解压最快'),
      ('archive', 'archive', '为归档', '均衡体积\n长期保存'),
      ('max', 'database', '极限体积', '压到最小\n耗时更长'),
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '选择你的目标（自动配置参数）',
          style: TextStyle(
            fontSize: 11.5,
            fontWeight: FontWeight.w600,
            color: a7.t2,
            fontFamily: 'Inter',
          ),
        ),
        const SizedBox(height: 9),
        Row(
          children: [
            for (final i in intents)
              Expanded(
                child: GestureDetector(
                  onTap: () => onPick(i.$1),
                  child: Container(
                    margin: const EdgeInsets.only(right: 8),
                    padding: const EdgeInsets.symmetric(
                        horizontal: 10, vertical: 11),
                    decoration: BoxDecoration(
                      borderRadius: A7Radius.mB,
                      border: Border.all(
                        color: current == i.$1 ? a7.brand : a7.line,
                        width: current == i.$1 ? 1.5 : 1,
                      ),
                      color: current == i.$1 ? a7.soft : a7.panel2,
                    ),
                    child: Column(
                      children: [
                        A7Icon(
                          i.$2,
                          size: 17,
                          color: current == i.$1 ? a7.brand : a7.t3,
                        ),
                        const SizedBox(height: 6),
                        Text(
                          i.$3,
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: current == i.$1 ? a7.t1 : a7.t2,
                            fontFamily: 'Inter',
                          ),
                        ),
                        const SizedBox(height: 3),
                        Text(
                          i.$4,
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 10,
                            height: 1.4,
                            color: a7.t4,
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
        const SizedBox(height: 11),
        A7Note(
          text: current == 'share'
              ? '已根据文件类型推荐 zstd 算法：解压速度比 LZMA2 快 4 倍，体积相近。视频等已压缩内容会自动跳过深度压缩。'
              : current == 'max'
                  ? '已切换到 LZMA2 极限模式（-mx9）：体积最小，但耗时约为标准模式的 4 倍。'
                  : '已根据文件类型推荐 LZMA2 算法：均衡体积与速度，适合长期保存。',
        ),
      ],
    );
  }

  // ── 智能命名 ───────────────────────────────────────────────
  /// 根据所选源文件与当前日期生成有意义的归档名。
  static String suggestArchiveName(WizardValues values) {
    final paths = values.paths('f');
    final single = paths.isNotEmpty ? paths.first : (values.get('f') ?? '');
    final d = DateTime.now();
    final stamp = '${d.year}'
        '${d.month.toString().padLeft(2, '0')}'
        '${d.day.toString().padLeft(2, '0')}';

    if (paths.length > 1) return '归档_${paths.length}项_$stamp';

    if (single.isNotEmpty) {
      final norm = single.replaceAll('\\', '/');
      final parts = norm.split('/').where((s) => s.isNotEmpty).toList();
      final base = parts.isEmpty ? '' : parts.last;
      final dot = base.lastIndexOf('.');
      final stem = dot > 0 ? base.substring(0, dot) : base;
      if (stem.isNotEmpty) return '${stem}_$stamp';
    }
    return '归档_$stamp';
  }

  /// 归档名称输入框 + 智能命名。
  ///
  /// 名称真实写入 `arcname`，并作为压缩输出文件名参与执行；
  /// 「智能命名」只是把建议值填进同一个输入框，可再手动改写。
  static Widget smartName(
    BuildContext context,
    WizardValues values,
    ValueChanged<String> onGenerate,
  ) {
    final a7 = context.a7;
    final current = values.get('arcname') ?? '';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '归档名称',
          style: TextStyle(
            fontSize: 11.5,
            fontWeight: FontWeight.w600,
            color: a7.t2,
            fontFamily: 'Inter',
          ),
        ),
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
                  // 外部填入（智能命名）时重建输入框，其余输入过程不重建，
                  // 避免每敲一个字就丢焦点。
                  key: ValueKey('arcname-$current'),
                  initialValue: current,
                  style: TextStyle(
                      fontSize: 12.5, color: a7.t1, fontFamily: 'Inter'),
                  cursorColor: a7.brand,
                  decoration: InputDecoration(
                    isDense: true,
                    border: InputBorder.none,
                    contentPadding: EdgeInsets.zero,
                    hintText: '输入归档名称，或点击右侧智能生成',
                    hintStyle: TextStyle(
                        fontSize: 12, color: a7.t4, fontFamily: 'Inter'),
                  ),
                  onChanged: (v) => values.setValue('arcname', v),
                ),
              ),
            ),
            const SizedBox(width: 9),
            Material(
              color: a7.softStrong,
              borderRadius: A7Radius.sB,
              child: InkWell(
                borderRadius: A7Radius.sB,
                onTap: () => onGenerate(suggestArchiveName(values)),
                child: Container(
                  height: 34,
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      A7Icon(A7Icons.bulb, size: 13, color: a7.brand),
                      const SizedBox(width: 6),
                      Text(
                        '智能命名',
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                          color: a7.brand,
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
      ],
    );
  }

  // ── 分享平台预设 ───────────────────────────────────────────
  static Widget sharePlatform(
      BuildContext context, String current, ValueChanged<String> onPick) {
    final a7 = context.a7;
    const plats = [
      ('wechat', 'inbox', '微信 / QQ', '分卷 ≤ 100 MB\n链接 7 天有效'),
      ('email', 'file', '邮件附件', '分卷 ≤ 25 MB\n密码分开告知'),
      ('cloud', 'database', '网盘分享', '单文件 ≤ 2 GB\n长期保存'),
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '分享给谁？（自动匹配平台限制）',
          style: TextStyle(
            fontSize: 11.5,
            fontWeight: FontWeight.w600,
            color: a7.t2,
            fontFamily: 'Inter',
          ),
        ),
        const SizedBox(height: 9),
        Row(
          children: [
            for (final p in plats)
              Expanded(
                child: GestureDetector(
                  onTap: () => onPick(p.$1),
                  child: Container(
                    margin: const EdgeInsets.only(right: 8),
                    padding: const EdgeInsets.symmetric(
                        horizontal: 10, vertical: 11),
                    decoration: BoxDecoration(
                      borderRadius: A7Radius.mB,
                      border: Border.all(
                        color: current == p.$1 ? a7.brand : a7.line,
                        width: current == p.$1 ? 1.5 : 1,
                      ),
                      color: current == p.$1 ? a7.soft : a7.panel2,
                    ),
                    child: Column(
                      children: [
                        A7Icon(
                          p.$2,
                          size: 17,
                          color: current == p.$1 ? a7.brand : a7.t3,
                        ),
                        const SizedBox(height: 6),
                        Text(
                          p.$3,
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                            color: current == p.$1 ? a7.t1 : a7.t2,
                            fontFamily: 'Inter',
                          ),
                        ),
                        const SizedBox(height: 3),
                        Text(
                          p.$4,
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 10,
                            height: 1.4,
                            color: a7.t4,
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
        const SizedBox(height: 11),
        A7Note(
          text: current == 'email'
              ? '已按 邮件附件 优化：自动切分为 25 MB 分卷，并将密码与链接分开发送。'
              : current == 'cloud'
                  ? '已按 网盘分享 优化：单文件不超过 2 GB，长期保留并支持在线预览。'
                  : '已按 微信 优化：自动切分为 100 MB 分卷，并生成 7 天有效加密链接，收件人无需安装压缩软件即可预览。',
        ),
      ],
    );
  }

  // ── 安全扫描 ───────────────────────────────────────────────
  static Widget secScan(BuildContext context, WizardValues values) {
    final paths = values.paths('f');
    final path = paths.isNotEmpty ? paths.first : (values.get('f') ?? '');
    return _SecScan(path: path);
  }

  static Widget passwordRecovery(
    BuildContext context,
    WizardValues values,
  ) =>
      _PasswordRecoveryPanel(values: values);
}

class _PasswordRecoveryPanel extends StatefulWidget {
  final WizardValues values;

  const _PasswordRecoveryPanel({required this.values});

  @override
  State<_PasswordRecoveryPanel> createState() => _PasswordRecoveryPanelState();
}

class _PasswordRecoveryPanelState extends State<_PasswordRecoveryPanel> {
  PasswordRecoveryController? _controller;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_controller != null) return;
    final path = widget.values.path('f') ?? widget.values.get('f') ?? '';
    _controller = PasswordRecoveryController(
      service: context.read<AppState>().service,
      archivePath: path,
    )..addListener(_refresh);
  }

  @override
  void dispose() {
    _controller
      ?..cancel()
      ..removeListener(_refresh)
      ..dispose();
    super.dispose();
  }

  void _refresh() {
    if (mounted) setState(() {});
  }

  Future<void> _start() async {
    final modeIndex = widget.values.segment('mode') ?? 0;
    final mode = PasswordRecoveryMode.values[modeIndex.clamp(0, 2).toInt()];
    final checks = widget.values.checksWithDefaults(
      'opt',
      const [true, true, true, false],
    );
    final charset = [
      if (checks[0]) 'abcdefghijklmnopqrstuvwxyz',
      if (checks[1]) 'ABCDEFGHIJKLMNOPQRSTUVWXYZ',
      if (checks[2]) '0123456789',
      if (checks[3]) r'!@#$%^&*()-_=+[]{};:,.?/',
    ].join();
    final min = int.tryParse(widget.values.get('min') ?? '') ?? 4;
    final max = int.tryParse(widget.values.get('max') ?? '') ?? 12;
    final maxAttempts =
        int.tryParse(widget.values.get('maxattempts') ?? '') ?? 0;
    await _controller!.start(
      mode: mode,
      dictionaryPath: widget.values.get('dict') ?? '',
      minLength: min,
      maxLength: max,
      charset: charset,
      mask: widget.values.get('mask') ?? '',
      maxAttempts: maxAttempts,
    );
  }

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    final c = _controller!;
    final p = c.progress;
    final running = c.state == PasswordRecoveryState.running;
    final paused = c.state == PasswordRecoveryState.paused;
    final ended = c.state == PasswordRecoveryState.found ||
        c.state == PasswordRecoveryState.exhausted ||
        c.state == PasswordRecoveryState.cancelled ||
        c.state == PasswordRecoveryState.error;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            A7Icon(A7Icons.keylock, size: 19, color: a7.violet),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                c.state == PasswordRecoveryState.found
                    ? '密码已找到'
                    : (c.state == PasswordRecoveryState.exhausted
                        ? '候选已尝试完'
                        : (c.state == PasswordRecoveryState.error
                            ? '恢复失败'
                            : '正在尝试候选密码')),
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w700,
                  color: a7.t1,
                  fontFamily: 'Inter',
                ),
              ),
            ),
            if (c.state == PasswordRecoveryState.found)
              A7IconButton(
                icon: A7Icons.copy,
                tooltip: '复制密码',
                onTap: () async {
                  await Clipboard.setData(
                    ClipboardData(text: c.foundPassword!),
                  );
                  if (context.mounted) {
                    context.read<AppState>().showToast('密码已复制');
                  }
                },
              ),
          ],
        ),
        const SizedBox(height: 14),
        Container(
          height: 8,
          decoration: BoxDecoration(
            color: a7.line,
            borderRadius: BorderRadius.circular(5),
          ),
          child: FractionallySizedBox(
            alignment: Alignment.centerLeft,
            widthFactor: ((p?.percent ?? 0) / 100).clamp(0, 1).toDouble(),
            child: Container(
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(5),
                gradient: LinearGradient(
                  colors: [a7.violet, a7.brand],
                ),
              ),
            ),
          ),
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            Text(
              p == null ? '0 次' : '${p.attempts} 次',
              style: TextStyle(
                fontSize: 11,
                color: a7.t2,
                fontFamily: 'JetBrains Mono',
              ),
            ),
            const SizedBox(width: 12),
            if (p != null)
              Text(
                '${p.attemptsPerSecond.toStringAsFixed(1)} 次/秒',
                style: TextStyle(fontSize: 10.5, color: a7.t3),
              ),
            const Spacer(),
            if (p != null)
              Text(
                '当前：${_maskPassword(p.currentPassword)}',
                style: TextStyle(
                  fontSize: 10.5,
                  color: a7.t4,
                  fontFamily: 'JetBrains Mono',
                ),
              ),
          ],
        ),
        if (c.state == PasswordRecoveryState.found) ...[
          const SizedBox(height: 14),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: a7.greenSoft,
              borderRadius: BorderRadius.circular(9),
              border: Border.all(color: a7.green.withValues(alpha: 0.35)),
            ),
            child: SelectableText(
              c.foundPassword!,
              style: TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w700,
                color: a7.green,
                fontFamily: 'JetBrains Mono',
              ),
            ),
          ),
        ],
        if (c.error != null) ...[
          const SizedBox(height: 12),
          A7Note(
            text: c.error!,
            tone: a7.red,
            icon: A7Icons.alert,
          ),
        ],
        if (c.state == PasswordRecoveryState.exhausted) ...[
          const SizedBox(height: 12),
          A7Note(
            text: '已尝试所有候选或达到最大次数，没有找到正确密码。',
            tone: a7.amber,
            icon: A7Icons.alert,
          ),
        ],
        const SizedBox(height: 16),
        Row(
          children: [
            if (c.state == PasswordRecoveryState.idle || ended)
              A7PrimaryButton(
                label: ended ? '重新开始' : '开始恢复',
                icon: A7Icons.play,
                onTap: _start,
              ),
            if (running || paused) ...[
              A7PrimaryButton(
                label: paused ? '继续' : '暂停',
                icon: paused ? A7Icons.play : A7Icons.pause,
                onTap: paused ? c.resume : c.pause,
              ),
              const SizedBox(width: 8),
              A7PrimaryButton(
                label: '取消',
                icon: A7Icons.x,
                onTap: c.cancel,
              ),
            ],
          ],
        ),
      ],
    );
  }

  static String _maskPassword(String value) {
    if (value.length <= 2) return '••';
    return '${value[0]}${'•' * (value.length - 2)}${value[value.length - 1]}';
  }
}

class _LiveEstimator extends StatefulWidget {
  final WizardValues values;
  final int level;
  final String format;

  const _LiveEstimator({
    required this.values,
    required this.level,
    required this.format,
  });

  @override
  State<_LiveEstimator> createState() => _LiveEstimatorState();
}

class _LiveEstimatorState extends State<_LiveEstimator> {
  Timer? _timer;
  int _generation = 0;
  ArchiveCompressionEstimate? _estimate;
  String? _error;
  bool _loading = false;
  String _signature = '';

  @override
  void initState() {
    super.initState();
    _schedule();
  }

  @override
  void didUpdateWidget(covariant _LiveEstimator oldWidget) {
    super.didUpdateWidget(oldWidget);
    final signature =
        '${widget.values.paths('f').join('|')}::${widget.format}::${widget.level}';
    if (signature != _signature) _schedule();
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  void _schedule() {
    _timer?.cancel();
    final signature =
        '${widget.values.paths('f').join('|')}::${widget.format}::${widget.level}';
    _signature = signature;
    _timer = Timer(const Duration(milliseconds: 450), _run);
  }

  Future<void> _run() async {
    final inputs = widget.values.paths('f');
    if (inputs.isEmpty) {
      if (mounted) {
        setState(() {
          _estimate = null;
          _error = null;
          _loading = false;
        });
      }
      return;
    }
    final generation = ++_generation;
    setState(() {
      _loading = true;
      _error = null;
    });
    final estimate = await context.read<AppState>().service.estimateCompression(
          inputs: inputs,
          format: widget.format,
          level: widget.level,
        );
    if (!mounted || generation != _generation) return;
    setState(() {
      _estimate = estimate;
      _loading = false;
      _error = estimate == null ? '无法完成样本试压缩' : null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    final est = _estimate;
    final st = context.watch<AppState>();
    final requested = st.compressionMemoryLimitMb;
    final memoryPlan = CompressionMemoryPlan.forCurrentSystem(
      requestedLimitMb: requested == 0 ? null : requested,
      requestedThreads:
          st.compressionThreads == 0 ? null : st.compressionThreads,
    );
    return Container(
      padding: const EdgeInsets.all(13),
      decoration: BoxDecoration(
        borderRadius: A7Radius.mB,
        border: Border.all(color: a7.line),
        color: a7.panel2,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              A7Icon(A7Icons.gauge, size: 13, color: a7.brand),
              const SizedBox(width: 6),
              Text(
                '真实样本试压缩',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                  color: a7.t1,
                  fontFamily: 'Inter',
                ),
              ),
              const Spacer(),
              Text(
                '${widget.format} · L${widget.level}',
                style: TextStyle(
                    fontSize: 10.5, color: a7.t3, fontFamily: 'Inter'),
              ),
            ],
          ),
          const SizedBox(height: 12),
          if (_loading)
            Row(
              children: [
                const SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(strokeWidth: 1.5),
                ),
                const SizedBox(width: 9),
                Text(
                  '正在用最多 32 MB 真实内容试压缩…',
                  style: TextStyle(
                    fontSize: 11,
                    color: a7.t3,
                    fontFamily: 'Inter',
                  ),
                ),
              ],
            )
          else if (est != null)
            Row(
              children: [
                Expanded(
                  child: _metric(
                    context,
                    '预计归档体积',
                    AppState.fmtBytes(est.estimatedArchiveBytes),
                    a7.brand,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: _metric(
                    context,
                    '预计耗时',
                    _durationLabel(est.estimatedDuration),
                    a7.cyan,
                  ),
                ),
              ],
            )
          else
            Text(
              _error ?? '选择文件后将执行真实试压缩',
              style: TextStyle(
                fontSize: 11,
                color: a7.t3,
                fontFamily: 'Inter',
              ),
            ),
          if (est != null) ...[
            const SizedBox(height: 9),
            Text(
              '样本 ${AppState.fmtBytes(est.sampledBytes)} / '
              '输入 ${AppState.fmtBytes(est.totalInputBytes)}；结果按同格式、同级别等比推算',
              style: TextStyle(
                fontSize: 10,
                height: 1.45,
                color: a7.t4,
                fontFamily: 'Inter',
              ),
            ),
          ],
          const SizedBox(height: 11),
          Divider(height: 1, color: a7.line),
          const SizedBox(height: 10),
          Row(
            children: [
              A7Icon(A7Icons.shield, size: 12, color: a7.green),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '内存保护 ${memoryPlan.budgetLabel} · '
                  '${memoryPlan.threads} 线程'
                  '${memoryPlan.manualThreads ? '（手动）' : ''}',
                  style: TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w600,
                    color: a7.t2,
                    fontFamily: 'Inter',
                  ),
                ),
              ),
              Text(
                memoryPlan.clamped ? '已按可用内存下调' : memoryPlan.policyLabel,
                style: TextStyle(
                  fontSize: 9.5,
                  color: memoryPlan.clamped ? a7.amber : a7.t3,
                  fontFamily: 'Inter',
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _metric(
    BuildContext context,
    String label,
    String value,
    Color color,
  ) {
    final a7 = context.a7;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: TextStyle(fontSize: 10.5, color: a7.t3, fontFamily: 'Inter'),
        ),
        const SizedBox(height: 4),
        Text(
          value,
          style: TextStyle(
            fontSize: 16,
            fontWeight: FontWeight.w700,
            color: color,
            fontFamily: 'JetBrains Mono',
            fontFamilyFallback: const ['Menlo', 'Consolas', 'monospace'],
          ),
        ),
      ],
    );
  }

  static String _durationLabel(Duration d) {
    if (d.inSeconds < 60) return '${d.inSeconds} 秒';
    if (d.inMinutes < 60) {
      return '${d.inMinutes} 分 ${d.inSeconds % 60} 秒';
    }
    return '${d.inHours} 小时 ${d.inMinutes % 60} 分';
  }
}

/// 哈希校验结果：进入时真实计算选中文件的摘要。
class _HashResult extends StatefulWidget {
  final WizardValues values;

  const _HashResult({required this.values});

  @override
  State<_HashResult> createState() => _HashResultState();
}

class _HashResultState extends State<_HashResult> {
  static const _algoOptions = ['MD5', 'SHA-1', 'SHA-256'];

  Map<String, String>? _result;
  String? _error;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _compute();
  }

  Future<void> _compute() async {
    final path = widget.values.path('f') ?? widget.values.get('f') ?? '';
    if (path.isEmpty) {
      if (mounted) {
        setState(() {
          _error = '未选择文件，无法计算哈希';
          _loading = false;
        });
      }
      return;
    }
    final seg = widget.values.segment('algo') ?? 2;
    final algo = _algoOptions[seg.clamp(0, _algoOptions.length - 1)];
    final st = context.read<AppState>();
    final r = await st.service.hashChecked(path, [algo]);
    if (!mounted) return;
    setState(() {
      _result = r.data;
      _error = r.error;
      _loading = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    if (_loading) {
      return const Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            height: 22,
            width: 22,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
          SizedBox(height: 12),
          Text('正在计算哈希…', style: TextStyle(fontSize: 11.5, color: Colors.grey)),
        ],
      );
    }
    if (_error != null) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(_error!, style: TextStyle(fontSize: 11.5, color: a7.amber)),
          const SizedBox(height: 10),
          A7ToolButton(
            label: '重试',
            icon: A7Icons.refresh,
            onTap: () {
              setState(() {
                _loading = true;
                _error = null;
              });
              _compute();
            },
          ),
        ],
      );
    }
    final algo = _algoOptions[
        (widget.values.segment('algo') ?? 2).clamp(0, _algoOptions.length - 1)];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Container(
              width: 46,
              height: 46,
              alignment: Alignment.center,
              decoration:
                  BoxDecoration(shape: BoxShape.circle, color: a7.greenSoft),
              child: A7Icon(A7Icons.check, size: 22, color: a7.green),
            ),
            const SizedBox(width: 12),
            const Text(
              '校验完成',
              style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                  fontFamily: 'Inter'),
            ),
          ],
        ),
        const SizedBox(height: 16),
        A7WizardBlocks._hashResultBox(
          context,
          algo,
          _result?[algo] ?? '—',
        ),
      ],
    );
  }
}

/// 功能自检：真实探测引擎与系统集成，而非写死「全部通过」。
class _SelfCheckResult extends StatefulWidget {
  const _SelfCheckResult();

  @override
  State<_SelfCheckResult> createState() => _SelfCheckResultState();
}

class _SelfCheckResultState extends State<_SelfCheckResult> {
  List<({String label, bool ok, String detail})>? _items;

  @override
  void initState() {
    super.initState();
    _run();
  }

  Future<void> _run() async {
    final st = context.read<AppState>();
    final engines = await ArchiveEngineFactory.probeAll();
    final rows = <({String label, bool ok, String detail})>[];
    for (final entry in engines) {
      final formats =
          entry.$2 ? await entry.$1.supportedFormats() : const <String>[];
      rows.add((
        label: entry.$1.name,
        ok: entry.$2,
        detail: entry.$2 ? '可用 · ${formats.length} 种格式' : '不可用',
      ));
    }
    final integration = st.integrationStatus;
    rows.add((
      label: '文件关联（MIME / 桌面菜单）',
      ok: integration['mime'] == true && integration['desktop'] == true,
      detail: integration['mime'] == true ? '已注册' : '未注册',
    ));
    rows.add((
      label: '文件管理器扩展',
      ok: integration['nautilus'] == true,
      detail: integration['nautilus'] == true ? '已安装' : '未安装',
    ));
    if (!mounted) return;
    setState(() => _items = rows);
  }

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    final items = _items;
    final allOk = items?.every((i) => i.ok) ?? false;
    if (items == null) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 18),
        child: Center(
          child: SizedBox(
            height: 20,
            width: 20,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Container(
              width: 46,
              height: 46,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: allOk ? a7.greenSoft : a7.soft,
              ),
              child: A7Icon(
                allOk ? A7Icons.check : A7Icons.alert,
                size: 22,
                color: allOk ? a7.green : a7.amber,
              ),
            ),
            const SizedBox(width: 12),
            Text(
              allOk ? '全部通过' : '部分不可用',
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w700,
                color: a7.t1,
                fontFamily: 'Inter',
              ),
            ),
          ],
        ),
        const SizedBox(height: 16),
        Container(
          decoration: BoxDecoration(
            borderRadius: A7Radius.mB,
            border: Border.all(color: a7.line),
            color: a7.panel2,
          ),
          child: Column(
            children: [
              for (final i in items)
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                  decoration: BoxDecoration(
                    border: Border(bottom: BorderSide(color: a7.line2)),
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(i.label,
                                style: TextStyle(
                                    fontSize: 11.5,
                                    color: a7.t2,
                                    fontFamily: 'Inter')),
                            Text(i.detail,
                                style: TextStyle(
                                    fontSize: 10,
                                    color: a7.t4,
                                    fontFamily: 'Inter')),
                          ],
                        ),
                      ),
                      A7Icon(
                        i.ok ? A7Icons.check : A7Icons.alert,
                        size: 12,
                        color: i.ok ? a7.green : a7.amber,
                      ),
                      const SizedBox(width: 5),
                      Text(
                        i.ok ? '通过' : '不可用',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: i.ok ? a7.green : a7.amber,
                          fontFamily: 'Inter',
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

/// 基准测试：现场生成数据、真实压缩与解压并计时。
class _BenchmarkResult extends StatefulWidget {
  const _BenchmarkResult();

  @override
  State<_BenchmarkResult> createState() => _BenchmarkResultState();
}

class _BenchmarkResultState extends State<_BenchmarkResult> {
  BenchmarkResult? _result;
  bool _running = false;

  bool get _supported => BenchmarkFactory.instance.supported;

  Future<void> _run() async {
    if (_running) return;
    setState(() {
      _running = true;
      _result = null;
    });
    final r = await BenchmarkFactory.instance.run();
    if (mounted) {
      setState(() {
        _result = r;
        _running = false;
      });
    }
  }

  @override
  void initState() {
    super.initState();
    if (_supported) _run();
  }

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    if (!_supported) {
      return A7WizardBlocks.unavailableResult(
        context,
        feature: '性能基准测试',
        reason: '浏览器环境没有本地文件系统，无法生成测试数据并调用归档后端。'
            '请在桌面或鸿蒙端运行以获取真实基准数据。',
      );
    }
    if (_running) {
      return Column(
        children: [
          const SizedBox(height: 12),
          const SizedBox(
            height: 24,
            width: 24,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
          const SizedBox(height: 14),
          Text('正在现场压缩 16 MB 测试数据并计时…',
              style:
                  TextStyle(fontSize: 11.5, color: a7.t3, fontFamily: 'Inter')),
        ],
      );
    }
    final r = _result;
    if (r == null) {
      return Column(
        children: [
          A7ToolButton(
            label: '开始基准测试',
            icon: A7Icons.gauge,
            onTap: _run,
          ),
        ],
      );
    }
    if (!r.ok) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(r.error ?? '基准测试失败',
              style: TextStyle(fontSize: 11.5, color: a7.amber)),
          const SizedBox(height: 10),
          A7ToolButton(
            label: '重试',
            icon: A7Icons.refresh,
            onTap: _run,
          ),
        ],
      );
    }
    return Column(
      children: [
        Text(
          '性能测试结果',
          style: TextStyle(
            fontSize: 16,
            fontWeight: FontWeight.w700,
            color: a7.t1,
            fontFamily: 'Inter',
          ),
        ),
        const SizedBox(height: 18),
        Row(
          children: [
            A7WizardBlocks._stat(context, r.compressMbps.toStringAsFixed(0),
                'MB/s 压缩', a7.brand),
            A7WizardBlocks._stat(
                context, r.extractMbps.toStringAsFixed(0), 'MB/s 解压', a7.cyan),
            A7WizardBlocks._stat(context, '${r.score}', '评分', a7.violet),
          ],
        ),
        const SizedBox(height: 14),
        Text(
          '测试数据 ${(r.dataBytes / 1024 / 1024).toStringAsFixed(0)} MB · '
          '${formatVolumeChange(r.ratio)} · 评分以 150/200 MB/s 为满分基准归一化',
          textAlign: TextAlign.center,
          style: TextStyle(fontSize: 10.5, color: a7.t4, fontFamily: 'Inter'),
        ),
        const SizedBox(height: 12),
        A7ToolButton(
          label: '重新测试',
          icon: A7Icons.refresh,
          onTap: _run,
        ),
      ],
    );
  }
}

/// 跨归档搜索：对选中归档真实调用 listInside 并匹配关键词。
class _ArchiveSearch extends StatefulWidget {
  final WizardValues values;

  const _ArchiveSearch({required this.values});

  @override
  State<_ArchiveSearch> createState() => _ArchiveSearchState();
}

class _ArchiveSearchState extends State<_ArchiveSearch> {
  ArchiveSearchReport? _report;
  bool _loading = true;
  int _progressDone = 0;
  int _progressTotal = 0;
  String _currentArchive = '';
  String? _password;

  @override
  void initState() {
    super.initState();
    _search();
  }

  Future<void> _search() async {
    final query = ArchiveSearchQuery(
      keyword: widget.values.get('kw') ?? '',
      type: widget.values.get('type') ?? '所有类型',
      minBytes: ((widget.values.range('size') ?? 0).round() * 1024 * 1024),
    );
    final st = context.read<AppState>();

    // 优先用户选中的归档路径；否则用当前列表中的真实归档
    final picked = widget.values.paths('f');
    final targets = picked.isNotEmpty
        ? picked
        : st.files
            .where((f) => f.kind == 'archive' && f.fullPath.isNotEmpty)
            .map((f) => f.fullPath)
            .toList();

    if (mounted) {
      setState(() {
        _loading = true;
        _progressDone = 0;
        _progressTotal = targets.length;
        _currentArchive = '';
      });
    }
    final password = widget.values.get('password')?.trim() ?? '';
    _password = password.isEmpty ? null : password;
    final report = await ArchiveContentSearchService(
      st.service,
      maxFileBytes: st.searchMaxFileMb * 1024 * 1024,
      ocrMaxPages: st.ocrMaxPages,
      ocrLanguages: st.ocrLanguages.isEmpty ? null : st.ocrLanguages,
    ).search(
      archivePaths: targets,
      query: query,
      searchContent: widget.values.checkOr('fulltext', 0, true),
      password: _password,
      onProgress: (done, total, current) {
        if (!mounted) return;
        setState(() {
          _progressDone = done;
          _progressTotal = total;
          _currentArchive = current;
        });
      },
    );
    if (!mounted) return;
    setState(() {
      _report = report;
      _loading = false;
    });
  }

  static String _fmt(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(0)} KB';
    return '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
  }

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    if (_loading) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 18),
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const SizedBox(
                height: 20,
                width: 20,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
              const SizedBox(height: 9),
              Text(
                _progressTotal == 0
                    ? '正在读取归档…'
                    : '已扫描 $_progressDone/$_progressTotal 个归档'
                        '${_currentArchive.isEmpty ? '' : ' · $_currentArchive'}',
                style: TextStyle(
                  fontSize: 10.5,
                  color: a7.t3,
                  fontFamily: 'Inter',
                ),
              ),
            ],
          ),
        ),
      );
    }
    final report = _report;
    final hits = report?.hits ?? const <ArchiveSearchHit>[];
    final failures = report?.failures ?? const [];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          hits.isEmpty
              ? '在 ${report?.scannedArchives ?? 0} 个归档中未找到匹配项'
              : '在 ${report?.scannedArchives ?? 0} 个归档中找到 ${hits.length} 个匹配项'
                  ' · 检索 ${report?.contentEntriesScanned ?? 0} 个条目'
                  ' · 索引命中 ${report?.indexHits ?? 0}'
                  ' · 新解析 ${report?.reparsedEntries ?? 0}',
          style: TextStyle(fontSize: 11.5, color: a7.t3, fontFamily: 'Inter'),
        ),
        if (failures.isNotEmpty) ...[
          const SizedBox(height: 8),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              A7Icon(A7Icons.alert, size: 12, color: a7.amber),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '${failures.length} 个归档无法读取（未计入结果）：'
                  '${failures.take(3).map((f) => '${f.archive}（${f.error}）').join('；')}',
                  style: TextStyle(
                      fontSize: 10.5,
                      height: 1.5,
                      color: a7.amber,
                      fontFamily: 'Inter'),
                ),
              ),
            ],
          ),
        ],
        if ((report?.skipped.length ?? 0) > 0) ...[
          const SizedBox(height: 8),
          Text(
            '${report!.skipped.length} 个条目未检索：'
            '${report.skipped.take(2).join('；')}',
            style: TextStyle(
              fontSize: 10.5,
              height: 1.5,
              color: a7.t4,
              fontFamily: 'Inter',
            ),
          ),
        ],
        const SizedBox(height: 12),
        for (final h in hits.take(30))
          A7WizardBlocks._searchRow(
            context,
            name: h.entry.name,
            archive: h.archiveName,
            size: _fmt(h.entry.size),
            detail: h.snippet.isEmpty ? h.entry.path : h.snippet,
            matchLabel: switch (h.field) {
              ArchiveMatchField.name => '文件名',
              ArchiveMatchField.content => '正文',
              ArchiveMatchField.metadata => '元数据',
            },
            onTap: () => showDialog<void>(
              context: context,
              builder: (_) => ArchiveEntryPreviewDialog(
                archivePath: h.archivePath,
                entryPath: h.entry.path,
                entryName: h.entry.name,
                password: _password,
              ),
            ),
          ),
        if (hits.length > 30)
          Text(
            '仅显示前 30 条，共 ${hits.length} 条'
            '${report == null ? '' : ' · ${report.elapsed.inMilliseconds} ms'}',
            style: TextStyle(fontSize: 10.5, color: a7.t4, fontFamily: 'Inter'),
          ),
      ],
    );
  }
}

class _ArchiveEntryPreview extends StatefulWidget {
  final String archivePath;
  final String entryPath;
  final String entryName;

  const _ArchiveEntryPreview({
    required this.archivePath,
    required this.entryPath,
    required this.entryName,
  });

  @override
  State<_ArchiveEntryPreview> createState() => _ArchiveEntryPreviewState();
}

class _ArchiveEntryPreviewState extends State<_ArchiveEntryPreview> {
  late Future<List<int>> _future;
  static const _images = {'png', 'jpg', 'jpeg', 'gif', 'bmp', 'webp'};

  String get _ext {
    final name = widget.entryName.toLowerCase();
    final dot = name.lastIndexOf('.');
    return dot >= 0 ? name.substring(dot + 1) : '';
  }

  @override
  void initState() {
    super.initState();
    _future = _load();
  }

  Future<List<int>> _load() => context.read<AppState>().service.readInside(
        widget.archivePath,
        widget.entryPath,
        maxBytes: 2 * 1024 * 1024,
      );

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    return Dialog(
      backgroundColor: Colors.transparent,
      child: Container(
        width: 760,
        constraints: const BoxConstraints(maxHeight: 620),
        decoration: BoxDecoration(
          color: a7.panel,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: a7.line),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 12, 10, 10),
              child: Row(
                children: [
                  A7Icon(A7Icons.eye, size: 15, color: a7.brand),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      widget.entryName,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                        color: a7.t1,
                        fontFamily: 'Inter',
                      ),
                    ),
                  ),
                  A7IconButton(
                    icon: A7Icons.x,
                    size: 28,
                    tooltip: '关闭',
                    onTap: () => Navigator.pop(context),
                  ),
                ],
              ),
            ),
            Divider(height: 1, color: a7.line),
            Flexible(
              child: FutureBuilder<List<int>>(
                future: _future,
                builder: (context, snapshot) {
                  if (snapshot.connectionState != ConnectionState.done) {
                    return const Padding(
                      padding: EdgeInsets.all(32),
                      child: CircularProgressIndicator(strokeWidth: 2),
                    );
                  }
                  final bytes = snapshot.data ?? const <int>[];
                  if (bytes.isEmpty) {
                    return Padding(
                      padding: const EdgeInsets.all(24),
                      child: Text(
                        '无法读取该条目，或文件为空。',
                        style: TextStyle(color: a7.t3),
                      ),
                    );
                  }
                  if (_images.contains(_ext)) {
                    return Padding(
                      padding: const EdgeInsets.all(14),
                      child: Image.memory(
                        Uint8List.fromList(bytes),
                        fit: BoxFit.contain,
                        errorBuilder: (_, __, ___) =>
                            _binaryInfo(context, bytes.length),
                      ),
                    );
                  }
                  return SingleChildScrollView(
                    padding: const EdgeInsets.all(14),
                    child: SelectableText(
                      utf8.decode(bytes, allowMalformed: true),
                      style: TextStyle(
                        fontSize: 11.5,
                        height: 1.55,
                        color: a7.t2,
                        fontFamily: 'JetBrains Mono',
                        fontFamilyFallback: const [
                          'Menlo',
                          'Consolas',
                          'monospace'
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _binaryInfo(BuildContext context, int length) {
    final a7 = context.a7;
    return Padding(
      padding: const EdgeInsets.all(24),
      child: Text(
        '二进制条目，已读取前 ${AppState.fmtBytes(length)}；该格式不支持内嵌渲染。',
        style: TextStyle(color: a7.t3),
      ),
    );
  }
}

/// 解压前安全扫描：基于 listInside 的真实条目分析风险，而非写死结论。
class _SecScan extends StatefulWidget {
  final String path;

  const _SecScan({required this.path});

  @override
  State<_SecScan> createState() => _SecScanState();
}

class _SecScanState extends State<_SecScan> {
  List<(String icon, String label, String detail, bool ok)>? _rows;
  bool _loading = false;
  bool _blocking = false;

  /// 读取归档结构失败：必须如实提示，不能渲染「全部通过」。
  String? _readError;

  @override
  void initState() {
    super.initState();
    _scan();
  }

  @override
  void didUpdateWidget(covariant _SecScan old) {
    super.didUpdateWidget(old);
    if (old.path != widget.path) _scan();
  }

  Future<void> _scan() async {
    final path = widget.path;
    if (path.isEmpty) {
      setState(() => _rows = null);
      return;
    }
    setState(() {
      _loading = true;
      _rows = null;
      _readError = null;
      _blocking = false;
    });
    final st = context.read<AppState>();
    final result = await const ArchiveSecurityScanner().scan(
      st.service,
      path,
    );
    if (!mounted) return;
    setState(() {
      _rows = [
        for (final f in result.findings)
          (
            f.severity == SecuritySeverity.info ? 'check' : 'alert',
            f.label,
            f.detail,
            f.severity == SecuritySeverity.info,
          ),
      ];
      _loading = false;
      _blocking = result.blocking;
    });
  }

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    final rows = _rows;
    final warnCount = rows?.where((r) => !r.$4).length ?? 0;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            A7Icon(A7Icons.shield, size: 13, color: a7.brand),
            const SizedBox(width: 6),
            Text(
              '安全扫描（解压前自动进行）',
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
                color: a7.t2,
                fontFamily: 'Inter',
              ),
            ),
          ],
        ),
        const SizedBox(height: 9),
        Container(
          decoration: BoxDecoration(
            borderRadius: A7Radius.mB,
            border: Border.all(color: a7.line),
            color: a7.panel2,
          ),
          child: Column(
            children: [
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
                decoration: BoxDecoration(
                  border: Border(bottom: BorderSide(color: a7.line2)),
                ),
                child: Row(
                  children: [
                    A7Icon(A7Icons.shield, size: 13, color: a7.t3),
                    const SizedBox(width: 7),
                    Expanded(
                      child: Text(
                        '归档安全检测',
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w700,
                          color: a7.t1,
                          fontFamily: 'Inter',
                        ),
                      ),
                    ),
                    if (_loading)
                      Text('扫描中…',
                          style: TextStyle(
                              fontSize: 9.5, color: a7.t3, fontFamily: 'Inter'))
                    else if (_readError != null)
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 7, vertical: 2),
                        decoration: BoxDecoration(
                          color: a7.amberSoft,
                          borderRadius: BorderRadius.circular(5),
                        ),
                        child: Text(
                          '未扫描',
                          style: TextStyle(
                            fontSize: 9.5,
                            fontWeight: FontWeight.w700,
                            color: a7.amber,
                            fontFamily: 'Inter',
                          ),
                        ),
                      )
                    else if (rows != null)
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 7, vertical: 2),
                        decoration: BoxDecoration(
                          color: _blocking
                              ? a7.red.withValues(alpha: 0.12)
                              : (warnCount == 0 ? a7.greenSoft : a7.amberSoft),
                          borderRadius: BorderRadius.circular(5),
                        ),
                        child: Text(
                          _blocking
                              ? '检测到高风险'
                              : (warnCount == 0 ? '未发现问题' : '$warnCount 项需注意'),
                          style: TextStyle(
                            fontSize: 9.5,
                            fontWeight: FontWeight.w700,
                            color: _blocking
                                ? a7.red
                                : (warnCount == 0 ? a7.green : a7.amber),
                            fontFamily: 'Inter',
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              if (rows == null)
                Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 11, vertical: 12),
                  child: Row(
                    children: [
                      A7Icon(
                        _readError != null ? A7Icons.alert : A7Icons.clock,
                        size: 12,
                        color: _readError != null ? a7.amber : a7.t3,
                      ),
                      const SizedBox(width: 7),
                      Expanded(
                        child: Text(
                          _readError ??
                              (widget.path.isEmpty
                                  ? '请先选择归档文件，选择后自动扫描'
                                  : '正在读取归档结构…'),
                          style: TextStyle(
                              fontSize: 10.5,
                              color: _readError != null ? a7.amber : a7.t3,
                              fontFamily: 'Inter'),
                        ),
                      ),
                    ],
                  ),
                )
              else
                for (final r in rows)
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
                    decoration: BoxDecoration(
                      border: Border(bottom: BorderSide(color: a7.line2)),
                    ),
                    child: Row(
                      children: [
                        A7Icon(r.$1,
                            size: 12, color: r.$4 ? a7.green : a7.amber),
                        const SizedBox(width: 8),
                        Expanded(
                          flex: 3,
                          child: Text(
                            r.$2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                                fontSize: 10.5,
                                color: a7.t2,
                                fontFamily: 'Inter'),
                          ),
                        ),
                        Expanded(
                          flex: 4,
                          child: Text(
                            r.$3,
                            overflow: TextOverflow.ellipsis,
                            textAlign: TextAlign.right,
                            style: TextStyle(
                              fontSize: 10,
                              color: r.$4 ? a7.t3 : a7.amber,
                              fontFamily: 'Inter',
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
            ],
          ),
        ),
      ],
    );
  }
}

/// 解压密码 assist：自动探测加密 → 密码本自动填入 → 诚实提示。
/// 不再让用户面对一个不知是否需要密码的空密码框。
class _ExtractCryptoAssist extends StatefulWidget {
  const _ExtractCryptoAssist({required this.values, required this.onChanged});

  final WizardValues values;
  final VoidCallback onChanged;

  @override
  State<_ExtractCryptoAssist> createState() => _ExtractCryptoAssistState();
}

class _ExtractCryptoAssistState extends State<_ExtractCryptoAssist> {
  String? _archive;
  bool? _encrypted;
  bool _filled = false;

  @override
  void initState() {
    super.initState();
    _probe();
  }

  @override
  void didUpdateWidget(covariant _ExtractCryptoAssist oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.values.path('f') != _archive) {
      _probe();
      setState(() {});
    }
  }

  void _probe() {
    final a = widget.values.path('f');
    _archive = a;
    _encrypted = null;
    _filled = false;
    if (a == null || a.isEmpty) return;
    final st = context.read<AppState>();
    st.service.isEncrypted(a).then((enc) async {
      if (!mounted) return;
      if (!enc) {
        setState(() => _encrypted = false);
        return;
      }
      String? pw;
      try {
        pw = await st.lookupVaultEntry(a);
      } catch (_) {}
      if (!mounted) return;
      final got = pw != null && pw.isNotEmpty;
      setState(() {
        _encrypted = true;
        _filled = got;
      });
      if (got) {
        widget.values.setValue('pw', pw);
        widget.onChanged();
      }
    }).catchError((Object _) {
      if (mounted) setState(() => _encrypted = null);
    });
  }

  @override
  Widget build(BuildContext context) {
    final enc = _encrypted;
    if (enc == null) {
      // 探测中：给一个可见状态（也保证测试 settle 有帧可等）。
      if (_archive == null || _archive!.isEmpty) {
        return const SizedBox.shrink();
      }
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 6),
        child: SizedBox(
          width: 14,
          height: 14,
          child: CircularProgressIndicator(strokeWidth: 1.5),
        ),
      );
    }
    if (!enc) {
      return const A7Note(text: '该归档未加密，无需密码。');
    }
    return A7Note(
      text:
          _filled ? '检测到加密归档，已从密码本自动填入密码。' : '检测到加密归档：请输入密码，或点下方「从密码本查找」尝试匹配。',
      tone: _filled ? null : context.a7.amber,
      icon: _filled ? 'check' : 'keylock',
    );
  }
}

/// 自建服务器分享结果：由用户自己的服务端生成链接。
class _RemoteShareResult extends StatefulWidget {
  const _RemoteShareResult({required this.sourcePath});

  final String? sourcePath;

  @override
  State<_RemoteShareResult> createState() => _RemoteShareResultState();
}

class _RemoteShareResultState extends State<_RemoteShareResult> {
  String? _serverId;
  bool _busy = false;
  String? _message;
  RemoteShare? _share;
  int _done = 0;
  int _total = 0;

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    final st = context.watch<AppState>();
    final servers =
        st.remoteServers.where((s) => s.kind != RemoteKind.webdav).toList();

    if (servers.isEmpty) {
      return A7WizardBlocks.unavailableResult(
        context,
        feature: '分享链接',
        reason: st.remoteServers.isEmpty
            ? '尚未配置自建服务器。请到「设置 → 自建服务器」添加 WebDAV / S3 兼容 / '
                'Nextcloud 服务，之后即可在这里上传归档并由你的服务器生成真实链接。'
                '当前版本不会给出虚构的链接与提取码。'
            : '已配置的服务器中，只有 S3 兼容与 Nextcloud 能生成分享链接；'
                'WebDAV 服务端不提供原生分享 API。请添加上述两类服务器，或到服务端手动分享。',
      );
    }

    _serverId ??= servers.first.id;
    final source = widget.sourcePath;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '上传到你自己的服务器',
          style: TextStyle(
            fontSize: 15,
            fontWeight: FontWeight.w700,
            color: a7.t1,
            fontFamily: 'Inter',
          ),
        ),
        const SizedBox(height: 10),
        Text(
          source == null || source.isEmpty ? '未选择文件' : source,
          style: TextStyle(fontSize: 11, color: a7.t3, fontFamily: 'Inter'),
        ),
        const SizedBox(height: 14),
        DropdownButtonFormField<String>(
          value: _serverId,
          decoration: const InputDecoration(
            labelText: '服务器',
            border: OutlineInputBorder(),
            isDense: true,
          ),
          items: [
            for (final s in servers)
              DropdownMenuItem(
                  value: s.id, child: Text('${s.name} · ${s.kind.label}')),
          ],
          onChanged: (v) => setState(() {
            _serverId = v;
            _share = null;
            _message = null;
          }),
        ),
        const SizedBox(height: 14),
        FilledButton(
          onPressed:
              _busy || source == null || source.isEmpty || _serverId == null
                  ? null
                  : () => _upload(st, source),
          child: Text(_busy ? '上传中…' : '上传并生成链接'),
        ),
        if (_busy && _total > 0) ...[
          const SizedBox(height: 10),
          LinearProgressIndicator(value: _done / _total),
          const SizedBox(height: 4),
          Text(
            '${(_done / 1024 / 1024).toStringAsFixed(1)} / '
            '${(_total / 1024 / 1024).toStringAsFixed(1)} MB',
            style: TextStyle(fontSize: 11, color: a7.t3),
          ),
        ],
        if (_message != null) ...[
          const SizedBox(height: 12),
          A7Note(text: _message!, tone: a7.amber, icon: 'alert'),
        ],
        if (_share != null) ...[
          const SizedBox(height: 14),
          SelectableText(
            _share!.url,
            style: TextStyle(
              fontSize: 12,
              color: a7.brand,
              fontFamily: 'Inter',
            ),
          ),
          const SizedBox(height: 8),
          TextButton.icon(
            icon: const Icon(Icons.copy, size: 14),
            label: const Text('复制链接'),
            onPressed: () {
              Clipboard.setData(ClipboardData(text: _share!.url));
              st.showToast('分享链接已复制');
            },
          ),
          Text(
            _share!.note,
            style: TextStyle(fontSize: 11, color: a7.t3),
          ),
        ],
      ],
    );
  }

  Future<void> _upload(AppState st, String source) async {
    final name = source.split(RegExp(r'[\\/]')).last;
    final remoteName = '${DateTime.now().millisecondsSinceEpoch}-$name';
    setState(() {
      _busy = true;
      _message = null;
      _share = null;
      _done = 0;
      _total = 0;
    });
    final result = await st.uploadToRemote(
      serverId: _serverId!,
      localPath: source,
      remoteName: remoteName,
      onProgress: (done, total) {
        if (!mounted) return;
        setState(() {
          _done = done;
          _total = total;
        });
      },
    );
    if (!mounted) return;
    setState(() {
      _busy = false;
      if (result.ok) {
        _share = result.data;
        if (result.data == null) _message = '归档已上传到你的服务器。';
      } else {
        _message = result.error;
      }
    });
  }
}
