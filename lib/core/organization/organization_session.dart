import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../state/preferences_service.dart';
import '../sync/sync_center_state.dart';
import '../sync/sync_credential_store.dart';
import 'organization_api_client.dart';
import 'organization_models.dart';

class OrganizationSession extends ChangeNotifier {
  OrganizationSession({
    required PreferencesService preferences,
    SecureSyncCredentialStore? credentials,
    http.Client Function()? clientFactory,
  })  : _preferences = preferences,
        _credentials = credentials ?? SecureSyncCredentialStore(),
        _clientFactory = clientFactory;

  static const configKey = 'a7.organization.config';
  static const pendingOidcKey = 'a7.organization.oidc.pending.v1';
  static const _pendingOidcLifetime = Duration(minutes: 10);

  PreferencesService _preferences;
  final SecureSyncCredentialStore _credentials;
  final http.Client Function()? _clientFactory;
  OrganizationConfig? _config;
  OrganizationTokens? _tokens;
  OrganizationIdentity? _identity;
  OrganizationApiClient? _client;
  Uri? _authorizationUri;
  OrganizationConfig? _pendingOidcConfig;
  String? _pendingOidcState;
  DateTime? _pendingOidcExpiresAt;
  Future<bool>? _refreshFlight;
  bool _busy = false;
  bool _disposed = false;
  String _error = '';
  SyncCredentialPersistence? _persistence;
  List<OrganizationArchive> _archives = const [];

  OrganizationConfig? get config => _config;
  OrganizationTokens? get tokens => _tokens;
  OrganizationIdentity? get identity => _identity;
  Uri? get authorizationUri => _authorizationUri;
  bool get isLoggedIn => _identity != null && _tokens != null;
  bool get busy => _busy;
  String get error => _error;
  SyncCredentialPersistence? get credentialPersistence => _persistence;
  List<OrganizationArchive> get archives => List.unmodifiable(_archives);

  void attachPreferences(PreferencesService preferences) {
    _preferences = preferences;
  }

  Future<void> restore() async {
    await _restorePendingOidc();
    final raw = _preferences.getString(configKey);
    if (raw.isEmpty) return;
    try {
      final config =
          OrganizationConfig.fromJson(jsonDecode(raw) as Map<String, dynamic>);
      final stored = await _credentials.read(config.credentialTarget);
      _config = config;
      _authorizationUri = null;
      if (stored == null || stored.isEmpty) {
        notifyListeners();
        return;
      }
      _tokens = OrganizationTokens.fromJson(
          jsonDecode(stored) as Map<String, dynamic>);
      _installClient();
      if (!_tokens!.isAccessTokenUsable && !await refresh()) {
        notifyListeners();
        return;
      }
      await _loadIdentity();
    } on Object {
      _error = '无法恢复组织会话，请重新登录';
    }
    _emit();
  }

  Future<void> loginLdap({
    required String serverUrl,
    required String tenantId,
    required String username,
    required String password,
  }) async {
    final config = OrganizationConfig(
      serverUrl: serverUrl,
      tenantId: tenantId,
      username: username,
    );
    final invalid = config.validationError;
    if (invalid != null) throw OrganizationException(invalid);
    _setBusy(true);
    await _clearPendingOidc();
    try {
      final client = _newClient(config);
      try {
        final response = await client.postPublic('/v1/auth/ldap', {
          'tenantId': config.tenantId,
          'username': config.username,
          'password': password,
        });
        _config = config;
        _installClient();
        _applySessionResponse(response);
        await _persistTokens();
        await _persistConfig();
      } finally {
        client.close();
      }
      _error = '';
    } on OrganizationException {
      rethrow;
    } on Object {
      throw const OrganizationException('组织登录失败，请检查账号、密码和服务器配置');
    } finally {
      _setBusy(false);
    }
  }

