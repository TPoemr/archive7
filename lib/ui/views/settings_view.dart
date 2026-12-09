import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/router.dart';
import '../../core/state/app_state.dart';
import '../../core/sync/sync_center_state.dart';
import '../../core/theme/theme_extension.dart';
import '../../core/theme/tokens.dart';
import '../../engine/compression_memory_guard.dart';
import '../../core/files/archive_version_service.dart';
import '../../core/files/file_undo_history.dart';
import '../../core/preset/preset_repository.dart';
import '../../core/remote/models.dart';
import '../../core/remote/google_drive_storage.dart';
import '../../core/remote/oauth.dart';
import '../../core/remote/one_drive_storage.dart';
import '../../core/remote/remote_storage.dart';
import '../../core/remote/s3_storage.dart';
import '../../core/remote/smb_storage.dart';
import '../../core/remote/webdav_storage.dart';
import '../../core/search/bundled_tool_resolver.dart';
import '../../core/remote/nextcloud_storage.dart';
import '../../core/search/archive_text_index.dart';
import '../widgets/ocr_pack_dialog.dart';
import '../../core/update/update_installer.dart';
import '../../core/update/update_service.dart';
import '../../core/update/version.dart';
import '../../engine/engine_factory.dart';
import '../icons/a7_icons.dart';
import '../widgets/controls.dart';
import '../widgets/file_table.dart';

class A7SettingsView extends StatelessWidget {
  const A7SettingsView({super.key});

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    final st = context.watch<AppState>();

    return ListView(
      padding: const EdgeInsets.all(18),
      children: [
        Text(
          '设置',
          style: TextStyle(
            fontSize: 20,
            fontWeight: FontWeight.w700,
            letterSpacing: -0.4,
            color: a7.t1,
            fontFamily: 'Inter',
          ),
        ),
        const SizedBox(height: 16),

        // 外观个性化
        _group(context, '外观个性化', A7Icons.palette, [
          _row(
            context,
            icon: A7Icons.palette,
            title: '强调色',
            sub: '选择应用的品牌主色',
            trailing: _swatches(context),
          ),
          _row(
            context,
            icon: A7Icons.list,
            title: '界面密度',
            sub: '调整列表行高与间距',
            trailing: A7Segmented(
              options: const ['紧凑', '舒适'],
              selected: st.compactDensity ? 0 : 1,
              onChanged: (i) => st.setDensity(i == 0),
            ),
          ),
          _row(
            context,
            icon: A7Icons.type,
            title: '字号缩放',
            sub: '全局文字大小',
            trailing: A7Segmented(
              options: const ['90%', '100%', '110%'],
              selected: st.textScale == 0.9 ? 0 : (st.textScale == 1.1 ? 2 : 1),
              onChanged: (i) => st.setTextScale([0.9, 1.0, 1.1][i]),
            ),
          ),
          _row(
            context,
            icon: A7Icons.moon,
            title: '深色主题',
            sub: '切换明暗外观',
            trailing:
                A7Toggle(value: st.isDark, onChanged: (_) => st.toggleTheme()),
          ),
        ]),

        // 归档引擎（后端状态）
        _group(context, '归档引擎', A7Icons.package, [
          _row(
            context,
            icon: A7Icons.package,
            title: '当前后端',
            sub: st.backendName,
            trailing: A7Tag(
              text: st.backendReady ? '已就绪' : '降级模式',
              color: st.backendReady ? a7.green : a7.amber,
            ),
          ),
          _row(
            context,
            icon: A7Icons.list,
            title: '支持格式',
            sub: st.backendFormats.isEmpty
                ? '—'
                : '${st.backendFormats.length} 种',
            trailing: Text(
              st.backendFormats.take(4).join(' · '),
              style: TextStyle(fontSize: 11, color: a7.t3, fontFamily: 'Inter'),
            ),
          ),
          _compressionMemoryRow(context, st),
          const _EngineProbe(),
        ]),

        // 监控与安全
        _group(context, '监控与安全', A7Icons.shield, [
          _row(
            context,
            icon: A7Icons.wifi,
            title: '后台文件监控',
            sub: st.watchSupported
                ? (st.watchEnabled
                    ? '监控中 · ${st.watchPaths.length} 个目录'
                    : '监控目录变化并自动刷新列表')
                : '当前平台不支持文件监控',
            trailing: A7Toggle(
              value: st.watchEnabled && st.watchSupported,
              enabled: st.watchSupported,
              onChanged: (v) =>
                  v ? st.startWatching(st.currentDir) : st.stopWatching(),
            ),
          ),
          _row(
            context,
            icon: A7Icons.key,
            title: '密码本',
            sub: st.vaultAvailable
                ? '归档密码存入系统密钥环（${st.vaultEntries.length} 条）'
                : '未检测到系统密钥环服务',
            trailing: A7Tag(
              text: st.vaultAvailable ? '已接入' : '不可用',
              color: st.vaultAvailable ? a7.green : a7.amber,
            ),
          ),
        ]),

        // 安全与隐私
        _group(context, '安全与隐私', A7Icons.shield, [
          _row(
            context,
            icon: A7Icons.lock,
            title: '归档加密能力',
            sub: st.encryptionCapabilitySummary,
            trailing: A7Tag(
              text: st.archiveFormats.contains('7z')
                  ? '7z AES-256'
                  : (st.archiveFormats.contains('zip') ? 'ZIP 加密' : '不可用'),
              color: st.canCreateEncryptedArchive ? a7.green : a7.amber,
            ),
          ),
          _row(
            context,
            icon: A7Icons.eyeoff,
            title: '隐私模式',
            sub: '模糊显示敏感文件名与哈希',
            trailing: A7Toggle(
                value: st.privacyMode, onChanged: (_) => st.togglePrivacy()),
          ),
          _row(
            context,
            icon: A7Icons.shield,
            title: '完整性校验脉冲',
            sub: st.integrityPulse
                ? '每 ${st.pulseInterval} 秒后台校验已打开归档（${st.integrity.resultCount} 条结果）'
                : '已关闭 · 状态栏不显示校验状态',
            trailing: A7Toggle(
              value: st.integrityPulse,
              onChanged: st.setIntegrityPulse,
            ),
          ),
        ]),

        // 系统集成
        _group(context, '数据与上限管理', A7Icons.database, [
          _row(
            context,
            icon: A7Icons.list,
            title: '任务历史保留',
            sub: '超出上限自动丢弃最旧记录',
            trailing: A7Segmented(
              options: const ['50', '100', '200', '500'],
              selected:
                  [50, 100, 200, 500].indexOf(st.taskHistoryCap).clamp(0, 3),
              onChanged: (i) => st.setTaskHistoryCap([50, 100, 200, 500][i]),
            ),
          ),
          _row(
            context,
            icon: A7Icons.refresh,
            title: '撤销历史保留',
            sub: '跨重启持久化的事务数上限',
            trailing: A7Segmented(
              options: const ['10', '20', '50', '100'],
              selected:
                  [10, 20, 50, 100].indexOf(st.undoMaxEntries).clamp(0, 3),
              onChanged: (i) => st.setUndoMaxEntries([10, 20, 50, 100][i]),
            ),
          ),
          _row(
            context,
            icon: A7Icons.list,
            title: '撤销历史管理',
            sub: '查看事务、单条删除或按时间/数量清理',
            trailing: A7ToolButton(
              label: '管理',
              icon: A7Icons.list,
              onTap: () => _showUndoHistory(context, st),
            ),
          ),
          _row(
            context,
            icon: A7Icons.trash,
            title: '清空撤销历史',
            sub: '删除全部撤销/重做快照，不可恢复',
            trailing: A7ToolButton(
              label: '清空',
              icon: A7Icons.trash,
              onTap: () => _confirmClearUndo(context, st),
            ),
          ),
          _row(
            context,
            icon: A7Icons.copyall,
            title: '二进制比较读取上限',
            sub: '每文件读取头部字节数',
            trailing: A7Segmented(
              options: const ['64K', '256K', '1M', '4M'],
              selected:
                  [64, 256, 1024, 4096].indexOf(st.compareMaxKb).clamp(0, 3),
              onChanged: (i) => st.setCompareMaxKb([64, 256, 1024, 4096][i]),
            ),
          ),
          _row(
            context,
            icon: A7Icons.copyall,
            title: '比较差异行上限',
            sub: '超出部分截断并提示',
            trailing: A7Segmented(
              options: const ['512', '2048', '8192'],
              selected:
                  [512, 2048, 8192].indexOf(st.compareMaxRows).clamp(0, 2),
              onChanged: (i) => st.setCompareMaxRows([512, 2048, 8192][i]),
            ),
          ),
          _row(
            context,
            icon: A7Icons.search,
            title: '搜索单文件上限',
            sub: '超过该大小的归档内文件跳过正文索引',
            trailing: A7Segmented(
              options: const ['16M', '64M', '256M', '1G'],
              selected:
                  [16, 64, 256, 1024].indexOf(st.searchMaxFileMb).clamp(0, 3),
              onChanged: (i) => st.setSearchMaxFileMb([16, 64, 256, 1024][i]),
            ),
          ),
          _row(
            context,
            icon: A7Icons.image,
            title: '扫描 PDF OCR 页数',
            sub: '仅对无文本层的扫描页生效',
            trailing: A7Segmented(
              options: const ['10', '20', '50', '200'],
              selected: [10, 20, 50, 200].indexOf(st.ocrMaxPages).clamp(0, 3),
              onChanged: (i) => st.setOcrMaxPages([10, 20, 50, 200][i]),
            ),
          ),
          _row(
            context,
            icon: A7Icons.type,
            title: 'OCR 语言包',
            sub: st.availableOcrLanguages.isEmpty
                ? '未安装 · 使用 OCR 功能时按需下载'
                : '已装 ${st.availableOcrLanguages.length} 种：${_ocrLanguageSummary(st)}',
            trailing: A7ToolButton(
              label: st.availableOcrLanguages.isEmpty ? '下载' : '管理',
              icon: A7Icons.type,
              onTap: () => _showOcrLanguages(context, st),
            ),
          ),
          _row(
            context,
            icon: A7Icons.database,
            title: '全文搜索索引',
            sub: '查看/清理已索引归档的持久化台账',
            trailing: A7ToolButton(
              label: '管理',
              icon: A7Icons.database,
              onTap: () => _showIndexManager(context, st),
            ),
          ),
          _row(
            context,
            icon: A7Icons.clock,
            title: '版本每归档保留',
            sub: '集中仓库超出条数/天数/体积自动清理',
            trailing: A7Segmented(
              options: const ['3', '5', '10', '20'],
              selected: [3, 5, 10, 20].indexOf(st.versionKeepLast).clamp(0, 3),
              onChanged: (i) => st.setVersionKeepLast([3, 5, 10, 20][i]),
            ),
          ),
          _row(
            context,
            icon: A7Icons.database,
            title: '归档版本仓库',
            sub: '集中存储编辑备份；查看/删除/按策略清理',
            trailing: A7ToolButton(
              label: '管理',
              icon: A7Icons.database,
              onTap: () => _showVersionRepo(context, st),
            ),
          ),
        ]),

        _group(context, '系统集成', A7Icons.command, [
          _row(
            context,
            icon: A7Icons.layers,
            title: '拖拽打包',
            sub: st.dragPack ? '把文件拖到文件列表即可快速压缩' : '已关闭',
            trailing: A7Toggle(
              value: st.dragPack,
              onChanged: st.setDragPack,
            ),
          ),
          _row(
            context,
            icon: A7Icons.command,
            title: '右键菜单集成',
            sub: st.contextMenu ? '在文件管理器中直接「解压到此处 / 校验完整性」' : '已关闭',
            trailing: A7Toggle(
              value: st.contextMenu,
              onChanged: st.setContextMenu,
            ),
          ),
          _row(
            context,
            icon: A7Icons.folder,
            title: '文件管理器扩展',
            sub: st.fileManagerExt
                ? (st.integrationStatus['nautilus'] == true
                    ? 'Nautilus 右键菜单已加载'
                    : '扩展脚本已写入，但缺少 nautilus-python 或 Nautilus 4')
                : '已关闭',
            trailing: A7Toggle(
              value: st.fileManagerExt,
              onChanged: st.setFileManagerExt,
            ),
          ),
          _row(
            context,
            icon: A7Icons.eye,
            title: '悬浮快速入口',
            sub: st.quickEntry ? '右下角悬浮条，可拖动到任意位置' : '已关闭',
            trailing: A7Toggle(
              value: st.quickEntry,
              onChanged: st.setQuickEntry,
            ),
          ),
          _row(
            context,
            icon: A7Icons.info,
            title: '集成状态',
            sub: _integrationSummary(st),
            trailing: A7Tag(
              text: (st.integrationStatus['desktop'] == true ||
                      st.integrationStatus['nautilus'] == true)
                  ? '已安装'
                  : '未安装',
              color: (st.integrationStatus['desktop'] == true ||
                      st.integrationStatus['nautilus'] == true)
                  ? a7.green
                  : a7.t4,
            ),
          ),
        ]),

        // 无障碍
        _group(context, '无障碍', A7Icons.contrast, [
          _row(
            context,
            icon: A7Icons.contrast,
            title: '高对比度模式',
            sub: '提升文字与边框对比，便于阅读',
            trailing: A7Toggle(
                value: st.highContrast, onChanged: (_) => st.toggleContrast()),
          ),
          _row(
            context,
            icon: A7Icons.command,
            title: '键盘导航',
            sub: st.keyboardNav ? '方向键移动 · Enter 打开 · Ctrl/⌘+/ 查看全部快捷键' : '已关闭',
            trailing: A7Toggle(
              value: st.keyboardNav,
              onChanged: st.setKeyboardNav,
            ),
          ),
          _row(
            context,
            icon: A7Icons.eye,
            title: '减少动态效果',
            sub: st.reduceMotion ? '所有动画已降为 0ms' : '降低动画与过渡速度',
            trailing: A7Toggle(
              value: st.reduceMotion,
              onChanged: st.setReduceMotion,
            ),
          ),
        ]),

        // 自建服务器（BYOS：用户自己的服务器，官方不运营）
        _group(context, '自建服务器', A7Icons.wifi, [
          _row(
            context,
            icon: A7Icons.wifi,
            title: '连接你的服务器',
            sub: st.remoteServers.isEmpty
                ? '支持 WebDAV / S3 兼容 / Nextcloud，数据始终留在你的服务器'
                : '${st.remoteServers.length} 个服务器 · 凭据'
                    '${st.remoteCredentialPersistent ? '存系统密钥环' : '仅本次会话有效'}',
            trailing: FilledButton(
              onPressed: () => _showRemoteServerDialog(context, st),
              child: const Text('添加'),
            ),
          ),
          for (final server in st.remoteServers)
            _row(
              context,
              icon: A7Icons.package,
              title: server.name,
              sub: '${server.kind.label} · ${server.baseUrl}',
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  IconButton(
                    tooltip: '编辑',
                    icon: const Icon(Icons.edit_outlined, size: 16),
                    onPressed: () => _showRemoteServerDialog(
                      context,
                      st,
                      existing: server,
                    ),
                  ),
                  IconButton(
                    tooltip: '删除',
                    icon: const Icon(Icons.delete_outline, size: 16),
                    onPressed: () async {
                      await st.removeRemoteServer(server.id);
                      if (context.mounted) {
                        st.showToast('已移除服务器：${server.name}');
                      }
                    },
                  ),
                ],
              ),
            ),
        ]),

