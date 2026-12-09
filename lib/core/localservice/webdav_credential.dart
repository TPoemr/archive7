import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '../platform/private_path.dart';
import '../state/app_paths.dart';
import '../vault/vault_service.dart';

/// 嵌入式 WebDAV 的凭据来源与存储方式。
enum WebDavCredentialStore {
  /// 系统密钥环（Linux secret-tool / macOS Keychain）。
  keyring,

  /// 用户数据目录下权限 0600 的文件（密钥环不可用时的降级）。
  restrictedFile,
}

/// 一个 WebDAV 凭据。
class WebDavCredential {
  const WebDavCredential({
    required this.user,
    required this.password,
    required this.store,
  });

  static const defaultUser = 'admin';

  final String user;
  final String password;
  final WebDavCredentialStore store;

  bool get isFromKeyring => store == WebDavCredentialStore.keyring;
}

/// WebDAV 凭据服务。
///
/// 安全模型：
/// - 口令首次启动时用 [Random.secure] 生成 32 字节（base64url，43 字符），
///   不再是编译进代码的固定弱口令；
/// - 优先存入系统密钥环；密钥环不可用时降级到 0600 文件并如实标注；
/// - **绝不**写入 settings.json 或任何通用配置；
/// - 轮换口令后旧口令立即失效（写入新值覆盖旧键）。
class WebDavCredentialService {
  WebDavCredentialService({
    VaultService? vault,
    String? dataDir,
  })  : _vault = vault ?? const VaultService(),
        _dataDir = dataDir;

  final VaultService _vault;
  final String? _dataDir;

  static const _keyringTarget = 'a7.localservice.webdav.password';

  String get _dir => _dataDir ?? AppPaths.ensureDataDir();

  String get _file => '$_dir/secrets/webdav.pass';

  /// 读取现有凭据；不存在时生成并保存新凭据。
  Future<WebDavCredential> ensureCredential() async {
    final existing = await readCredential();
    if (existing != null) return existing;
    return rotateCredential();
  }

  /// 读取已保存的口令；无密钥环且无文件时返回 null。
  Future<WebDavCredential?> readCredential() async {
    if (VaultService.isAvailable) {
      final fromKeyring = await _vault.lookup(_keyringTarget);
      if (fromKeyring != null && fromKeyring.isNotEmpty) {
        return WebDavCredential(
          user: WebDavCredential.defaultUser,
          password: fromKeyring,
          store: WebDavCredentialStore.keyring,
        );
      }
    }
    final file = File(_file);
    if (await file.exists()) {
      try {
        final raw = (await file.readAsString()).trim();
        if (raw.isNotEmpty) {
          return WebDavCredential(
            user: WebDavCredential.defaultUser,
            password: raw,
            store: WebDavCredentialStore.restrictedFile,
          );
        }
      } catch (_) {}
    }
    return null;
  }

  /// 生成并保存新口令，覆盖旧值。
  Future<WebDavCredential> rotateCredential() async {
    final password = _generate();
    var savedToKeyring = false;
    if (VaultService.isAvailable) {
      savedToKeyring = await _vault.save(_keyringTarget, password);
    }
    if (!savedToKeyring) {
      await _writeRestrictedFile(password);
    }
    return WebDavCredential(
      user: WebDavCredential.defaultUser,
      password: password,
      store: savedToKeyring
          ? WebDavCredentialStore.keyring
          : WebDavCredentialStore.restrictedFile,
    );
  }

  /// 凭据存储说明，供 UI 如实展示。
  String describeStore(WebDavCredentialStore store) => switch (store) {
        WebDavCredentialStore.keyring => '已存入系统密钥环',
        WebDavCredentialStore.restrictedFile => Platform.isWindows
            ? '密钥环不可用，口令以仅当前用户可读的 ACL 存于 $_file'
            : '密钥环不可用，口令以 0600 权限存于 $_file',
      };

  static String _generate() {
    final bytes = List<int>.generate(32, (_) => Random.secure().nextInt(256));
    return base64Url.encode(bytes).replaceAll('=', '');
  }

  Future<void> _writeRestrictedFile(String password) async {
    final dir = Directory('$_dir/secrets');
    if (!await dir.exists()) await dir.create(recursive: true);
    final file = File(_file);
    await file.writeAsString(password);
    // 降级存储的口令必须只有当前用户可读；失败时删除文件，
    // 避免留下一个权限过宽、可被同机其它用户读取的凭据文件。
    try {
      await protectPrivatePath(dir);
      await protectPrivatePath(file);
    } on FileSystemException {
      await file.delete();
      rethrow;
    }
  }
}