  Future<Uri> startOidc({
    required String serverUrl,
    required String tenantId,
    required String username,
  }) async {
    final config = OrganizationConfig(
      serverUrl: serverUrl,
      tenantId: tenantId,
      username: username,
    );
    final invalid = config.validationError;
    if (invalid != null) throw OrganizationException(invalid);
    _setBusy(true);
    OrganizationApiClient? client;
    try {
      client = _newClient(config);
      final response = await client.getPublic('/v1/auth/oidc/start',
          query: {'tenantId': config.tenantId});
      final uri = Uri.parse(response['authorizationUri'] as String);
      if (uri.scheme != 'https' || uri.host.isEmpty) {
        throw const OrganizationException('组织服务器返回的 OIDC 授权地址无效');
      }
      final state = response['state'];
      if (state is! String || state.isEmpty) {
        throw const OrganizationException('组织服务器未返回 OIDC state');
      }
      _pendingOidcConfig = config;
      _pendingOidcState = state;
      _pendingOidcExpiresAt = DateTime.now().toUtc().add(_pendingOidcLifetime);
      await _persistPendingOidc();
      _authorizationUri = uri;
      _error = '';
      _emit();
      return uri;
    } finally {
      client?.close();
      _setBusy(false);
    }
  }

  Future<bool> launchAuthorizationPage() async {
    final uri = _authorizationUri;
    if (uri == null) return false;
    try {
      if (kIsWeb) return false;
      if (Platform.isLinux) {
        await Process.run('xdg-open', [uri.toString()]);
      } else if (Platform.isMacOS) {
        await Process.run('open', [uri.toString()]);
      } else if (Platform.isWindows) {
        await Process.run(
            'rundll32', ['url.dll,FileProtocolHandler', uri.toString()]);
      } else {
        return false;
      }
      return true;
    } on Object {
      return false;
    }
  }

  Future<void> completeOidcRedirect(String location) async {
    final config = _pendingOidcConfig;
    if (config == null) {
      throw const OrganizationException('请先开始 OIDC 登录');
    }
    final uri = Uri.tryParse(location.trim());
    final expiresAt = _pendingOidcExpiresAt;
    if (expiresAt == null || !expiresAt.isAfter(DateTime.now().toUtc())) {
      throw const OrganizationException('OIDC 登录请求已过期，请重新开始');
    }
    if (uri == null || uri.scheme != 'archive7' || uri.host != 'auth') {
      throw const OrganizationException('请粘贴 archive7://auth/callback 回跳地址');
    }
    final parameters = {
      ...uri.queryParameters,
      ...uri.fragment.isNotEmpty
          ? Uri.splitQueryString(uri.fragment)
          : <String, String>{}
    };
    if (parameters['error'] != null) {
      throw const OrganizationException('OIDC 登录未完成');
    }
    if (_pendingOidcState == null || parameters['state'] != _pendingOidcState) {
      throw const OrganizationException('OIDC state 不匹配，请重新登录');
    }
    final OrganizationTokens tokens;
    try {
      tokens = OrganizationTokens.fromJson({
        'accessToken': parameters['accessToken'],
        'refreshToken': parameters['refreshToken'],
        'expiresAt': parameters['expiresAt'],
      });
    } on Object {
      throw const OrganizationException('OIDC 回跳缺少有效令牌');
    }
    if (parameters['tenantId'] != config.tenantId) {
      throw const OrganizationException('OIDC 回跳租户与当前配置不一致');
    }
    _setBusy(true);
    try {
      _config = config;
      _tokens = tokens;
      _pendingOidcConfig = null;
      _pendingOidcState = null;
      _pendingOidcExpiresAt = null;
      await _clearPendingOidc();
      _installClient();
      await _persistTokens();
      await _persistConfig();
      await _loadIdentity();
      _error = '';
    } finally {
      _setBusy(false);
    }
  }

  Future<void> _restorePendingOidc() async {
    final raw = _preferences.getString(pendingOidcKey);
    if (raw.isEmpty) return;
    try {
      final json = jsonDecode(raw) as Map<String, dynamic>;
      final expiresAt = DateTime.tryParse(json['expiresAt'] as String? ?? '');
      final state = json['state'] as String?;
      if (expiresAt == null ||
          !expiresAt.isAfter(DateTime.now().toUtc()) ||
          state == null ||
          state.isEmpty) {
        await _clearPendingOidc();
        return;
      }
      _pendingOidcConfig = OrganizationConfig.fromJson(
          (json['config'] as Map).cast<String, dynamic>());
      _pendingOidcState = state;
      _pendingOidcExpiresAt = expiresAt;
    } on Object {
      await _clearPendingOidc();
    }
  }

