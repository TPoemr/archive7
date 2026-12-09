import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../core/router.dart';
import '../../core/picker/file_picker.dart';
import '../../core/state/app_state.dart';
import '../../core/sync/sync_backend.dart';
import '../../core/sync/sync_center_state.dart';
import '../../core/theme/theme_extension.dart';
import '../icons/a7_icons.dart';
import '../widgets/file_picker_dialog.dart';

class A7SyncCenterView extends StatelessWidget {
  const A7SyncCenterView({super.key});

  @override
  Widget build(BuildContext context) {
    final st = context.watch<AppState>();
    final sync = st.syncCenter;
    return LayoutBuilder(
      builder: (context, constraints) => SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 1120),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _header(context, st),
                const SizedBox(height: 20),
                if (sync.lastError.isNotEmpty)
                  _errorBanner(context, sync.lastError),
                if (!sync.configured)
                  _setup(context)
                else
                  DefaultTabController(
                    length: 5,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        _connectionCard(context),
                        const SizedBox(height: 20),
                        _summary(context),
                        const SizedBox(height: 20),
                        _dashboard(context),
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

  Widget _header(BuildContext context, AppState st) {
    final a7 = context.a7;
    final sync = st.syncCenter;
    return Row(
      children: [
        Container(
          width: 42,
          height: 42,
          decoration: BoxDecoration(
            color: a7.soft,
            borderRadius: BorderRadius.circular(12),
          ),
          child: A7Icon(A7Icons.wifi, size: 20, color: a7.brand),
        ),
        const SizedBox(width: 13),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('同步中心',
                  style: TextStyle(
                      fontSize: 21, fontWeight: FontWeight.w800, color: a7.t1)),
              const SizedBox(height: 3),
              Text('在你的设备与可信存储之间，安全地同步文件',
                  style: TextStyle(fontSize: 12, color: a7.t3)),
            ],
          ),
        ),
        if (sync.configured) ...[
          OutlinedButton.icon(
            onPressed: () => _showModePicker(context),
            icon: A7Icon(A7Icons.refresh, size: 14, color: a7.t2),
            label: const Text('切换模式'),
          ),
          const SizedBox(width: 8),
        ],
        _statusPill(context, sync.configured ? sync.modeLabel : '尚未配置',
            sync.configured ? a7.brand : a7.t3),
      ],
    );
  }

  Widget _setup(BuildContext context) {
    final a7 = context.a7;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: a7.panel,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: a7.line),
          ),
          child: Row(
            children: [
              A7Icon(A7Icons.info, size: 18, color: a7.brand),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('选择适合你的同步方式',
                        style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                            color: a7.t1)),
                    const SizedBox(height: 4),
                    Text(
                        '两种模式共用设备、文件夹、传输、冲突与空间状态。'
                        '连接后将显示真实后端状态，未连接的配置不会产生同步活动。',
                        style: TextStyle(
                            fontSize: 11.5, color: a7.t3, height: 1.5)),
                  ],
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 16),
        LayoutBuilder(
          builder: (context, constraints) {
            final cards = [
              _modeCard(
                context,
                icon: A7Icons.wifi,
                tint: a7.brand,
                soft: a7.soft,
                title: '无服务器 P2P',
                badge: 'Syncthing',
                description: '设备之间直接发现与传输，不依赖中心服务器。'
                    '适合个人设备、局域网与可信设备间的文件同步。',
                features: const ['无需自建服务器', '设备身份认证与传输加密', '增量文件同步'],
                action: '配置 P2P',
                onTap: () => _showPeerToPeerDialog(context),
              ),
              _modeCard(
                context,
                icon: A7Icons.database,
                tint: a7.cyan,
                soft: a7.cyanSoft,
                title: 'Seafile 服务器',
                badge: '自建 / 可信服务器',
                description: '连接你自己建设或信任的 Seafile 服务，'
                    '统一管理账户、配额、共享与跨设备文件。',
                features: const ['服务器集中管理', '账户与配额', '双向文件夹同步'],
                action: '配置服务器',
                onTap: () => _showSeafileDialog(context),
              ),
            ];
            if (constraints.maxWidth < 720) {
              return Column(
                children: [
                  for (var i = 0; i < cards.length; i++) ...[
                    if (i > 0) const SizedBox(height: 14),
                    cards[i],
                  ],
                ],
              );
            }
            return Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(child: cards[0]),
                const SizedBox(width: 14),
                Expanded(child: cards[1]),
              ],
            );
          },
        ),
        const SizedBox(height: 18),
        Text(
            'Syncthing 设备身份与传输加密由本地内核管理；Seafile 密码只用于换取'
            '令牌并保存到系统安全存储，不写入同步配置。',
            style: TextStyle(fontSize: 11, color: a7.t4, height: 1.5)),
      ],
    );
  }

  Widget _modeCard(
    BuildContext context, {
    required String icon,
    required Color tint,
    required Color soft,
    required String title,
    required String badge,
    required String description,
    required List<String> features,
    required String action,
    required VoidCallback onTap,
  }) {
    final a7 = context.a7;
    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: a7.panel,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: a7.line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(
                    color: soft, borderRadius: BorderRadius.circular(11)),
                child: A7Icon(icon, size: 20, color: tint),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text(title,
                    style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w800,
                        color: a7.t1)),
              ),
              _statusPill(context, badge, tint),
            ],
          ),
          const SizedBox(height: 14),
          Text(description,
              style: TextStyle(fontSize: 12, color: a7.t3, height: 1.6)),
          const SizedBox(height: 14),
          for (final feature in features)
            Padding(
              padding: const EdgeInsets.only(bottom: 7),
              child: Row(
                children: [
                  A7Icon(A7Icons.check, size: 13, color: tint),
                  const SizedBox(width: 8),
                  Text(feature, style: TextStyle(fontSize: 11.5, color: a7.t2)),
                ],
              ),
            ),
          const SizedBox(height: 12),
          FilledButton(
            onPressed: onTap,
            style: FilledButton.styleFrom(backgroundColor: tint),
            child: Text(action),
          ),
        ],
      ),
    );
  }

  Widget _connectionCard(BuildContext context) {
    final a7 = context.a7;
    final st = context.watch<AppState>();
    final sync = st.syncCenter;
    final detail = switch (sync.mode) {
      SyncMode.peerToPeer => '设备名称：${sync.deviceName}',
      SyncMode.seafile => '${sync.serverUrl} · ${sync.username}',
      SyncMode.unconfigured => '',
    };
    final actions = <Widget>[
      if (sync.connected) ...[
        OutlinedButton.icon(
          onPressed: st.refreshSync,
          icon: A7Icon(A7Icons.refresh, size: 14, color: a7.t2),
          label: const Text('立即刷新'),
        ),
        const SizedBox(width: 8),
        OutlinedButton.icon(
          onPressed: st.disconnectSync,
          icon: A7Icon(A7Icons.x, size: 14, color: a7.t2),
          label: const Text('断开'),
        ),
      ] else
        FilledButton.icon(
          onPressed: sync.busy || !st.syncSupported
              ? null
              : () => _connectFromCard(context),
          icon: sync.busy
              ? const SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const A7Icon(A7Icons.wifi, size: 14, color: Colors.white),
          label: Text(sync.busy
              ? '连接中…'
              : st.syncSupported
                  ? (sync.mode == SyncMode.seafile ? '验证并连接' : '启动并连接')
                  : '当前平台不支持'),
        ),
    ];
    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: a7.panel,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: a7.line),
      ),
      child: Column(
        children: [
          Row(
            children: [
              Container(
                width: 38,
                height: 38,
                decoration: BoxDecoration(
                    color: sync.connected ? a7.greenSoft : a7.amberSoft,
                    borderRadius: BorderRadius.circular(10)),
                child: A7Icon(A7Icons.wifi,
                    size: 18, color: sync.connected ? a7.green : a7.amber),
              ),
              const SizedBox(width: 13),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(sync.modeLabel,
                              style: TextStyle(
                                  fontSize: 13.5,
                                  fontWeight: FontWeight.w700,
                                  color: a7.t1)),
                        ),
                        const SizedBox(width: 9),
                        _statusPill(context, sync.connectionLabel,
                            sync.connected ? a7.green : a7.amber),
                      ],
                    ),
                    const SizedBox(height: 5),
                    Text(detail,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 11.5, color: a7.t3)),
                    if (sync.localDeviceId.isNotEmpty) ...[
                      const SizedBox(height: 5),
                      Row(
                        children: [
                          Expanded(
                            child: Text('本机设备 ID：${sync.localDeviceId}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(fontSize: 10.5, color: a7.t4)),
                          ),
                          IconButton(
                            tooltip: '复制设备 ID',
                            onPressed: () async {
                              await Clipboard.setData(
                                  ClipboardData(text: sync.localDeviceId));
                              if (context.mounted) st.showToast('设备 ID 已复制');
                            },
                            icon: const Icon(Icons.copy, size: 14),
                          ),
                        ],
                      ),
                    ],
                    if (sync.credentialPersistence ==
                        SyncCredentialPersistence.sessionOnly) ...[
                      const SizedBox(height: 4),
                      Text('系统安全存储不可用，凭据仅保留在本次会话',
                          style: TextStyle(fontSize: 10.5, color: a7.amber)),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 12),
              Wrap(spacing: 8, runSpacing: 8, children: actions),
            ],
          ),
        ],
      ),
    );
  }

  Widget _errorBanner(BuildContext context, String message) {
    final a7 = context.a7;
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 16),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: a7.redSoft,
        borderRadius: BorderRadius.circular(9),
        border: Border.all(color: a7.red.withValues(alpha: 0.35)),
      ),
      child: Row(
        children: [
          A7Icon(A7Icons.alert, size: 16, color: a7.red),
          const SizedBox(width: 9),
          Expanded(
              child: Text(message,
                  style: TextStyle(fontSize: 11.5, color: a7.red))),
        ],
      ),
    );
  }

  Widget _summary(BuildContext context) {
    final sync = context.watch<AppState>().syncCenter;
    final items = [
      ('设备', sync.devices.length, A7Icons.wifi),
      ('同步文件夹', sync.folders.length, A7Icons.folder),
      ('进行中传输', sync.transfers.length, A7Icons.activity),
      ('待处理冲突', sync.conflicts.length, A7Icons.alert),
    ];
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth < 620
            ? constraints.maxWidth
            : (constraints.maxWidth - 36) / 4;
        return Wrap(
          spacing: 12,
          runSpacing: 12,
          children: [
            for (final item in items)
              SizedBox(
                  width: width,
                  child: _statCard(context, item.$1, item.$2, item.$3)),
          ],
        );
      },
    );
  }

  Widget _statCard(BuildContext context, String label, int value, String icon) {
    final a7 = context.a7;
    return Container(
      padding: const EdgeInsets.all(15),
      decoration: BoxDecoration(
        color: a7.panel,
        borderRadius: BorderRadius.circular(11),
        border: Border.all(color: a7.line),
      ),
      child: Row(
        children: [
          A7Icon(icon, size: 17, color: a7.t3),
          const SizedBox(width: 10),
          Expanded(
            child: Text(label, style: TextStyle(fontSize: 11.5, color: a7.t3)),
          ),
          Text('$value',
              style: TextStyle(
                  fontSize: 18, fontWeight: FontWeight.w800, color: a7.t1)),
        ],
      ),
    );
  }

  Widget _dashboard(BuildContext context) {
    final a7 = context.a7;
    return Container(
      decoration: BoxDecoration(
        color: a7.panel,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: a7.line),
      ),
      child: const Column(
        children: [
          TabBar(
            isScrollable: true,
            tabs: [
              Tab(text: '总览'),
              Tab(text: '设备'),
              Tab(text: '同步文件夹'),
              Tab(text: '传输'),
              Tab(text: '冲突与空间'),
            ],
          ),
          SizedBox(
            height: 330,
            child: TabBarView(
              children: [
                _OverviewTab(),
                _DevicesTab(onAdd: _showAddDeviceDialog),
                _FoldersTab(onAdd: _showAddFolderDialog),
                _TransfersTab(),
                _ConflictsTab(),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _showModePicker(BuildContext context) async {
    final choice = await showDialog<SyncMode>(
      context: context,
      builder: (context) => SimpleDialog(
        title: const Text('切换同步模式'),
        children: [
          SimpleDialogOption(
            onPressed: () => Navigator.pop(context, SyncMode.peerToPeer),
            child: const ListTile(
              leading: Icon(Icons.wifi),
              title: Text('无服务器 P2P'),
              subtitle: Text('启动本机 Syncthing 内核'),
            ),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(context, SyncMode.seafile),
            child: const ListTile(
              leading: Icon(Icons.dns_outlined),
              title: Text('Seafile 服务器'),
              subtitle: Text('连接自建或可信服务器'),
            ),
          ),
        ],
      ),
    );
    if (choice == null || !context.mounted) return;
    if (choice == SyncMode.peerToPeer) {
      await _showPeerToPeerDialog(context);
    } else {
      await _showSeafileDialog(context);
    }
  }

  Future<void> _showPeerToPeerDialog(BuildContext context) async {
    final st = context.read<AppState>();
    final initial = st.syncCenter.mode == SyncMode.peerToPeer
        ? st.syncCenter.deviceName
        : '本机';
    final name = await showDialog<String>(
      context: context,
      builder: (_) => _PeerToPeerDialog(initialName: initial),
    );
    if (name != null && context.mounted) {
      await st.configurePeerToPeer(name);
      if (context.mounted) await st.connectSync();
    }
  }

  Future<void> _showSeafileDialog(BuildContext context) async {
    final st = context.read<AppState>();
    final current = st.syncCenter;
    final result = await showDialog<
        ({String serverUrl, String username, String password})>(
      context: context,
      builder: (_) => _SeafileDialog(
        initialServerUrl:
            current.mode == SyncMode.seafile ? current.serverUrl : '',
        initialUsername:
            current.mode == SyncMode.seafile ? current.username : '',
      ),
    );
    if (result != null && context.mounted) {
      await st.configureSeafile(result.serverUrl, result.username);
      if (context.mounted) await st.connectSync(secret: result.password);
    }
  }
}

Future<void> _connectFromCard(BuildContext context) async {
  final st = context.read<AppState>();
  if (st.syncCenter.mode != SyncMode.seafile) {
    await st.connectSync();
    return;
  }
  final password = await showDialog<String>(
    context: context,
    builder: (_) => _SeafilePasswordDialog(
      detail: '${st.syncCenter.serverUrl} · ${st.syncCenter.username}',
    ),
  );
  if (password == null || !context.mounted) return;
  await st.connectSync(secret: password.isEmpty ? null : password);
}

Future<void> _acceptPendingFolder(
    BuildContext context, SyncFolder offered) async {
  final picked = await A7FilePickerDialog.show(
    context,
    title: '选择「${offered.name}」的本地目录',
    mode: PickerMode.directory,
  );
  if (picked.isEmpty || !context.mounted) return;
  await context.read<AppState>().addSyncFolder(SyncFolderInput(
        name: offered.name,
        localPath: picked.first.path,
        remoteRepoId: offered.id,
        deviceIds: offered.deviceIds,
      ));
}

Future<void> _showAddDeviceDialog(BuildContext context) async {
  final st = context.read<AppState>();
  final deviceId = await showDialog<String>(
    context: context,
    builder: (_) => const _AddDeviceDialog(),
  );
  if (deviceId != null && context.mounted) await st.addSyncDevice(deviceId);
}

Future<void> _showAddFolderDialog(BuildContext context) async {
  final st = context.read<AppState>();
  final mode = st.syncCenter.mode;
  final repositories = mode == SyncMode.seafile
      ? await st.listSyncRepositories()
      : <SyncRepository>[];
  if (!context.mounted) return;
  final selectedDevices = <String>{};
  final input = await showDialog<SyncFolderInput>(
    context: context,
    builder: (_) => _AddSyncFolderDialog(
      mode: mode,
      repositories: repositories,
      devices: st.syncCenter.devices,
      selectedDevices: selectedDevices,
    ),
  );
  if (input != null && context.mounted) await st.addSyncFolder(input);
}

Widget _statusPill(BuildContext context, String text, Color color) {
  return Container(
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
    decoration: BoxDecoration(
      color: color.withValues(alpha: 0.12),
      borderRadius: BorderRadius.circular(999),
    ),
    child: Text(text,
        style:
            TextStyle(fontSize: 10, fontWeight: FontWeight.w600, color: color)),
  );
}

class _PeerToPeerDialog extends StatefulWidget {
  const _PeerToPeerDialog({required this.initialName});

  final String initialName;

  @override
  State<_PeerToPeerDialog> createState() => _PeerToPeerDialogState();
}

class _PeerToPeerDialogState extends State<_PeerToPeerDialog> {
  late final TextEditingController _controller;
  final _formKey = GlobalKey<FormState>();

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.initialName);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('配置无服务器 P2P'),
      content: Form(
        key: _formKey,
        child: SizedBox(
          width: 420,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('为这台设备设置一个易识别的名称。Syncthing 内核接入后，'
                  '其他设备将通过该名称识别它。'),
              const SizedBox(height: 16),
              TextFormField(
                controller: _controller,
                autofocus: true,
                decoration: const InputDecoration(labelText: '设备名称'),
                validator: (value) =>
                    value == null || value.trim().isEmpty ? '请输入设备名称' : null,
              ),
              const SizedBox(height: 14),
              _kernelNotice(context, p2p: true),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(context), child: const Text('取消')),
        FilledButton(
          onPressed: () {
            if (_formKey.currentState?.validate() ?? false) {
              Navigator.pop(context, _controller.text.trim());
            }
          },
          child: const Text('保存并连接'),
        ),
      ],
    );
  }
}

class _SeafileDialog extends StatefulWidget {
  const _SeafileDialog(
      {required this.initialServerUrl, required this.initialUsername});

  final String initialServerUrl;
  final String initialUsername;

  @override
  State<_SeafileDialog> createState() => _SeafileDialogState();
}

class _SeafileDialogState extends State<_SeafileDialog> {
  late final TextEditingController _serverController;
  late final TextEditingController _userController;
  final _passwordController = TextEditingController();
  final _formKey = GlobalKey<FormState>();
  bool _obscure = true;

  @override
  void initState() {
    super.initState();
    _serverController = TextEditingController(text: widget.initialServerUrl);
    _userController = TextEditingController(text: widget.initialUsername);
  }

  @override
  void dispose() {
    _serverController.dispose();
    _userController.dispose();
    _passwordController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('配置 Seafile 服务器'),
      content: Form(
        key: _formKey,
        child: SizedBox(
          width: 440,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('连接你自己建设或信任的 Seafile 服务。'),
                const SizedBox(height: 16),
                TextFormField(
                  controller: _serverController,
                  keyboardType: TextInputType.url,
                  decoration: const InputDecoration(
                    labelText: '服务器地址',
                    hintText: 'https://cloud.example.com',
                  ),
                  validator: (value) {
                    final raw = value?.trim() ?? '';
                    final uri = Uri.tryParse(raw);
                    if (raw.isEmpty) return '请输入服务器地址';
                    if (uri == null ||
                        !['http', 'https'].contains(uri.scheme) ||
                        uri.host.isEmpty) {
                      return '请输入完整的 HTTP 或 HTTPS 地址';
                    }
                    return null;
                  },
                ),
                const SizedBox(height: 12),
                TextFormField(
                  controller: _userController,
                  decoration: const InputDecoration(labelText: '用户名'),
                  validator: (value) =>
                      value == null || value.trim().isEmpty ? '请输入用户名' : null,
                ),
                const SizedBox(height: 12),
                TextFormField(
                  controller: _passwordController,
                  obscureText: _obscure,
                  decoration: InputDecoration(
                    labelText: '密码（本次填写，不保存）',
                    suffixIcon: IconButton(
                      tooltip: _obscure ? '显示密码' : '隐藏密码',
                      icon: Icon(_obscure
                          ? Icons.visibility_outlined
                          : Icons.visibility_off_outlined),
                      onPressed: () => setState(() => _obscure = !_obscure),
                    ),
                  ),
                ),
                const SizedBox(height: 14),
                _kernelNotice(context, seafile: true),
              ],
            ),
          ),
        ),
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(context), child: const Text('取消')),
        FilledButton(
          onPressed: () {
            if (_formKey.currentState?.validate() ?? false) {
              final password = _passwordController.text;
              _passwordController.clear();
              Navigator.pop(context, (
                serverUrl: _serverController.text.trim(),
                username: _userController.text.trim(),
                password: password,
              ));
            }
          },
          child: const Text('保存并连接'),
        ),
      ],
    );
  }
}