        // 在线预设市场（远程索引 + 内容完整性签名）
        _group(context, '在线预设市场', A7Icons.star, [
          _row(
            context,
            icon: A7Icons.star,
            title: '市场索引地址',
            sub: st.presetMarketSnapshot == null
                ? '填写后可从社区索引一键安装压缩预设；索引可带签名防篡改'
                : '${st.presetMarketSnapshot!.total} 个预设 · '
                    '${_signatureLabel(st.presetMarketSignature)}',
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextButton(
                  onPressed: st.presetMarketLoading
                      ? null
                      : () => _showPresetMarketDialog(context, st),
                  child: const Text('浏览市场'),
                ),
                const SizedBox(width: 4),
                FilledButton(
                  onPressed: st.presetMarketLoading
                      ? null
                      : () => _editPresetMarketUrl(context, st),
                  child: Text(st.presetMarketLoading ? '获取中…' : '设置地址'),
                ),
              ],
            ),
          ),
          if (st.presetMarketError != null)
            _row(
              context,
              icon: A7Icons.alert,
              title: '上次获取失败',
              sub: st.presetMarketError!,
              trailing: A7Tag(text: '未生效', color: a7.red),
            ),
          if (st.unsupportedMarketCount > 0)
            _row(
              context,
              icon: A7Icons.alert,
              title: '有 ${st.unsupportedMarketCount} 个预设不适用于当前后端',
              sub: '这些预设要求的压缩格式本机不可用，已标记为不可安装',
              trailing: A7Tag(text: '需更高版本', color: a7.amber),
            ),
        ]),

        // AI 分析（默认本地确定性分析；自带模型服务需用户自己配置）
        _group(context, 'AI 分析', A7Icons.activity, [
          _row(
            context,
            icon: A7Icons.activity,
            title: '本地智能分析',
            sub: '基于文件名、大小与压缩率给出建议，不读取归档内容、不联网；在「洞察」页查看',
            trailing: A7Tag(text: '默认开启', color: a7.green),
          ),
          _row(
            context,
            icon: A7Icons.wifi,
            title: '自带模型服务（可选）',
            sub: st.aiService.enabled
                ? '已启用：${st.aiService.endpoint}（只发送元数据）'
                : '未配置：仅使用本地分析；密钥只存系统密钥环',
            trailing: OutlinedButton(
              onPressed: () => _configureAi(context, st),
              child: const Text('配置'),
            ),
          ),
        ]),

        // 诊断与反馈（本机落盘，不自动上传）
        _group(context, '诊断与反馈', A7Icons.activity, [
          _row(
            context,
            icon: A7Icons.activity,
            title: '崩溃报告',
            sub: '最近 ${st.crashCount} 条；异常自动记入本机日志，路径与凭据已脱敏',
            trailing: A7Tag(
              text: st.hadPendingCrash ? '有未处理异常' : '正常',
              color: st.hadPendingCrash ? a7.amber : a7.green,
            ),
          ),
          _row(
            context,
            icon: A7Icons.package,
            title: '导出诊断包',
            sub: '包含脱敏日志、设置与依赖状态；不会自动上传',
            trailing: OutlinedButton(
              onPressed: () async {
                try {
                  final file = await st.exportDiagnosticBundle();
                  if (context.mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(content: Text('已导出：${file.path}')),
                    );
                  }
                } catch (e) {
                  if (context.mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(content: Text('导出失败：$e')),
                    );
                  }
                }
              },
              child: const Text('导出'),
            ),
          ),
        ]),

        // 本地服务（无需云服务器）
        _group(context, '本地服务', A7Icons.wifi, [
          _row(
            context,
            icon: A7Icons.wifi,
            title: '嵌入式 WebDAV',
            sub: st.localWebDavRunning
                ? '运行中：${st.localWebDavEndpoint}（根目录 ${st.localServices.root}）'
                : '未启动：在本机提供 WebDAV，供归档备份与远程访问使用',
            trailing: FilledButton.tonal(
              onPressed: () async {
                final info = await st.toggleLocalWebDav();
                if (context.mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(content: Text('${info.name}：${info.status}')),
                  );
                }
              },
              child: Text(st.localWebDavRunning ? '停止' : '启动'),
            ),
          ),
          _row(
            context,
            icon: A7Icons.info,
            title: '其他本地服务',
            sub: 'MinIO / SMB / 发布服务由外部进程提供；应用只读取地址与状态，不伪造"已连接"',
            trailing: A7Tag(text: 'BYOS', color: a7.t3),
          ),
        ]),

        // 软件更新（Ed25519 签名 + SHA-256 双校验）
        _group(context, '软件更新', A7Icons.package, [
          _row(
            context,
            icon: A7Icons.package,
            title: '当前版本',
            sub: '${AppVersion.current}（构建 ${AppVersion.currentBuild}）'
                '${UpdateService.trustedKeys.isEmpty ? ' · 未内置更新公钥，检查更新已禁用' : ''}'
                '${st.updateMessage.isEmpty ? '' : ' · ${st.updateMessage}'}',
            trailing: FilledButton(
              onPressed: UpdateService.trustedKeys.isEmpty
                  ? null
                  : () => _checkUpdate(context, st),
              child: Text(st.updateChecking ? '检查中…' : '检查更新'),
            ),
          ),
          _row(
            context,
            icon: A7Icons.key,
            title: '更新包校验',
            sub: '只安装同时通过 SHA-256 与 Ed25519 验签的包；'
                '任一环节失败都会删除已下载文件',
            trailing: A7Tag(
              text: UpdateService.trustedKeys.isEmpty ? '未配置' : '已启用',
              color: UpdateService.trustedKeys.isEmpty ? a7.t3 : a7.green,
            ),
          ),
          _row(
            context,
            icon: A7Icons.package,
            title: '下载并安装更新',
            sub: st.updateInstalling
                ? '下载/安装中 ${st.updatePercent}%'
                : '校验通过后替换本机安装文件；成功后需重启应用生效',
            trailing: FilledButton.tonal(
              onPressed: (st.lastUpdateResult?.hasUpdate ?? false) &&
                      !st.updateInstalling
                  ? () => _installUpdate(context, st)
                  : null,
              child: const Text('安装'),
            ),
          ),
          _row(
            context,
            icon: A7Icons.activity,
            title: '回滚到上一版本',
            sub: st.updateBackupPath.isEmpty
                ? '尚未安装过可回滚的更新'
                : '备份目录：${st.updateBackupPath}',
            trailing: OutlinedButton(
              onPressed: st.updateBackupPath.isNotEmpty && !st.updateInstalling
                  ? () => _rollbackUpdate(context, st)
                  : null,
              child: const Text('回滚'),
            ),
          ),
        ]),

        // 多设备同步：连接与凭据在同步中心管理。
        _group(context, '多设备同步', A7Icons.wifi, [
          _row(
            context,
            icon: A7Icons.wifi,
            title: '同步中心',
            sub: st.syncCenter.configured
                ? '${st.syncCenter.modeLabel} · ${st.syncCenter.connectionLabel}'
                : '选择无服务器 P2P 或连接你的 Seafile 服务器',
            trailing: FilledButton.tonal(
              onPressed: () => st.navigate(ViewKey.sync),
              child: const Text('打开'),
            ),
          ),
          _row(
            context,
            icon: A7Icons.shield,
            title: '连接与凭据安全',
            sub: st.syncCenter.credentialPersistence ==
                    SyncCredentialPersistence.sessionOnly
                ? '安全存储不可用，当前凭据仅保留在本次会话'
                : '连接凭据保存到系统安全存储，不进入偏好 JSON',
            trailing: A7Tag(
                text: st.syncCenter.credentialPersistence ==
                        SyncCredentialPersistence.persistent
                    ? '已启用'
                    : '会话或未配置',
                color: a7.green),
          ),
          _row(
            context,
            icon: A7Icons.activity,
            title: '带宽与同步策略',
            sub: '冲突副本与删除快照已启用；限速、忽略规则和启动策略待后续提供',
            trailing: A7Tag(text: '待接入', color: a7.amber),
          ),
        ]),
      ],
    );
  }

  /// 系统集成状态摘要。
  String _integrationSummary(AppState st) {
    final status = st.integrationStatus;
    final parts = <String>[];
    if (status['mime'] == true) parts.add('MIME');
    if (status['desktop'] == true) parts.add('菜单');
    if (status['nautilus'] == true) parts.add('扩展');
    if (status['nautilus_python'] != true && status['desktop'] == true) {
      parts.add('Nautilus 依赖缺失');
    }
    return parts.isEmpty ? '尚未注册到桌面环境' : '已注册：${parts.join(' · ')}';
  }

  Future<void> _confirmClearUndo(BuildContext context, AppState st) async {
    final ok = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: const Text('清空撤销历史'),
        content: const Text(
          '将删除全部撤销/重做事务与磁盘快照（含永久删除的恢复快照）。\n'
          '此操作不可恢复，确定继续？',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('清空'),
          ),
        ],
      ),
    );
    if (ok == true) {
      await st.clearUndoHistory();
      st.showToast('撤销历史已清空');
    }
  }

  Future<void> _showUndoHistory(BuildContext context, AppState st) async {
    await showDialog<void>(
      context: context,
      builder: (ctx) => _UndoHistoryDialog(st: st),
    );
  }

  Future<void> _showIndexManager(BuildContext context, AppState st) async {
    await showDialog<void>(
      context: context,
      builder: (ctx) => _IndexManagerDialog(st: st),
    );
  }

  /// OCR 语言摘要：未选择时显示“自动”。
  static String _ocrLanguageSummary(AppState st) {
    if (st.ocrLanguages.isEmpty) return '自动（按已装语言包）';
    final labels = st.ocrLanguages
        .split(',')
        .where((s) => s.isNotEmpty)
        .map(BundledToolResolver.ocrLanguageLabel)
        .toList();
    return labels.isEmpty ? '自动（按已装语言包）' : labels.join(' + ');
  }

  Future<void> _showOcrLanguages(BuildContext context, AppState st) async {
    final picked = await showDialog<List<String>>(
      context: context,
      builder: (ctx) => OcrPackDialog(
        selected: st.ocrLanguages.split(',').where((s) => s.isNotEmpty).toSet(),
        prefs: st.prefs,
      ),
    );
    if (picked == null) return;
    st.setOcrLanguages(picked.join(','));
  }

  Future<void> _showVersionRepo(BuildContext context, AppState st) async {
    await showDialog<void>(
      context: context,
      builder: (ctx) => _VersionRepoDialog(st: st),
    );
  }

  Future<void> _showRemoteServerDialog(
    BuildContext context,
    AppState st, {
    RemoteServerConfig? existing,
  }) async {
    await showDialog<void>(
      context: context,
      builder: (ctx) => _RemoteServerDialog(st: st, existing: existing),
    );
  }

  /// 市场索引签名状态的可读文案。
  ///
  /// 三种状态必须区分：`invalid` 表示内容被改过，必须显式告警，
  /// 不能与 `unsigned`（本来就没签）混为一谈。
  String _signatureLabel(MarketSignatureStatus status) => switch (status) {
        MarketSignatureStatus.verified => '签名已校验',
        MarketSignatureStatus.invalid => '签名校验失败',
        MarketSignatureStatus.unsigned => '索引未签名',
      };

  Future<void> _editPresetMarketUrl(BuildContext context, AppState st) async {
    final controller = TextEditingController(text: st.presetMarketUrl);
    final url = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('市场索引地址'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: controller,
              decoration: const InputDecoration(
                labelText: '索引 URL',
                hintText: 'https://example.com/presets.json',
                border: OutlineInputBorder(),
                isDense: true,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              '只读取你指定的地址；索引不可用时保留上一次成功的缓存。',
              style: TextStyle(fontSize: 11, color: ctx.a7.t3),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, controller.text.trim()),
            child: const Text('获取'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (url == null || url.isEmpty) return;
    final ok = await st.refreshPresetMarket(url);
    if (!context.mounted) return;
    if (!ok) {
      st.showToast(st.presetMarketError ?? '市场加载失败');
    }
  }

  Future<void> _showPresetMarketDialog(
    BuildContext context,
    AppState st,
  ) async {
    await showDialog<void>(
      context: context,
      builder: (ctx) => _PresetMarketDialog(st: st),
    );
  }

  Future<void> _configureAi(BuildContext context, AppState st) async {
    final endpoint = TextEditingController(text: st.aiService.endpoint);
    final key = TextEditingController();
    var enabled = st.aiService.enabled;
    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setState) => AlertDialog(
          title: const Text('自带模型服务'),
          content: SizedBox(
            width: 420,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                TextField(
                  controller: endpoint,
                  decoration: const InputDecoration(
                    labelText: 'OpenAI 兼容 Chat Completions 地址',
                    hintText: 'https://api.example.com/v1/chat/completions',
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: key,
                  obscureText: true,
                  decoration: const InputDecoration(
                    labelText: 'API Key（留空表示保留原密钥）',
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 8),
                CheckboxListTile(
                  value: enabled,
                  onChanged: (v) => setState(() => enabled = v ?? false),
                  title: const Text('启用自带模型'),
                  subtitle: const Text(
                    '只发送文件名、大小与类型；不上传归档内容',
                    style: TextStyle(fontSize: 11),
                  ),
                  contentPadding: EdgeInsets.zero,
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('保存'),
            ),
          ],
        ),
      ),
    );
    final endpointText = endpoint.text;
    final keyText = key.text;
    endpoint.dispose();
    key.dispose();
    if (saved != true) return;
    await st.aiService.configure(
      endpoint: endpointText,
      key: keyText,
      enabled: enabled,
    );
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('AI 服务配置已保存')),
      );
    }
  }

  /// 安装结果对话框：失败原因与「需要重启」都必须显式告知用户。
  Future<void> _showInstallResult(
    BuildContext context,
    UpdateInstallResult result,
  ) async {
    if (!context.mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(result.ok ? '更新已安装' : '更新未完成'),
        content: Text(
          '${result.message}${result.needsRestart ? '\n\n请重启 ARCHIVE 7 后使用新版本。' : ''}',
          style: const TextStyle(fontSize: 12, height: 1.5),
        ),
        actions: [
          FilledButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('知道了'),
          ),
        ],
      ),
    );
  }

  Future<void> _installUpdate(BuildContext context, AppState st) async {
    final result = await st.installUpdate();
    if (!context.mounted) return;
    await _showInstallResult(context, result);
  }

  Future<void> _rollbackUpdate(BuildContext context, AppState st) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('确认回滚？'),
        content: const Text(
          '将用更新前的备份替换当前安装目录，完成后需要重启应用。',
          style: TextStyle(fontSize: 12),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('回滚'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    final result = await st.rollbackUpdate();
    if (!context.mounted) return;
    await _showInstallResult(context, result);
  }

  Future<void> _checkUpdate(BuildContext context, AppState st) async {
    final result = await st.checkForUpdate();
    if (!context.mounted) return;
    final manifest = result.manifest;
    final detail = StringBuffer(result.message);
    if (manifest != null && manifest.notes.isNotEmpty) {
      detail.write('\n\n更新说明：${manifest.notes}');
    }
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(
          switch (result.status) {
            UpdateStatus.available => '发现新版本',
            UpdateStatus.upToDate => '已是最新版本',
            UpdateStatus.unsupportedPlatform => '暂无适配包',
            UpdateStatus.failed => '检查更新失败',
          },
        ),
        content: SizedBox(
          width: 400,
          child: Text(
            detail.toString(),
            style: const TextStyle(fontSize: 12, height: 1.5),
          ),
        ),
        actions: [
          FilledButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('知道了'),
          ),
        ],
      ),
    );
  }

  Widget _compressionMemoryRow(BuildContext context, AppState st) {
    final requested = st.compressionMemoryLimitMb;
    final plan = CompressionMemoryPlan.forCurrentSystem(
      requestedLimitMb: requested == 0 ? null : requested,
      requestedThreads:
          st.compressionThreads == 0 ? null : st.compressionThreads,
    );
    final correction = plan.clamped ? '；已按当前可用内存下调' : '';
    final source = plan.snapshot.exact ? '当前可用' : '估算可用';
    final threadNote = plan.manualThreads ? '（手动）' : '';
    return _row(
      context,
      icon: A7Icons.shield,
      title: '压缩内存保护',
      sub:
          '${plan.policyLabel}：上限 ${plan.budgetLabel} · ${plan.threads} 线程$threadNote；'
          '$source ${CompressionMemoryPlan.formatBytes(plan.snapshot.availableBytes)}$correction',
      trailing: A7Segmented(
        options: const ['自动', '2 GB', '4 GB'],
        selected: requested == 0 ? 0 : (requested <= 2048 ? 1 : 2),
        onChanged: (i) => st.setCompressionMemoryLimitMb(
          [0, 2048, 4096][i],
        ),
      ),
    );
  }

  Widget _group(
    BuildContext context,
    String title,
    String icon,
    List<Widget> rows,
  ) {
    final a7 = context.a7;
    return Padding(
      padding: const EdgeInsets.only(bottom: 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              A7Icon(icon, size: 14, color: a7.t3),
              const SizedBox(width: 7),
              Text(
                title,
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w700,
                  color: a7.t2,
                  fontFamily: 'Inter',
                ),
              ),
            ],
          ),
          const SizedBox(height: 9),
          Container(
            decoration: BoxDecoration(
              color: a7.panel,
              borderRadius: A7Radius.mB,
              border: Border.all(color: a7.line),
            ),
            child: Column(
              children: [
                for (var i = 0; i < rows.length; i++) ...[
                  if (i > 0) Divider(height: 1, color: a7.line2),
                  rows[i],
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _row(
    BuildContext context, {
    required String icon,
    required String title,
    required String sub,
    required Widget trailing,
  }) {
    final a7 = context.a7;
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      child: Row(
        children: [
          Container(
            width: 30,
            height: 30,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: a7.panel2,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: a7.line2),
            ),
            child: A7Icon(icon, size: 14, color: a7.t3),
          ),
          const SizedBox(width: 11),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: a7.t1,
                    fontFamily: 'Inter',
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  sub,
                  style: TextStyle(
                      fontSize: 11, color: a7.t3, fontFamily: 'Inter'),
                ),
              ],
            ),
          ),
          const SizedBox(width: 12),
          trailing,
        ],
      ),
    );
  }

  Widget _swatches(BuildContext context) {
    final st = context.read<AppState>();
    const colors = {
      Accent.indigo: Color(0xFF5b6cff),
      Accent.emerald: Color(0xFF10b981),
      Accent.rose: Color(0xFFf43f5e),
      Accent.amber: Color(0xFFF59e0b),
      Accent.cyan: Color(0xFF06b6d4),
    };
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final e in Accent.values)
          GestureDetector(
            onTap: () => st.setAccent(e),
            child: Container(
              width: 22,
              height: 22,
              margin: const EdgeInsets.only(left: 7),
              decoration: BoxDecoration(
                color: colors[e],
                borderRadius: BorderRadius.circular(6),
                border: st.accent == e
                    ? Border.all(color: const Color(0xFFFFFFFF), width: 2)
                    : null,
                boxShadow: st.accent == e
                    ? [
                        BoxShadow(
                          color: colors[e]!.withValues(alpha: 0.5),
                          blurRadius: 0,
                          spreadRadius: 2,
                        )
                      ]
                    : null,
              ),
            ),
          ),
      ],
    );
  }
}