  Future<void> _persistPendingOidc() async {
    final config = _pendingOidcConfig;
    final state = _pendingOidcState;
    final expiresAt = _pendingOidcExpiresAt;
    if (config == null || state == null || expiresAt == null) return;
    await _preferences.setString(
      pendingOidcKey,
      jsonEncode({
        'config': config.toJson(),
        'state': state,
        'expiresAt': expiresAt.toUtc().toIso8601String(),
      }),
    );
    _preferences.flushNow();
  }

  Future<void> _clearPendingOidc() async {
    _pendingOidcConfig = null;
    _pendingOidcState = null;
    _pendingOidcExpiresAt = null;
    await _preferences.setString(pendingOidcKey, '');
    _preferences.flushNow();
  }

  Future<bool> refresh() {
    final existing = _refreshFlight;
    if (existing != null) return existing;
    final flight = _refresh();
    _refreshFlight = flight;
    return flight.whenComplete(() => _refreshFlight = null);
  }

  Future<bool> _refresh() async {
    final config = _config;
    final current = _tokens;
    if (config == null || current == null) return false;
    final client = _newClient(config);
    try {
      final response = await client.postPublic('/v1/auth/refresh', {
        'tenantId': config.tenantId,
        'refreshToken': current.refreshToken,
      });
      _tokens = OrganizationTokens.fromResponse(response);
      await _persistTokens();
      _emit();
      return true;
    } on Object {
      _tokens = null;
      _identity = null;
      _error = '组织会话已过期，请重新登录';
      _emit();
      return false;
    } finally {
      client.close();
    }
  }

  Future<void> _loadIdentity() async {
    final client = _client;
    if (client == null) throw const OrganizationException('组织客户端未配置');
    final response = await client.get('/v1/me');
    final identity = OrganizationIdentity.fromJson(response);
    if (_config?.tenantId != identity.tenantId) {
      throw const OrganizationException('组织身份租户不匹配');
    }
    _identity = identity;
  }

  Future<void> searchArchives(String query) async {
    if (!isLoggedIn) return;
    _setBusy(true);
    try {
      final response = await _client!.get('/v1/archives', query: {
        'q': query,
        'limit': '100',
        'offset': '0',
      });
      _archives = (response['items'] as List)
          .map((item) =>
              OrganizationArchive.fromJson(item as Map<String, dynamic>))
          .toList(growable: false);
      _error = '';
    } on OrganizationException catch (error) {
      _error = error.message;
      rethrow;
    } finally {
      _setBusy(false);
    }
  }

  Future<void> logout() async {
    final config = _config;
    final sessionId = _tokens;
    try {
      if (config != null && sessionId != null) {
        await _client?.post('/v1/auth/logout', const {});
      }
    } on Object {
      // Local credentials are removed even when the server is unreachable.
    }
    if (config != null) await _credentials.remove(config.credentialTarget);
    _tokens = null;
    _identity = null;
    _archives = const [];
    _error = '';
    await _clearPendingOidc();
    _authorizationUri = null;
    _emit();
  }

  Future<void> clearConfiguration() async {
    await logout();
    final config = _config;
    if (config != null) await _credentials.remove(config.credentialTarget);
    _config = null;
    _client?.close();
    _client = null;
    await _preferences.setString(configKey, '');
    _emit();
  }

  OrganizationApiClient _newClient(OrganizationConfig config) =>
      OrganizationApiClient(
        serverUrl: config.normalizedServerUrl,
        accessToken: () async => _tokens?.accessToken,
        refresh: refresh,
        client: _clientFactory?.call(),
      );

  void _installClient() {
    final config = _config;
    if (config == null) return;
    _client?.close();
    _client = _newClient(config);
  }

  void _applySessionResponse(Map<String, dynamic> response) {
    _tokens = OrganizationTokens.fromResponse(response);
    _identity = OrganizationIdentity.fromJson(
        response['identity'] as Map<String, dynamic>);
  }

  Future<void> _persistTokens() async {
    final config = _config;
    final tokens = _tokens;
    if (config == null || tokens == null) return;
    _persistence = await _credentials.save(
        config.credentialTarget, jsonEncode(tokens.toJson()));
  }

  Future<void> _persistConfig() async {
    final config = _config;
    if (config != null) {
      await _preferences.setString(configKey, jsonEncode(config.toJson()));
    }
  }

  void _setBusy(bool value) {
    _busy = value;
    _emit();
  }

  void _emit() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _client?.close();
    super.dispose();
  }
}