Widget _kernelNotice(BuildContext context,
    {bool seafile = false, bool p2p = false}) {
  final a7 = context.a7;
  return Container(
    padding: const EdgeInsets.all(11),
    decoration: BoxDecoration(
        color: a7.amberSoft, borderRadius: BorderRadius.circular(8)),
    child: Text(
      seafile
          ? '密码仅用于本次登录，不会写入偏好文件；认证令牌保存到系统安全存储。'
              '若安全存储不可用，令牌仅保留在本次会话。'
          : p2p
              ? '将启动本机 Syncthing 内核并生成独立设备身份。API key 保存在系统安全存储，'
                  '不会进入偏好或日志。'
              : '当前只保存设备名称与模式，不会创建同步连接。'
                  'Syncthing 内核接入后再配对设备与添加文件夹。',
      style: TextStyle(fontSize: 11, color: a7.amber, height: 1.5),
    ),
  );
}

class _SeafilePasswordDialog extends StatefulWidget {
  const _SeafilePasswordDialog({required this.detail});

  final String detail;

  @override
  State<_SeafilePasswordDialog> createState() => _SeafilePasswordDialogState();
}

class _SeafilePasswordDialogState extends State<_SeafilePasswordDialog> {
  final _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('连接 Seafile'),
      content: SizedBox(
        width: 380,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(widget.detail),
            const SizedBox(height: 12),
            TextField(
              controller: _controller,
              autofocus: true,
              obscureText: true,
              decoration: const InputDecoration(
                labelText: '密码（仅本次认证）',
                helperText: '若已保存有效令牌，可留空直接连接',
              ),
              onSubmitted: (value) => Navigator.pop(context, value),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(context), child: const Text('取消')),
        FilledButton(
          onPressed: () => Navigator.pop(context, _controller.text),
          child: const Text('连接'),
        ),
      ],
    );
  }
}