/// 多引擎探测区：真实调用 [ArchiveEngineFactory.probeAll]，
/// 展示每个后端的可用性与格式数量，而不是写死文案。
class _EngineProbe extends StatefulWidget {
  const _EngineProbe();

  @override
  State<_EngineProbe> createState() => _EngineProbeState();
}

class _EngineProbeState extends State<_EngineProbe> {
  List<({String name, bool available, int formats})>? _probed;
  bool _loading = false;

  Future<void> _probe() async {
    if (_loading) return;
    setState(() => _loading = true);
    final engines = await ArchiveEngineFactory.probeAll();
    final rows = <({String name, bool available, int formats})>[];
    for (final (engine, available) in engines) {
      final formats =
          available ? await engine.supportedFormats() : const <String>[];
      rows.add(
          (name: engine.name, available: available, formats: formats.length));
    }
    if (mounted) {
      setState(() {
        _probed = rows;
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    final probed = _probed;

    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 4, 14, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.radar, size: 13, color: a7.t3),
              const SizedBox(width: 7),
              Text('后端探测',
                  style: TextStyle(
                      fontSize: 11.5, color: a7.t2, fontFamily: 'Inter')),
              const Spacer(),
              GestureDetector(
                onTap: _probe,
                child: Text(
                  _loading ? '探测中…' : (probed == null ? '探测' : '重新探测'),
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    color: a7.brand,
                    fontFamily: 'Inter',
                  ),
                ),
              ),
            ],
          ),
          if (probed != null) ...[
            const SizedBox(height: 8),
            for (final row in probed)
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Row(
                  children: [
                    Container(
                      width: 6,
                      height: 6,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: row.available ? a7.green : a7.t4,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      row.name,
                      style: TextStyle(
                          fontSize: 11, color: a7.t2, fontFamily: 'Inter'),
                    ),
                    const Spacer(),
                    Text(
                      row.available ? '可用 · ${row.formats} 种格式' : '不可用',
                      style: TextStyle(
                          fontSize: 10.5, color: a7.t3, fontFamily: 'Inter'),
                    ),
                  ],
                ),
              ),
          ] else if (!_loading)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                '点击「探测」检测本机可用后端',
                style: TextStyle(
                    fontSize: 10.5, color: a7.t4, fontFamily: 'Inter'),
              ),
            ),
        ],
      ),
    );
  }
}

