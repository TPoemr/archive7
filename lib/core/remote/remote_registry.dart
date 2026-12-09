import 'package:http/http.dart' as http;

import '../state/preferences_service.dart';
import '../vault/vault_service.dart';
import 'google_drive_storage.dart';
import 'models.dart';
import 'nextcloud_storage.dart';
import 'oauth.dart';
import 'one_drive_storage.dart';
import 'remote_storage.dart';
import 's3_storage.dart';
import 'smb_storage.dart';
import 'webdav_storage.dart';

/// 凭据存取：系统密钥环优先，不可用时仅保留在本次会话内存。
///
/// 绝不把凭据写进 PreferencesService 的 JSON 文件。
class RemoteCredentialStore {
  RemoteCredentialStore({VaultService? vault, bool? persistent})
      : _vault = vault ?? const VaultService(),
        _persistentOverride = persistent;

  final VaultService _vault;
  final bool? _persistentOverride;
  final Map<String, String> _session = {};

  /// 是否可跨重启保存凭据。测试可显式关闭，避免触碰真实密钥环。
  bool get persistent => _persistentOverride ?? VaultService.isAvailable;

  Future<void> save(String target, String value) async {
    _session[target] = value;
    if (persistent) await _vault.save(target, value);
  }

  Future<String?> read(String target) async {
    if (persistent) {
      final stored = await _vault.lookup(target);
      if (stored != null && stored.isNotEmpty) return stored;
    }
    return _session[target];
  }

  Future<void> remove(String target) async {
    _session.remove(target);
    if (persistent) await _vault.remove(target);
  }

  /// 测试用：清空会话内存，不影响真实密钥环。
  void clearSession() => _session.clear();
}

/// 自建服务器注册表：配置存 PreferencesService，凭据存系统密钥环。
class RemoteRegistry {
  RemoteRegistry({
    PreferencesService? prefs,
    RemoteCredentialStore? credentials,
    http.Client? client,
  })  : prefs = prefs ?? PreferencesService.memory(),
        credentials = credentials ?? RemoteCredentialStore(),
        _client = client;

  static const kServers = 'a7.remote.servers';

  final PreferencesService prefs;
  final RemoteCredentialStore credentials;
  final http.Client? _client;

  List<RemoteServerConfig> get servers => prefs
      .getMapList(kServers)
      .map(RemoteServerConfig.fromMap)
      .whereType<RemoteServerConfig>()
      .toList(growable: false);

  RemoteServerConfig? find(String id) {
    for (final s in servers) {
      if (s.id == id) return s;
    }
    return null;
  }

  /// 保存配置与凭据。
  ///
  /// 凭据分流规则（都不进配置 JSON）：
  /// - WebDAV / Nextcloud / SMB 密码 → `remote:<id>`
  /// - S3 AccessKey / SecretKey → `remote:<id>:ak` / `:sk`
  /// - OAuth 令牌包 → `remote:<id>:oauth`（含 refresh token，必须进密钥环）
  /// - OAuth 客户端密钥 → `remote:<id>:secret`
  Future<void> save(
    RemoteServerConfig config, {
    String? secret,
    String? accessKey,
    String? secretKey,
    OAuthTokens? tokens,
    String? clientSecret,
  }) async {
    final list = servers.where((s) => s.id != config.id).toList()
      ..add(config);
    await prefs.setMapList(kServers, list.map((e) => e.toMap()).toList());
    if (secret != null) {
      await credentials.save(config.credentialTarget, secret);
    }
    if (accessKey != null) {
      await credentials.save('${config.credentialTarget}:ak', accessKey);
    }
    if (secretKey != null) {
      await credentials.save('${config.credentialTarget}:sk', secretKey);
    }
    if (tokens != null) {
      await credentials.save('${config.credentialTarget}:oauth', tokens.encode());
    }
    if (clientSecret != null) {
      await credentials.save('${config.credentialTarget}:secret', clientSecret);
    }
  }

  /// 读取已保存的 OAuth 令牌（可能为 null，表示尚未授权）。
  Future<OAuthTokens?> readTokens(String id) async {
    final raw = await credentials.read('remote:$id:oauth');
    return OAuthTokens.decode(raw);
  }

  Future<void> remove(String id) async {
    final config = find(id);
    if (config != null) {
      await credentials.remove(config.credentialTarget);
      for (final suffix in [':ak', ':sk', ':oauth', ':secret']) {
        await credentials.remove('${config.credentialTarget}$suffix');
      }
    }
    await prefs.setMapList(
      kServers,
      servers.where((s) => s.id != id).map((e) => e.toMap()).toList(),
    );
  }

  /// 创建后端实例并注入凭据。找不到配置或凭据缺失时返回 null/抛出明确错误。
  Future<RemoteStorage> create(String id) async {
    final config = find(id);
    if (config == null) {
      throw ArgumentError('自建服务器配置不存在：$id');
    }
    switch (config.kind) {
      case RemoteKind.webdav:
        final storage = WebDavStorage(config, client: _client);
        storage.setCredential(
          await credentials.read(config.credentialTarget) ?? '',
        );
        return storage;
      case RemoteKind.nextcloud:
        final storage = NextcloudStorage(config, client: _client);
        storage.setCredential(
          await credentials.read(config.credentialTarget) ?? '',
        );
        return storage;
      case RemoteKind.s3:
        final storage = S3Storage(config, client: _client);
        storage.setCredential(
          accessKey: await credentials.read('${config.credentialTarget}:ak') ?? '',
          secretKey: await credentials.read('${config.credentialTarget}:sk') ?? '',
        );
        return storage;
      case RemoteKind.smb:
        final storage = SmbStorage(config);
        storage.setCredential(
          await credentials.read(config.credentialTarget) ?? '',
        );
        return storage;
      case RemoteKind.oneDrive:
        final storage = OneDriveStorage(config, client: _client);
        storage.setTokens(await readTokens(id));
        storage.setClientSecret(
          await credentials.read('${config.credentialTarget}:secret') ?? '',
        );
        return storage;
      case RemoteKind.googleDrive:
        final storage = GoogleDriveStorage(config, client: _client);
        storage.setTokens(await readTokens(id));
        storage.setClientSecret(
          await credentials.read('${config.credentialTarget}:secret') ?? '',
        );
        return storage;
    }
  }
}