class _AddDeviceDialog extends StatefulWidget {
  const _AddDeviceDialog();

  @override
  State<_AddDeviceDialog> createState() => _AddDeviceDialogState();
}

class _AddDeviceDialogState extends State<_AddDeviceDialog> {
  final _controller = TextEditingController();
  final _formKey = GlobalKey<FormState>();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('添加 Syncthing 设备'),
      content: Form(
        key: _formKey,
        child: SizedBox(
          width: 440,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('在另一台设备运行 Syncthing，复制其设备 ID 并粘贴到此处。'
                  '添加后仍需由对方明确接受。'),
              const SizedBox(height: 14),
              TextFormField(
                controller: _controller,
                autofocus: true,
                decoration: const InputDecoration(labelText: '对方设备 ID'),
                validator: (value) =>
                    value == null || value.trim().isEmpty ? '请输入设备 ID' : null,
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(context), child: const Text('取消')),
        FilledButton(
          onPressed: () {
            if (_formKey.currentState?.validate() ?? false) {
              Navigator.pop(context, _controller.text.trim());
            }
          },
          child: const Text('添加设备'),
        ),
      ],
    );
  }
}

class _AddSyncFolderDialog extends StatefulWidget {
  const _AddSyncFolderDialog({
    required this.mode,
    required this.repositories,
    required this.devices,
    required this.selectedDevices,
  });