/// 搜索索引管理：真实台账 + 单条/全部清理（清理后下次搜索自动重建）。
class _IndexManagerDialog extends StatefulWidget {
  const _IndexManagerDialog({required this.st});

  final AppState st;

  @override
  State<_IndexManagerDialog> createState() => _IndexManagerDialogState();
}

class _IndexManagerDialogState extends State<_IndexManagerDialog> {
  Future<List<IndexStat>>? _stats;
  int? _totalBytes;
  String? _msg;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  void _reload() {
    setState(() {
      _stats = widget.st.indexStats();
    });
    widget.st.indexTotalBytes().then((v) {
      if (mounted) setState(() => _totalBytes = v);
    });
  }

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    return AlertDialog(
      title: const Text('全文搜索索引管理'),
      content: SizedBox(
        width: 560,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _buildIndexRunBar(a7),
            const SizedBox(height: 10),
            Flexible(child: _buildStatsList(a7)),
            if (_msg != null) ...[
              const SizedBox(height: 8),
              Text(_msg!, style: TextStyle(fontSize: 11, color: a7.t3)),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('关闭'),
        ),
        TextButton(
          onPressed: _showPruneMenu,
          child: const Text('按时间清理'),
        ),
        FilledButton(
          onPressed: () async {
            final ok = await showDialog<bool>(
              context: context,
              builder: (c2) => AlertDialog(
                title: const Text('清理全部索引'),
                content: const Text('删除所有归档的搜索索引台账；下次搜索时自动重建。'),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(c2, false),
                    child: const Text('取消'),
                  ),
                  FilledButton(
                    onPressed: () => Navigator.pop(c2, true),
                    child: const Text('全部清理'),
                  ),
                ],
              ),
            );
            if (ok == true) {
              await widget.st.clearAllIndex();
              _reload();
            }
          },
          child: const Text('全部清理'),
        ),
      ],
    );
  }

  /// 后台增量索引运行条：显示进度、当前归档、结果统计与启停按钮。
  Widget _buildIndexRunBar(A7Theme a7) {
    final run = widget.st.indexRun;
    if (run == null) {
      return Row(
        children: [
          Expanded(
            child: Text(
              '后台增量索引会跳过体积与修改时间未变的归档，只为新增/变更内容建索引；'
              '加密归档不建索引。',
              style: TextStyle(fontSize: 11.5, color: a7.t3),
            ),
          ),
          const SizedBox(width: 10),
          A7ToolButton(
            label: '构建索引',
            icon: A7Icons.search,
            onTap: _startIndexing,
          ),
        ],
      );
    }

    final label = run.finished
        ? (run.cancelled ? '已取消' : '索引完成')
        : '正在建索引 ${run.done}/${run.total}';

    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: a7.panel,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  label,
                  style: TextStyle(fontSize: 11.5, color: a7.t2),
                ),
              ),
              if (!run.finished)
                A7ToolButton(
                  label: '取消',
                  icon: A7Icons.x,
                  onTap: () => widget.st.cancelBackgroundIndex(),
                )
              else
                A7ToolButton(
                  label: '关闭',
                  icon: A7Icons.x,
                  onTap: () {
                    widget.st.clearIndexRun();
                    setState(() {});
                  },
                ),
            ],
          ),
          if (!run.finished) ...[
            const SizedBox(height: 8),
            ClipRRect(
              borderRadius: BorderRadius.circular(3),
              child: LinearProgressIndicator(
                value: run.ratio,
                minHeight: 5,
                backgroundColor: a7.t4,
                valueColor: AlwaysStoppedAnimation(a7.brand),
              ),
            ),
            if (run.currentArchive.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(
                run.currentArchive.split('/').last,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 10, color: a7.t4),
              ),
            ],
          ],
          const SizedBox(height: 6),
          Text(
            '新建 ${run.indexed} · 未变化 ${run.unchanged} · '
            '跳过 ${run.skipped} · 失败 ${run.failed} · '
            '入库条目 ${run.entries}'
            '${run.error != null ? ' · 错误：${run.error}' : ''}',
            style: TextStyle(fontSize: 10, color: a7.t4),
          ),
        ],
      ),
    );
  }

  Future<void> _startIndexing() async {
    // 索引对象是“当前工作目录下可见的归档”；这里用索引台账与最近目录的交集
    // 太脆弱，改为让用户从台账已有的归档出发重建，并由搜索自动补充新归档。
    final stats = await widget.st.indexStats();
    final paths = stats.map((s) => s.archivePath).toList();
    if (paths.isEmpty) {
      setState(() => _msg = '暂无可索引归档；先在浏览页打开或搜索归档，再回到这里重建索引。');
      return;
    }
    setState(() => _msg = null);
    await widget.st.startBackgroundIndex(paths);
    _reload();
  }

  Future<void> _showPruneMenu() async {
    final days = await showDialog<int>(
      context: context,
      builder: (c2) => SimpleDialog(
        title: const Text('按时间清理索引'),
        children: [
          SimpleDialogOption(
            onPressed: () => Navigator.pop(c2, 7),
            child: const Text('清理 7 天前未更新的索引'),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(c2, 30),
            child: const Text('清理 30 天前未更新的索引'),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(c2, 90),
            child: const Text('清理 90 天前未更新的索引'),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(c2),
            child: const Text('取消'),
          ),
        ],
      ),
    );
    if (days == null) return;
    final removed = await widget.st.pruneIndexOlderThan(days);
    setState(() => _msg = '已清理 $removed 条索引（$days 天前）');
    _reload();
  }

  Widget _buildStatsList(A7Theme a7) {
    return FutureBuilder<List<IndexStat>>(
      future: _stats,
      builder: (context, snap) {
        if (!snap.hasData) {
          return const SizedBox(
            height: 80,
            child: Center(
              child: SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            ),
          );
        }
        final stats = snap.data!;
        final total = _totalBytes ?? stats.fold<int>(0, (s, e) => s + e.bytes);
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '${stats.length} 个已索引归档 · 合计 ${AppState.fmtBytes(total)}；'
              '清理后下次搜索或重建时自动恢复。',
              style: TextStyle(fontSize: 11.5, color: a7.t3),
            ),
            const SizedBox(height: 10),
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 300),
              child: stats.isEmpty
                  ? Text('暂无索引。',
                      style: TextStyle(fontSize: 11.5, color: a7.t3))
                  : ListView(
                      shrinkWrap: true,
                      children: [
                        for (final s in stats)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 6),
                            child: Row(
                              children: [
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        s.archivePath.split('/').last,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                            fontSize: 11.5, color: a7.t2),
                                      ),
                                      Text(
                                        '${s.entryCount} 条目 · '
                                        '${AppState.fmtBytes(s.bytes)} · '
                                        '${s.ageDays} 天前',
                                        style: TextStyle(
                                            fontSize: 10, color: a7.t4),
                                      ),
                                    ],
                                  ),
                                ),
                                A7ToolButton(
                                  label: '清理',
                                  icon: A7Icons.trash,
                                  onTap: () async {
                                    await widget.st.clearIndex(s.archivePath);
                                    _reload();
                                  },
                                ),
                              ],
                            ),
                          ),
                      ],
                    ),
            ),
          ],
        );
      },
    );
  }
}

