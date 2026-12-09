import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../core/organization/organization_models.dart';
import '../../core/organization/organization_session.dart';
import '../../core/state/app_state.dart';
import '../../core/sync/sync_center_state.dart';
import '../../core/theme/theme_extension.dart';
import '../icons/a7_icons.dart';

class A7OrganizationView extends StatefulWidget {
  const A7OrganizationView({super.key});

  @override
  State<A7OrganizationView> createState() => _A7OrganizationViewState();
}

class _A7OrganizationViewState extends State<A7OrganizationView> {
  late final OrganizationSession _session;
  final _formKey = GlobalKey<FormState>();
  final _server = TextEditingController();
  final _tenant = TextEditingController();
  final _username = TextEditingController();
  final _password = TextEditingController();
  final _search = TextEditingController();
  final _callback = TextEditingController();
  String _message = '';
  bool _searched = false;

  @override
  void initState() {
    super.initState();
    _session = context.read<AppState>().organizationSession;
    final config = _session.config;
    if (config != null) {
      _server.text = config.serverUrl;
      _tenant.text = config.tenantId;
      _username.text = config.username;
    }
  }

  @override
  void dispose() {
    _server.dispose();
    _tenant.dispose();
    _password.dispose();
    _search.dispose();
    _callback.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _session,
      builder: (context, _) {
        if (_session.isLoggedIn && !_searched) {
          _searched = true;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            _searchArchives();
          });
        }
        return LayoutBuilder(
          builder: (context, constraints) => SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 1050),
                child:
                    _session.isLoggedIn ? _dashboard(context) : _login(context),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _login(BuildContext context) {
    final a7 = context.a7;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _heading(context, '组织中心', '通过组织 API 使用 SSO / LDAP / OIDC 身份'),
        const SizedBox(height: 20),
        Container(
          padding: const EdgeInsets.all(20),
          decoration: BoxDecoration(
            color: a7.panel,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: a7.line),
          ),
          child: Form(
            key: _formKey,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('连接组织',
                    style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w800,
                        color: a7.t1)),
                const SizedBox(height: 6),
                Text('本地专业档案模式不会改变。组织令牌只保存到系统密钥环；不可用时仅保留在本次会话。',
                    style: TextStyle(fontSize: 12, height: 1.6, color: a7.t3)),
                const SizedBox(height: 18),
                TextFormField(
                  controller: _server,
                  keyboardType: TextInputType.url,
                  decoration: const InputDecoration(
                    labelText: '组织 API 地址',
                    hintText: 'https://archive.example.com',
                    border: OutlineInputBorder(),
                  ),
                  validator: (value) =>
                      _config(value, _tenant.text, _username.text)
                          .validationError,
                ),
                const SizedBox(height: 12),
                TextFormField(
                  controller: _tenant,
                  decoration: const InputDecoration(
                    labelText: '租户 ID（UUID）',
                    border: OutlineInputBorder(),
                  ),
                  validator: (value) =>
                      _config(_server.text, value, _username.text)
                          .validationError,
                ),
                const SizedBox(height: 12),
                TextFormField(
                  controller: _username,
                  decoration: const InputDecoration(
                    labelText: 'LDAP 账号 / OIDC 账号标识',
                    helperText: '账号标识用于区分本机安全存储中的组织会话',
                    border: OutlineInputBorder(),
                  ),
                  validator: (value) =>
                      _config(_server.text, _tenant.text, value)
                          .validationError,
                ),
                const SizedBox(height: 12),
                TextFormField(
                  controller: _password,
                  obscureText: true,
                  enableSuggestions: false,
                  autocorrect: false,
                  decoration: const InputDecoration(
                    labelText: 'LDAP 密码（仅本次登录使用）',
                    border: OutlineInputBorder(),
                  ),
                  onFieldSubmitted: (_) => _loginLdap(),
                ),
                if (_message.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  _notice(context, _message, error: true),
                ],
                if (_session.error.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  _notice(context, _session.error, error: true),
                ],
                const SizedBox(height: 18),
                Wrap(
                  spacing: 10,
                  runSpacing: 10,
                  children: [
                    FilledButton.icon(
                      onPressed: _session.busy ? null : _loginLdap,
                      icon: const Icon(Icons.login, size: 17),
                      label: const Text('LDAP 登录'),
                    ),
                    OutlinedButton.icon(
                      onPressed: _session.busy ? null : _startOidc,
                      icon: const Icon(Icons.open_in_browser, size: 17),
                      label: const Text('OIDC / SSO 登录'),
                    ),
                    if (_session.busy)
                      const Padding(
                        padding: EdgeInsets.all(10),
                        child: SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2)),
                      ),
                  ],
                ),
                if (_session.authorizationUri != null) ...[
                  const SizedBox(height: 18),
                  const Divider(),
                  const SizedBox(height: 12),
                  Text('完成组织身份提供方登录后，粘贴浏览器中的回跳地址。',
                      style: TextStyle(fontSize: 12, color: a7.t3)),
                  const SizedBox(height: 8),
                  SelectableText(_session.authorizationUri.toString(),
                      style: TextStyle(fontSize: 11, color: a7.brand)),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    children: [
                      OutlinedButton.icon(
                        onPressed: _session.launchAuthorizationPage,
                        icon: const Icon(Icons.open_in_new, size: 15),
                        label: const Text('打开浏览器'),
                      ),
                      OutlinedButton.icon(
                        onPressed: () async {
                          await Clipboard.setData(ClipboardData(
                              text: _session.authorizationUri.toString()));
                          if (context.mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                                const SnackBar(content: Text('授权地址已复制')));
                          }
                        },
                        icon: const Icon(Icons.copy, size: 15),
                        label: const Text('复制授权地址'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: _callback,
                    decoration: const InputDecoration(
                      labelText: '回跳地址',
                      hintText: 'archive7://auth/callback#accessToken=…',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 10),
                  FilledButton(
                    onPressed: _session.busy ? null : _completeOidc,
                    child: const Text('完成 OIDC 登录'),
                  ),
                ],
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _dashboard(BuildContext context) {
    final a7 = context.a7;
    final identity = _session.identity!;
    final config = _session.config!;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _heading(context, '组织中心', '已连接 ${config.normalizedServerUrl}'),
        const SizedBox(height: 16),
        Container(
          padding: const EdgeInsets.all(18),
          decoration: BoxDecoration(
              color: a7.panel,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: a7.line)),
          child: Row(
            children: [
              CircleAvatar(
                  backgroundColor: a7.soft,
                  child: A7Icon(A7Icons.database, color: a7.brand)),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(identity.displayName,
                        style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w800,
                            color: a7.t1)),
                    const SizedBox(height: 4),
                    Text(
                        '${identity.roles.join(' · ')} · 凭据${_persistenceLabel(_session.credentialPersistence)}',
                        style: TextStyle(fontSize: 12, color: a7.t3)),
                  ],
                ),
              ),
              OutlinedButton.icon(
                onPressed: _session.busy ? null : _logout,
                icon: const Icon(Icons.logout, size: 16),
                label: const Text('退出登录'),
              ),
            ],
          ),
        ),
        if (_session.error.isNotEmpty) ...[
          const SizedBox(height: 12),
          _notice(context, _session.error, error: true),
        ],
        const SizedBox(height: 20),
        Row(
          children: [
            Expanded(
              child: TextField(
                controller: _search,
                decoration: const InputDecoration(
                  labelText: '检索组织档案',
                  prefixIcon: Icon(Icons.search),
                  border: OutlineInputBorder(),
                ),
                onSubmitted: (_) => _searchArchives(),
              ),
            ),
            const SizedBox(width: 10),
            FilledButton.icon(
              onPressed: _session.busy ? null : _searchArchives,
              icon: const Icon(Icons.search, size: 17),
              label: const Text('检索'),
            ),
          ],
        ),
        const SizedBox(height: 16),
        if (_session.archives.isEmpty)
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(32),
            decoration: BoxDecoration(
                color: a7.panel,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: a7.line)),
            child: Column(
              children: [
                A7Icon(A7Icons.archive, size: 30, color: a7.t3),
                const SizedBox(height: 10),
                Text('没有可显示的档案', style: TextStyle(color: a7.t3)),
              ],
            ),
          )
        else
          for (final archive in _session.archives)
            Container(
              margin: const EdgeInsets.only(bottom: 8),
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                  color: a7.panel,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: a7.line)),
              child: ListTile(
                contentPadding: EdgeInsets.zero,
                leading: A7Icon(A7Icons.archive, color: a7.brand),
                title: Text(archive.title,
                    style:
                        TextStyle(fontWeight: FontWeight.w700, color: a7.t1)),
                subtitle: Text(
                    '${archive.archiveNumber} · ${archive.accessionId} · ${archive.accessLevel}',
                    style: TextStyle(fontSize: 11, color: a7.t3)),
                trailing: Text(
                    archive.createdAt.toLocal().toString().split('.').first,
                    style: TextStyle(fontSize: 10, color: a7.t4)),
              ),
            ),
        const SizedBox(height: 14),
        TextButton.icon(
          onPressed: _session.busy ? null : _confirmClear,
          icon: const Icon(Icons.delete_outline, size: 16),
          label: const Text('移除本机组织配置'),
          style: TextButton.styleFrom(foregroundColor: a7.red),
        ),
      ],
    );
  }

  OrganizationConfig _config(
          String? server, String? tenant, String? username) =>
      OrganizationConfig(
          serverUrl: server ?? '',
          tenantId: tenant ?? '',
          username: username ?? '');

  Future<void> _loginLdap() async {
    if (!(_formKey.currentState?.validate() ?? false)) return;
    final password = _password.text;
    setState(() => _message = '');
    try {
      await _session.loginLdap(
        serverUrl: _server.text,
        tenantId: _tenant.text,
        username: _username.text,
        password: password,
      );
      _password.clear();
      _searched = false;
    } on OrganizationException catch (error) {
      setState(() => _message = error.message);
    } finally {
      if (mounted) _password.clear();
    }
  }

  Future<void> _startOidc() async {
    if (!(_formKey.currentState?.validate() ?? false)) return;
    setState(() => _message = '');
    try {
      await _session.startOidc(
          serverUrl: _server.text,
          tenantId: _tenant.text,
          username: _username.text);
    } on OrganizationException catch (error) {
      setState(() => _message = error.message);
    }
  }

  Future<void> _completeOidc() async {
    setState(() => _message = '');
    try {
      await _session.completeOidcRedirect(_callback.text);
      _callback.clear();
      _searched = false;
    } on OrganizationException catch (error) {
      setState(() => _message = error.message);
    } on Object {
      setState(() => _message = 'OIDC 回跳无效或已过期');
    }
  }

  Future<void> _searchArchives() async {
    try {
      await _session.searchArchives(_search.text);
    } on OrganizationException {
      // The session exposes the actionable error in the dashboard.
    }
  }

  Future<void> _logout() async {
    await _session.logout();
    _password.clear();
    _searched = false;
  }

  Future<void> _confirmClear() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('移除本机组织配置？'),
        content: const Text('将退出当前组织会话并删除本机保存的令牌，不会删除服务器上的档案。'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('移除')),
        ],
      ),
    );
    if (confirmed ?? false) await _session.clearConfiguration();
  }

  String _persistenceLabel(SyncCredentialPersistence? value) => switch (value) {
        SyncCredentialPersistence.persistent => '已存系统密钥环',
        SyncCredentialPersistence.sessionOnly => '仅本次会话有效',
        SyncCredentialPersistence.failed => '保存失败',
        null => '状态未知',
      };

  Widget _heading(BuildContext context, String title, String subtitle) {
    final a7 = context.a7;
    return Row(
      children: [
        Container(
          width: 44,
          height: 44,
          decoration: BoxDecoration(
              color: a7.soft, borderRadius: BorderRadius.circular(12)),
          child: A7Icon(A7Icons.database, size: 21, color: a7.brand),
        ),
        const SizedBox(width: 13),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(title,
                  style: TextStyle(
                      fontSize: 21, fontWeight: FontWeight.w800, color: a7.t1)),
              const SizedBox(height: 3),
              Text(subtitle, style: TextStyle(fontSize: 12, color: a7.t3)),
            ],
          ),
        ),
      ],
    );
  }

  Widget _notice(BuildContext context, String message, {required bool error}) {
    final a7 = context.a7;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: error ? a7.redSoft : a7.soft,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(message,
          style: TextStyle(fontSize: 12, color: error ? a7.red : a7.t2)),
    );
  }
}