  final SyncMode mode;
  final List<SyncRepository> repositories;
  final List<SyncDevice> devices;
  final Set<String> selectedDevices;

  @override
  State<_AddSyncFolderDialog> createState() => _AddSyncFolderDialogState();
}

class _AddSyncFolderDialogState extends State<_AddSyncFolderDialog> {
  final _formKey = GlobalKey<FormState>();
  final _nameController = TextEditingController();
  final _pathController = TextEditingController();
  final _remoteController = TextEditingController(text: '/');
  String? _repositoryId;
  bool _choosing = false;

  @override
  void dispose() {
    _nameController.dispose();
    _pathController.dispose();
    _remoteController.dispose();
    super.dispose();
  }

  Future<void> _chooseDirectory() async {
    setState(() => _choosing = true);
    final picked = await A7FilePickerDialog.show(
      context,
      title: '选择同步文件夹',
      mode: PickerMode.directory,
    );
    if (!mounted) return;
    setState(() => _choosing = false);
    if (picked.isEmpty) return;
    final path = picked.first.path;
    setState(() {
      _pathController.text = path;
      if (_nameController.text.trim().isEmpty) {
        _nameController.text = path.replaceAll('\\', '/').split('/').last;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final writable = widget.repositories
        .where((repository) => !repository.readOnly && !repository.encrypted)
        .toList(growable: false);
    return AlertDialog(
      title: const Text('添加同步文件夹'),
      content: Form(
        key: _formKey,
        child: SizedBox(
          width: 520,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                TextFormField(
                  controller: _nameController,
                  decoration: const InputDecoration(labelText: '显示名称'),
                  validator: (value) =>
                      value == null || value.trim().isEmpty ? '请输入显示名称' : null,
                ),
                const SizedBox(height: 12),
                TextFormField(
                  controller: _pathController,
                  readOnly: true,
                  decoration: InputDecoration(
                    labelText: '本地目录',
                    suffixIcon: IconButton(
                      tooltip: '选择目录',
                      onPressed: _choosing ? null : _chooseDirectory,
                      icon: _choosing
                          ? const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.folder_outlined),
                    ),
                  ),
                  validator: (value) =>
                      value == null || value.trim().isEmpty ? '请选择本地目录' : null,
                ),
                if (widget.mode == SyncMode.peerToPeer) ...[
                  const SizedBox(height: 16),
                  Text('共享给设备',
                      style: TextStyle(fontSize: 12, color: context.a7.t2)),
                  const SizedBox(height: 6),
                  if (widget.devices.isEmpty)
                    Text('请先添加并连接至少一台设备',
                        style: TextStyle(fontSize: 11, color: context.a7.amber))
                  else
                    Wrap(
                      spacing: 8,
                      children: [
                        for (final device in widget.devices)
                          FilterChip(
                            label: Text(device.name),
                            selected:
                                widget.selectedDevices.contains(device.id),
                            onSelected: (selected) => setState(() {
                              if (selected) {
                                widget.selectedDevices.add(device.id);
                              } else {
                                widget.selectedDevices.remove(device.id);
                              }
                            }),
                          ),
                      ],
                    ),
                ] else ...[
                  const SizedBox(height: 12),
                  if (writable.isEmpty)
                    Text('没有可写的未加密仓库',
                        style: TextStyle(fontSize: 11, color: context.a7.amber))
                  else
                    DropdownButtonFormField<String>(
                      value: _repositoryId,
                      decoration:
                          const InputDecoration(labelText: 'Seafile 仓库'),
                      items: [
                        for (final repository in writable)
                          DropdownMenuItem(
                            value: repository.id,
                            child: Text(repository.name),
                          ),
                      ],
                      onChanged: (value) =>
                          setState(() => _repositoryId = value),
                      validator: (value) => value == null ? '请选择仓库' : null,
                    ),
                  const SizedBox(height: 12),
                  TextFormField(
                    controller: _remoteController,
                    decoration: const InputDecoration(labelText: '远程目录'),
                    validator: (value) {
                      final raw = value?.trim() ?? '';
                      if (!raw.startsWith('/')) return '远程目录必须以 / 开头';
                      if (raw.split('/').contains('..')) return '远程目录不能包含 ..';
                      return null;
                    },
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(context), child: const Text('取消')),
        FilledButton(
          onPressed: () {
            if (!(_formKey.currentState?.validate() ?? false)) return;
            if (widget.mode == SyncMode.peerToPeer &&
                widget.selectedDevices.isEmpty) {
              ScaffoldMessenger.of(context)
                  .showSnackBar(const SnackBar(content: Text('请至少选择一台共享设备')));
              return;
            }
            if (widget.mode == SyncMode.seafile && _repositoryId == null) {
              return;
            }
            final path = _pathController.text.trim();
            Navigator.pop(
                context,
                SyncFolderInput(
                  name: _nameController.text.trim(),
                  localPath: path,
                  remotePath: widget.mode == SyncMode.seafile
                      ? _remoteController.text.trim()
                      : '',
                  remoteRepoId: _repositoryId ?? '',
                  deviceIds: widget.selectedDevices.toList(growable: false),
                ));
          },
          child: const Text('添加并同步'),
        ),
      ],
    );
  }
}

class _OverviewTab extends StatelessWidget {
  const _OverviewTab();

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    final st = context.watch<AppState>();
    final sync = st.syncCenter;
    return ListView(
      padding: const EdgeInsets.all(20),
      children: [
        _emptyState(context, A7Icons.activity, '尚无同步活动',
            '连接同步内核并添加文件夹后，这里会显示同步进度与最近活动。'),
        const SizedBox(height: 16),
        _infoRow(context, '当前模式', sync.modeLabel),
        _infoRow(context, '连接状态', sync.connectionLabel),
        _infoRow(context, '上次同步',
            sync.lastSyncedAt == null ? '尚未同步' : '${sync.lastSyncedAt}'),
        _infoRow(context, '运行内核',
            st.syncSupported ? (sync.connected ? '已连接' : '未启动') : '平台不支持'),
        if (sync.lastError.isNotEmpty)
          _infoRow(context, '最近错误', sync.lastError),
        const SizedBox(height: 12),
        Text('连接、设备、文件夹与传输均来自所选后端的真实状态。',
            style: TextStyle(fontSize: 11, color: a7.t4)),
      ],
    );
  }
}

class _DevicesTab extends StatelessWidget {
  const _DevicesTab({required this.onAdd});

  final Future<void> Function(BuildContext) onAdd;

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    final st = context.watch<AppState>();
    final sync = st.syncCenter;
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        if (sync.capabilities.devicePairing && sync.connected)
          Align(
            alignment: Alignment.centerLeft,
            child: FilledButton.tonalIcon(
              onPressed: () => onAdd(context),
              icon: const Icon(Icons.add, size: 16),
              label: const Text('添加设备'),
            ),
          ),
        if (sync.pendingDevices.isNotEmpty) ...[
          const SizedBox(height: 12),
          Text('待接受设备',
              style: TextStyle(
                  fontSize: 12, fontWeight: FontWeight.w700, color: a7.t2)),
          for (final device in sync.pendingDevices)
            ListTile(
              leading: const Icon(Icons.devices_outlined),
              title: Text(device.name),
              subtitle: Text(device.id),
              trailing: FilledButton.tonal(
                onPressed: () => st.acceptSyncDevice(device.id),
                child: const Text('接受'),
              ),
            ),
        ],
        if (sync.devices.isEmpty)
          _emptyState(context, A7Icons.wifi, '尚未发现设备',
              '连接后添加另一台设备的 Syncthing ID；Seafile 模式显示本机与服务器。')
        else
          for (final device in sync.devices)
            ListTile(
              leading: const Icon(Icons.devices_outlined),
              title: Text(device.name),
              subtitle: Text('${device.platform} · ${device.id}'),
              trailing: _statusPill(
                  context,
                  device.status == SyncItemStatus.idle
                      ? '在线'
                      : device.status.name,
                  device.status == SyncItemStatus.idle ? a7.green : a7.t3),
            ),
      ],
    );
  }
}