/// 撤销历史管理：列出持久化事务、单条删除、按时间/数量清理。
class _UndoHistoryDialog extends StatefulWidget {
  const _UndoHistoryDialog({required this.st});

  final AppState st;

  @override
  State<_UndoHistoryDialog> createState() => _UndoHistoryDialogState();
}

class _UndoHistoryDialogState extends State<_UndoHistoryDialog> {
  String? _msg;

  FileUndoHistory? get _history => widget.st.undoHistory;

  Future<void> _prune({int? keepLast, Duration? maxAge}) async {
    final history = _history;
    if (history == null) return;
    final removed = await history.prune(keepLast: keepLast, maxAge: maxAge);
    if (mounted) setState(() => _msg = '已清理 $removed 条事务');
  }

  Widget _entryRow(
    FileUndoEntry entry, {
    required int index,
    required bool redo,
  }) {
    final a7 = context.a7;
    final time =
        entry.createdAt?.toLocal().toString().substring(0, 19) ?? '未知时间';
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Row(
        children: [
          Expanded(
            child: Text(
              '${redo ? '重做' : '撤销'} · $time · ${entry.label}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 10.5, color: a7.t2),
            ),
          ),
          A7ToolButton(
            label: '删除',
            icon: A7Icons.trash,
            onTap: () async {
              final history = _history;
              if (history == null) return;
              if (redo) {
                await history.removeRedoAt(index);
              } else {
                await history.removeUndoAt(index);
              }
              if (mounted) setState(() => _msg = '已删除 1 条事务');
            },
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    final history = _history;
    return AlertDialog(
      backgroundColor: a7.panel,
      title: const Text('撤销历史管理'),
      content: SizedBox(
        width: 560,
        child: history == null
            ? const Text('撤销历史尚未初始化；请先在文件浏览页执行任意文件操作。')
            : Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '撤销 ${history.undoEntries.length} 条 · '
                    '重做 ${history.redoEntries.length} 条 · '
                    '上限 ${history.maxEntries} 条',
                    style: TextStyle(fontSize: 11.5, color: a7.t3),
                  ),
                  if (_msg != null) ...[
                    const SizedBox(height: 6),
                    Text(_msg!,
                        style: TextStyle(fontSize: 11.5, color: a7.green)),
                  ],
                  const SizedBox(height: 10),
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 300),
                    child: history.undoEntries.isEmpty &&
                            history.redoEntries.isEmpty
                        ? Text('暂无事务。',
                            style: TextStyle(fontSize: 11.5, color: a7.t3))
                        : ListView(
                            shrinkWrap: true,
                            children: [
                              for (final e in history.undoEntries
                                  .asMap()
                                  .entries
                                  .toList()
                                  .reversed)
                                _entryRow(e.value, index: e.key, redo: false),
                              for (final e in history.redoEntries
                                  .asMap()
                                  .entries
                                  .toList()
                                  .reversed)
                                _entryRow(e.value, index: e.key, redo: true),
                            ],
                          ),
                  ),
                ],
              ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('关闭'),
        ),
        TextButton(
          onPressed: () => _prune(maxAge: const Duration(days: 7)),
          child: const Text('清理 7 天前'),
        ),
        TextButton(
          onPressed: () => _prune(maxAge: const Duration(days: 30)),
          child: const Text('清理 30 天前'),
        ),
        TextButton(
          onPressed: () => _prune(keepLast: 10),
          child: const Text('仅留最近 10 条'),
        ),
      ],
    );
  }
}