class _FoldersTab extends StatelessWidget {
  const _FoldersTab({required this.onAdd});

  final Future<void> Function(BuildContext) onAdd;

  @override
  Widget build(BuildContext context) {
    final st = context.watch<AppState>();
    final sync = st.syncCenter;
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        if (sync.connected && sync.capabilities.folderSync)
          Align(
            alignment: Alignment.centerLeft,
            child: FilledButton.tonalIcon(
              onPressed: () => onAdd(context),
              icon: const Icon(Icons.add, size: 16),
              label: const Text('添加同步文件夹'),
            ),
          ),
        if (sync.pendingFolders.isNotEmpty) ...[
          const SizedBox(height: 12),
          Text('等待对方接受的共享',
              style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                  color: context.a7.t2)),
          for (final folder in sync.pendingFolders)
            Card(
              margin: const EdgeInsets.only(bottom: 8),
              child: ListTile(
                leading: const Icon(Icons.folder_outlined),
                title: Text(folder.name),
                subtitle: const Text('来自已配对设备的共享邀请'),
                trailing: FilledButton.tonal(
                  onPressed: () => _acceptPendingFolder(context, folder),
                  child: const Text('接受'),
                ),
              ),
            ),
        ],
        if (sync.folders.isEmpty)
          _emptyState(context, A7Icons.folder, '尚未添加同步文件夹',
              sync.connected ? '选择本地目录与共享设备或 Seafile 仓库。' : '连接同步后端后即可添加文件夹。')
        else
          for (final folder in sync.folders)
            Card(
              margin: const EdgeInsets.only(bottom: 8),
              child: ListTile(
                leading: Icon(folder.status == SyncItemStatus.syncing
                    ? Icons.sync
                    : Icons.folder_outlined),
                title: Text(folder.name),
                subtitle: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(folder.localPath),
                    if (folder.remotePath.isNotEmpty)
                      Text('${folder.remoteRepoId} · ${folder.remotePath}'),
                    if (folder.error.isNotEmpty)
                      Text(folder.error,
                          style: TextStyle(color: context.a7.red)),
                    Text('${folder.status.name} · 冲突 ${folder.conflictCount}'),
                  ],
                ),
                trailing: Wrap(
                  spacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    IconButton(
                      tooltip: '在文件浏览中打开',
                      onPressed: () {
                        st.navigate(ViewKey.browse);
                        st.scanRealDirectory(folder.localPath);
                      },
                      icon: const Icon(Icons.folder_open_outlined, size: 18),
                    ),
                    if (sync.capabilities.pauseFolder && sync.connected)
                      FilledButton.tonal(
                        onPressed: () =>
                            st.setSyncFolderPaused(folder.id, !folder.paused),
                        child: Text(folder.paused ? '继续' : '暂停'),
                      ),
                  ],
                ),
              ),
            ),
      ],
    );
  }
}

class _TransfersTab extends StatelessWidget {
  const _TransfersTab();

  @override
  Widget build(BuildContext context) {
    final st = context.watch<AppState>();
    final sync = st.syncCenter;
    if (sync.transfers.isEmpty) {
      return _emptyState(
          context, A7Icons.upload, '没有正在传输的文件', '开始同步后，这里会统一显示上传、下载、速度与完成进度。');
    }
    return ListView.builder(
      padding: const EdgeInsets.all(16),
      itemCount: sync.transfers.length,
      itemBuilder: (context, index) {
        final transfer = sync.transfers[index];
        return ListTile(
          leading: Icon(transfer.direction == SyncDirection.upload
              ? Icons.upload_outlined
              : Icons.download_outlined),
          title: Text(transfer.fileName),
          subtitle: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              LinearProgressIndicator(value: transfer.progress),
              Text(transfer.aggregate
                  ? '文件夹级聚合进度'
                  : '${_bytes(transfer.transferredBytes)} / ${_bytes(transfer.totalBytes)}'
                      ' · ${_bytes(transfer.bytesPerSecond)}/s'),
            ],
          ),
          trailing: sync.capabilities.cancelTransfer
              ? IconButton(
                  tooltip: '取消传输',
                  onPressed: () => st.cancelSyncTransfer(transfer.id),
                  icon: const Icon(Icons.close),
                )
              : Text('${(transfer.progress * 100).round()}%'),
        );
      },
    );
  }
}