/// 版本仓库管理：按归档聚合的版本清单 + 单条删除 + 按策略清理。
class _VersionRepoDialog extends StatefulWidget {
  const _VersionRepoDialog({required this.st});

  final AppState st;

  @override
  State<_VersionRepoDialog> createState() => _VersionRepoDialogState();
}

class _VersionRepoDialogState extends State<_VersionRepoDialog> {
  Future<Map<String, List<ArchiveVersion>>>? _data;
  String? _msg;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  void _reload() {
    setState(() {
      _data = () async {
        final stats = await ArchiveVersionService.stats();
        final out = <String, List<ArchiveVersion>>{};
        for (final key in stats.keys) {
          out[key] = await ArchiveVersionService.list(key);
        }
        return out;
      }();
    });
  }

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    return AlertDialog(
      backgroundColor: a7.panel,
      title: const Text('归档版本仓库'),
      content: SizedBox(
        width: 640,
        child: FutureBuilder<Map<String, List<ArchiveVersion>>>(
          future: _data,
          builder: (context, snap) {
            if (!snap.hasData) {
              return const SizedBox(
                height: 80,
                child: Center(
                  child: SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                ),
              );
            }
            final data = snap.data!;
            final total = data.values
                .expand((v) => v)
                .fold<int>(0, (s, v) => s + v.bytes);
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '${data.length} 个归档 · 合计 ${AppState.fmtBytes(total)}；'
                  '策略：每归档 ${widget.st.versionKeepLast} 条 / '
                  '${widget.st.versionMaxAgeDays} 天 / '
                  '${widget.st.versionMaxTotalMb} MB',
                  style: TextStyle(fontSize: 11.5, color: a7.t3),
                ),
                if (_msg != null) ...[
                  const SizedBox(height: 6),
                  Text(_msg!,
                      style: TextStyle(fontSize: 11.5, color: a7.green)),
                ],
                const SizedBox(height: 10),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 320),
                  child: data.isEmpty
                      ? Text('仓库为空。',
                          style: TextStyle(fontSize: 11.5, color: a7.t3))
                      : ListView(
                          shrinkWrap: true,
                          children: [
                            for (final entry in data.entries) ...[
                              Padding(
                                padding: const EdgeInsets.only(bottom: 4),
                                child: Text(
                                  entry.key.split('/').last,
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                    color: a7.t1,
                                  ),
                                ),
                              ),
                              for (final v in entry.value)
                                Padding(
                                  padding: const EdgeInsets.only(bottom: 4),
                                  child: Row(
                                    children: [
                                      Expanded(
                                        child: Text(
                                          '${v.modified.toLocal().toString().substring(0, 19)}'
                                          ' · ${AppState.fmtBytes(v.bytes)}'
                                          '${v.central ? '' : ' · 旧散落备份'}'
                                          '${v.note.isEmpty ? '' : ' · ${v.note}'}',
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                              fontSize: 10.5, color: a7.t3),
                                        ),
                                      ),
                                      A7ToolButton(
                                        label: '删除',
                                        icon: A7Icons.trash,
                                        onTap: () async {
                                          await ArchiveVersionService
                                              .deleteVersion(v.path);
                                          _reload();
                                        },
                                      ),
                                    ],
                                  ),
                                ),
                              const SizedBox(height: 8),
                            ],
                          ],
                        ),
                ),
              ],
            );
          },
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('关闭'),
        ),
        FilledButton(
          onPressed: () async {
            final n = await widget.st.pruneVersions();
            setState(() => _msg = '按策略清理了 $n 个版本');
            _reload();
          },
          child: const Text('按策略清理'),
        ),
      ],
    );
  }
}

/// 自建服务器配置对话框。
///
/// 凭据输入框只用于本次提交；保存后密码/密钥进系统密钥环，
/// 配置和界面都不保留明文。
class _RemoteServerDialog extends StatefulWidget {
  const _RemoteServerDialog({required this.st, this.existing});

  final AppState st;
  final RemoteServerConfig? existing;

  @override
  State<_RemoteServerDialog> createState() => _RemoteServerDialogState();
}

class _RemoteServerDialogState extends State<_RemoteServerDialog> {
  late final TextEditingController _name;
  late final TextEditingController _baseUrl;
  late final TextEditingController _username;
  late final TextEditingController _bucket;
  late final TextEditingController _secret;
  late final TextEditingController _remoteDir;
  late final TextEditingController _smbShare;
  late final TextEditingController _smbDomain;
  late final TextEditingController _oauthClientId;
  late final TextEditingController _oauthTenant;
  late RemoteKind _kind;
  bool _allowInsecure = false;
  bool _testing = false;
  String? _message;