class _ConflictsTab extends StatelessWidget {
  const _ConflictsTab();

  @override
  Widget build(BuildContext context) {
    final a7 = context.a7;
    final st = context.watch<AppState>();
    final sync = st.syncCenter;
    return ListView(
      padding: const EdgeInsets.all(20),
      children: [
        Text('冲突处理',
            style: TextStyle(
                fontSize: 13, fontWeight: FontWeight.w700, color: a7.t1)),
        const SizedBox(height: 10),
        if (sync.capabilities.conflictResolution)
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: a7.panel2,
              borderRadius: BorderRadius.circular(9),
              border: Border.all(color: a7.line),
            ),
            child: Row(
              children: [
                Icon(Icons.auto_awesome_outlined, size: 17, color: a7.brand),
                const SizedBox(width: 8),
                const Expanded(child: Text('自动冲突裁决')),
                DropdownButton<ConflictResolutionPolicy>(
                  value: sync.autoConflictPolicy,
                  items: [
                    for (final policy in ConflictResolutionPolicy.values)
                      DropdownMenuItem(
                        value: policy,
                        child: Text(conflictResolutionPolicyLabel(policy)),
                      ),
                  ],
                  onChanged: (policy) {
                    if (policy != null) st.setSyncConflictPolicy(policy);
                  },
                ),
              ],
            ),
          )
        else
          const Padding(
            padding: EdgeInsets.only(bottom: 10),
            child: Text('当前后端不支持自动冲突裁决'),
          ),
        const SizedBox(height: 10),
        if (sync.conflicts.isEmpty)
          _emptyState(context, A7Icons.shield, '没有待处理冲突',
              '检测到同一文件的多设备版本时，会在这里保留两份内容供你选择。')
        else
          for (final conflict in sync.conflicts)
            ListTile(
              leading: const Icon(Icons.warning_amber_outlined),
              title: Text(conflict.path),
              subtitle: Text('${conflict.detectedAt}'),
            ),
        const SizedBox(height: 20),
        Text('空间状态',
            style: TextStyle(
                fontSize: 13, fontWeight: FontWeight.w700, color: a7.t1)),
        const SizedBox(height: 10),
        _infoRow(context, '本地已用 / 总量',
            '${_bytes(sync.storage.localUsedBytes)} / ${_bytes(sync.storage.localTotalBytes)}'),
        _infoRow(context, '本地可用', _bytes(sync.storage.localFreeBytes)),
        _infoRow(context, '同步缓存', _bytes(sync.storage.cacheBytes)),
        _infoRow(
            context,
            '服务器已用 / 配额',
            sync.storage.remoteQuotaBytes == null
                ? '服务器接入后显示'
                : '${_bytes(sync.storage.remoteUsedBytes ?? 0)} / ${_bytes(sync.storage.remoteQuotaBytes!)}'),
      ],
    );
  }
}