  /// 已获得的 OAuth 令牌（OneDrive / Google Drive）。
  /// 只在本次对话框生命周期内有效，保存时写入系统密钥环。
  OAuthTokens? _tokens;
  bool _authorizing = false;

  @override
  void initState() {
    super.initState();
    final e = widget.existing;
    _name = TextEditingController(text: e?.name ?? '');
    _baseUrl = TextEditingController(text: e?.baseUrl ?? '');
    _username = TextEditingController(text: e?.username ?? '');
    _bucket = TextEditingController(text: e?.bucket ?? '');
    _secret = TextEditingController();
    _remoteDir = TextEditingController(text: e?.remoteDir ?? '/archive7');
    _smbShare = TextEditingController(text: e?.smbShare ?? '');
    _smbDomain = TextEditingController(text: e?.smbDomain ?? '');
    _oauthClientId = TextEditingController(text: e?.oauthClientId ?? '');
    _oauthTenant = TextEditingController(text: e?.oauthTenant ?? 'common');
    _kind = e?.kind ?? RemoteKind.webdav;
    _allowInsecure = e?.allowInsecure ?? false;
  }

  @override
  void dispose() {
    _name.dispose();
    _baseUrl.dispose();
    _username.dispose();
    _bucket.dispose();
    _secret.dispose();
    _remoteDir.dispose();
    _smbShare.dispose();
    _smbDomain.dispose();
    _oauthClientId.dispose();
    _oauthTenant.dispose();
    super.dispose();
  }

  RemoteServerConfig _config() => RemoteServerConfig(
        id: widget.existing?.id ??
            'srv-${DateTime.now().microsecondsSinceEpoch}',
        name: _name.text.trim(),
        kind: _kind,
        baseUrl: _baseUrl.text.trim(),
        username: _username.text.trim(),
        bucket: _kind == RemoteKind.s3 ? _bucket.text.trim() : '',
        remoteDir: _remoteDir.text.trim().isEmpty
            ? '/archive7'
            : _remoteDir.text.trim(),
        allowInsecure: _allowInsecure,
        smbShare: _kind == RemoteKind.smb ? _smbShare.text.trim() : '',
        smbDomain: _kind == RemoteKind.smb ? _smbDomain.text.trim() : '',
        oauthClientId: _kind.isOAuth ? _oauthClientId.text.trim() : '',
        oauthTenant:
            _kind == RemoteKind.oneDrive && _oauthTenant.text.trim().isNotEmpty
                ? _oauthTenant.text.trim()
                : 'common',
      );

  RemoteStorage _storage(RemoteServerConfig config) {
    switch (_kind) {
      case RemoteKind.webdav:
        final s = WebDavStorage(config);
        s.setCredential(_secret.text);
        return s;
      case RemoteKind.nextcloud:
        final s = NextcloudStorage(config);
        s.setCredential(_secret.text);
        return s;
      case RemoteKind.s3:
        final s = S3Storage(config);
        s.setCredential(
          accessKey: _username.text.trim(),
          secretKey: _secret.text,
        );
        return s;
      case RemoteKind.smb:
        final s = SmbStorage(config);
        s.setCredential(_secret.text);
        return s;
      case RemoteKind.oneDrive:
        // OAuth 后端必须先用设备码流换到令牌，否则连不上；
        // 这里只负责构造，令牌在授权完成后由注册表注入。
        final s = OneDriveStorage(config)..setTokens(_tokens);
        if (_secret.text.isNotEmpty) s.setClientSecret(_secret.text);
        return s;
      case RemoteKind.googleDrive:
        final s = GoogleDriveStorage(config)..setTokens(_tokens);
        if (_secret.text.isNotEmpty) s.setClientSecret(_secret.text);
        return s;
    }
  }

  Future<void> _test() async {
    final config = _config();
    if (!config.isValid) {
      setState(() => _message = '请先填写完整的 http(s) 服务地址');
      return;
    }
    setState(() {
      _testing = true;
      _message = null;
    });
    final storage = _storage(config);
    try {
      final result = await storage.testConnection();
      if (!mounted) return;
      setState(() {
        _testing = false;
        _message = result.ok
            ? '连接成功 · ${config.kind.label} 可用'
            : '连接失败：${result.error}';
      });
    } finally {
      storage.close();
    }
  }

  Future<void> _save() async {
    final config = _config();
    final invalid = config.validationError;
    if (invalid != null) {
      setState(() => _message = invalid);
      return;
    }
    if (_kind.isOAuth && _tokens == null) {
      // 没有令牌的 OAuth 配置只是「占位」，连不上任何东西；
      // 与其保存一个必然失败的服务，不如明确要求先完成授权。
      setState(() => _message = '请先点击「授权登录」完成 ${_kind.label} 授权');
      return;
    }
    await widget.st.saveRemoteServer(
      config,
      secret: _kind == RemoteKind.s3 || _kind.isOAuth ? null : _secret.text,
      accessKey: _kind == RemoteKind.s3 ? _username.text.trim() : null,
      secretKey: _kind == RemoteKind.s3 ? _secret.text : null,
      tokens: _kind.isOAuth ? _tokens : null,
      clientSecret:
          _kind.isOAuth && _secret.text.isNotEmpty ? _secret.text : null,
    );
    if (mounted) Navigator.pop(context);
  }

  /// 设备码流授权：桌面环境没有可用的回环回调，用短码在任意设备上确认。
  Future<void> _authorize() async {
    final config = _config();
    final invalid = config.validationError;
    if (invalid != null) {
      setState(() => _message = invalid);
      return;
    }
    setState(() {
      _authorizing = true;
      _message = '正在申请设备码…';
    });
    const flow = DeviceCodeFlow();
    final oneDrive = _kind == RemoteKind.oneDrive;
    // 两个后端的能力 endpoint 形状一致，但类型不同，这里只取字符串地址。
    final Uri deviceEndpoint;
    final Uri tokenEndpoint;
    final String scope;
    if (oneDrive) {
      final probe = OneDriveStorage(config);
      deviceEndpoint = probe.deviceCodeEndpoint;
      tokenEndpoint = probe.tokenEndpoint;
      scope = OneDriveStorage.defaultScope;
    } else {
      final probe = GoogleDriveStorage(config);
      deviceEndpoint = probe.deviceCodeEndpoint;
      tokenEndpoint = probe.tokenEndpoint;
      scope = GoogleDriveStorage.defaultScope;
    }
    final challenge = await flow.requestCode(
      deviceEndpoint: deviceEndpoint,
      clientId: config.oauthClientId,
      scope: scope,
    );
    if (challenge == null) {
      setState(() {
        _authorizing = false;
        _message = '无法获取设备码：请确认客户端 ID 与租户配置正确';
      });
      return;
    }
    setState(() => _message = '请在任意设备打开 ${challenge.verificationUri} '
        '并输入代码 ${challenge.userCode}');

    final result = await flow.poll(
      tokenEndpoint: tokenEndpoint,
      clientId: config.oauthClientId,
      challenge: challenge,
      clientSecret: _secret.text,
    );
    if (!mounted) return;
    setState(() {
      _authorizing = false;
      if (result.ok) {
        _tokens = result.tokens;
        _message = '授权成功，可以保存了';
      } else {
        _message = '授权失败：${result.error}';
      }
    });
  }