Widget _emptyState(
    BuildContext context, String icon, String title, String description) {
  final a7 = context.a7;
  return Center(
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        A7Icon(icon, size: 28, color: a7.t4),
        const SizedBox(height: 12),
        Text(title,
            style: TextStyle(
                fontSize: 13, fontWeight: FontWeight.w600, color: a7.t2)),
        const SizedBox(height: 6),
        ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460),
          child: Text(description,
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 11.5, color: a7.t4, height: 1.5)),
        ),
      ],
    ),
  );
}

Widget _infoRow(BuildContext context, String label, String value) {
  final a7 = context.a7;
  return Padding(
    padding: const EdgeInsets.symmetric(vertical: 8),
    child: Row(
      children: [
        Expanded(
            child: Text(label, style: TextStyle(fontSize: 11.5, color: a7.t3))),
        Flexible(
            child: Text(value,
                textAlign: TextAlign.right,
                style: TextStyle(fontSize: 11.5, color: a7.t2))),
      ],
    ),
  );
}

String _bytes(int value) {
  if (value <= 0) return '0 B';
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  var size = value.toDouble();
  var index = 0;
  while (size >= 1024 && index < units.length - 1) {
    size /= 1024;
    index++;
  }
  return '${size.toStringAsFixed(index == 0 ? 0 : 1)} ${units[index]}';
}