  InputDecoration _dec(String label, {String? hint}) => InputDecoration(
        labelText: label,
        hintText: hint,
        border: const OutlineInputBorder(),
        isDense: true,
      );

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(
        widget.existing == null ? '添加自建服务器' : '编辑自建服务器',
      ),
      content: SizedBox(
        width: 460,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: _name,
                decoration: _dec('名称', hint: '例如：家里的 NAS'),
              ),
              const SizedBox(height: 12),
              DropdownButtonFormField<RemoteKind>(
                value: _kind,
                decoration: _dec('类型'),
                items: [
                  for (final k in RemoteKind.values)
                    DropdownMenuItem(value: k, child: Text(k.label)),
                ],
                onChanged: (v) =>
                    setState(() => _kind = v ?? RemoteKind.webdav),
              ),
              const SizedBox(height: 12),
              if (!_kind.isOAuth)
                TextField(
                  controller: _baseUrl,
                  decoration: _dec(
                    '服务地址',
                    hint: switch (_kind) {
                      RemoteKind.s3 =>
                        'https://s3.example.com 或 http://192.168.1.10:9000',
                      RemoteKind.smb => 'smb://192.168.1.20（只填主机，共享名单独填）',
                      _ => 'https://nas.example.com:5005/webdav',
                    },
                  ),
                ),
              if (_kind.isOAuth)
                TextField(
                  controller: _oauthClientId,
                  decoration: _dec(
                    _kind == RemoteKind.oneDrive
                        ? 'Azure 应用（客户端）ID'
                        : 'Google OAuth 客户端 ID',
                    hint: '由你自建的云应用提供，ARCHIVE 7 不内置任何官方密钥',
                  ),
                ),
              if (_kind == RemoteKind.oneDrive) ...[
                const SizedBox(height: 12),
                TextField(
                  controller: _oauthTenant,
                  decoration:
                      _dec('租户', hint: 'common / organizations / 具体租户 ID'),
                ),
              ],
              if (_kind == RemoteKind.smb) ...[
                const SizedBox(height: 12),
                TextField(
                  controller: _smbShare,
                  decoration:
                      _dec('共享名', hint: 'share（smb://host/share 中的 share）'),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _smbDomain,
                  decoration: _dec('域 / 工作组', hint: '可选，例如 WORKGROUP'),
                ),
              ],
              const SizedBox(height: 8),
              Text(
                _kind.isOAuth
                    ? '只保存客户端 ID；令牌与客户端密钥存进系统密钥环，不写进配置文件。'
                    : '数据只在你自己的服务器上；ARCHIVE 7 不运营任何服务端。',
                style: TextStyle(fontSize: 11, color: context.a7.t3),
              ),
              if (!_kind.isOAuth) ...[
                const SizedBox(height: 12),
                TextField(
                  controller: _username,
                  decoration: _dec(
                    _kind == RemoteKind.s3 ? 'AccessKeyId' : '用户名',
                  ),
                ),
                const SizedBox(height: 12),
              ],
              if (_kind == RemoteKind.s3) ...[
                TextField(
                  controller: _bucket,
                  decoration: _dec('存储桶名称', hint: 'archive7'),
                ),
                const SizedBox(height: 12),
              ],
              TextField(
                controller: _secret,
                obscureText: true,
                decoration: _dec(
                  switch (_kind) {
                    RemoteKind.s3 => 'SecretAccessKey',
                    RemoteKind.oneDrive ||
                    RemoteKind.googleDrive =>
                      '客户端密钥（可选，公共客户端留空）',
                    _ => '密码',
                  },
                  hint: widget.existing == null || _kind.isOAuth
                      ? null
                      : '留空表示不修改',
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _remoteDir,
                decoration: _dec('远端目录 / Key 前缀', hint: '/archive7'),
              ),
              if (!_kind.isOAuth) ...[
                const SizedBox(height: 8),
                CheckboxListTile(
                  dense: true,
                  value: _allowInsecure,
                  title: const Text('允许自签名证书'),
                  subtitle: const Text('仅在你确认服务器可信时开启'),
                  onChanged: (v) => setState(() => _allowInsecure = v ?? false),
                ),
              ],
              if (_message != null) ...[
                const SizedBox(height: 8),
                Text(
                  _message!,
                  style: TextStyle(
                    fontSize: 11,
                    // 失败与提示必须区分颜色，但不能把「授权成功」误标成红色。
                    color: _message!.startsWith('连接成功') ||
                            _message!.startsWith('授权成功')
                        ? context.a7.green
                        : context.a7.red,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        if (_kind.isOAuth)
          TextButton(
            onPressed: _authorizing ? null : _authorize,
            child: Text(
              _authorizing ? '授权中…' : (_tokens == null ? '授权登录' : '重新授权'),
            ),
          )
        else
          TextButton(
            onPressed: _testing ? null : _test,
            child: Text(_testing ? '测试中…' : '测试连接'),
          ),
        FilledButton(
          onPressed: _save,
          child: const Text('保存'),
        ),
      ],
    );
  }
}

/// 在线预设市场浏览对话框。
///
/// 三条安全约束在 UI 上必须可见：
/// 1. 索引签名校验失败（invalid）时整份列表禁用安装，并显式告警；
/// 2. 被跳过的条目数与原因要如实展示，不能假装一切正常；
/// 3. 格式不被本机后端支持的条目要说明原因，而不是静默隐藏。
class _PresetMarketDialog extends StatefulWidget {
  const _PresetMarketDialog({required this.st});

  final AppState st;

  @override
  State<_PresetMarketDialog> createState() => _PresetMarketDialogState();
}

class _PresetMarketDialogState extends State<_PresetMarketDialog> {
  late final TextEditingController _keyword;

  @override
  void initState() {
    super.initState();
    _keyword = TextEditingController(text: widget.st.presetMarketKeyword);
  }

  @override
  void dispose() {
    _keyword.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    return AnimatedBuilder(
      animation: widget.st,
      builder: (context, _) {
        final st = widget.st;
        final entries = st.visibleMarketEntries;
        final categories = st.presetMarketCategories;
        final invalid =
            st.presetMarketSignature == MarketSignatureStatus.invalid;
        return AlertDialog(
          title: Row(
            children: [
              const Text('在线预设市场'),
              const SizedBox(width: 8),
              A7Tag(
                text: switch (st.presetMarketSignature) {
                  MarketSignatureStatus.verified => '签名已校验',
                  MarketSignatureStatus.invalid => '签名无效',
                  MarketSignatureStatus.unsigned => '未签名',
                },
                color: switch (st.presetMarketSignature) {
                  MarketSignatureStatus.verified => a7.green,
                  MarketSignatureStatus.invalid => a7.red,
                  MarketSignatureStatus.unsigned => a7.t3,
                },
              ),
            ],
          ),
          content: SizedBox(
            width: 560,
            height: 420,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (invalid)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Text(
                      '索引签名校验失败，内容可能被篡改；为防止装入被替换的预设，'
                      '当前列表已禁用安装。',
                      style: TextStyle(fontSize: 11, color: a7.red),
                    ),
                  ),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _keyword,
                        decoration: const InputDecoration(
                          hintText: '搜索名称、描述或标签',
                          prefixIcon: Icon(Icons.search, size: 16),
                          border: OutlineInputBorder(),
                          isDense: true,
                        ),
                        onChanged: st.setPresetMarketKeyword,
                      ),
                    ),
                    const SizedBox(width: 8),
                    DropdownButton<String>(
                      value: st.presetMarketCategory.isEmpty
                          ? ''
                          : st.presetMarketCategory,
                      items: [
                        const DropdownMenuItem(value: '', child: Text('全部')),
                        for (final e in categories.entries)
                          DropdownMenuItem(
                            value: e.key,
                            child: Text(e.value),
                          ),
                      ],
                      onChanged: (v) => st.setPresetMarketCategory(v ?? ''),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Text(
                  '共 ${entries.length} 个可安装预设'
                  '${st.unsupportedMarketCount > 0 ? '，另有 ${st.unsupportedMarketCount} 个因格式不受支持被隐藏' : ''}'
                  '${st.presetMarketWarnings.isEmpty ? '' : '，${st.presetMarketWarnings.length} 项条目已被跳过'}',
                  style: TextStyle(fontSize: 11, color: a7.t3),
                ),
                const SizedBox(height: 6),
                Expanded(
                  child: entries.isEmpty
                      ? Center(
                          child: Text(
                            st.presetMarketLoading ? '加载中…' : '没有匹配的预设',
                            style: TextStyle(fontSize: 12, color: a7.t3),
                          ),
                        )
                      : ListView.separated(
                          itemCount: entries.length,
                          separatorBuilder: (_, __) =>
                              Divider(height: 1, color: a7.line2),
                          itemBuilder: (context, i) {
                            final e = entries[i];
                            final installed = st.isMarketEntryInstalled(e);
                            return ListTile(
                              dense: true,
                              title: Text(
                                e.name,
                                style: const TextStyle(fontSize: 12.5),
                              ),
                              subtitle: Text(
                                '${e.description}\n'
                                '${e.preset.fmt.toUpperCase()} · 级别 ${e.preset.lvl}'
                                ' · v${e.version}'
                                '${e.author.isEmpty ? '' : ' · ${e.author}'}',
                                style: TextStyle(
                                  fontSize: 11,
                                  color: a7.t3,
                                  height: 1.4,
                                ),
                              ),
                              isThreeLine: true,
                              trailing: installed
                                  ? A7Tag(text: '已安装', color: a7.green)
                                  : FilledButton(
                                      onPressed: invalid
                                          ? null
                                          : () async {
                                              final ok = await st
                                                  .installMarketEntry(e);
                                              if (!context.mounted) return;
                                              st.showToast(
                                                ok ? '已安装「${e.name}」' : '安装失败',
                                              );
                                            },
                                      child: const Text('安装'),
                                    ),
                            );
                          },
                        ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('关闭'),
            ),
          ],
        );
      },
    );
  }
}
