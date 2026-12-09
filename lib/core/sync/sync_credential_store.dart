import '../vault/vault_service.dart';
import 'sync_backend.dart';
import 'sync_center_state.dart';

abstract class SyncVaultGateway {
  bool get available;
  Future<bool> save(String target, String secret, {String? note});
  Future<String?> lookup(String target);
  Future<bool> remove(String target);
}

class SystemSyncVaultGateway implements SyncVaultGateway {
  const SystemSyncVaultGateway();

  final VaultService _vault = const VaultService();

  @override
  bool get available => VaultService.isAvailable;

  @override
  Future<bool> save(String target, String secret, {String? note}) =>
      _vault.save(target, secret, note: note ?? '');

  @override
  Future<String?> lookup(String target) => _vault.lookup(target);

  @override
  Future<bool> remove(String target) => _vault.remove(target);
}

class SecureSyncCredentialStore implements SyncCredentialStore {
  SecureSyncCredentialStore({
    SyncVaultGateway vault = const SystemSyncVaultGateway(),
    bool persistent = true,
  })  : _vault = vault,
        _persistent = persistent;

  final SyncVaultGateway _vault;
  final bool _persistent;
  final Map<String, String> _session = {};

  @override
  Future<SyncCredentialPersistence> save(String target, String secret) async {
    if (secret.isEmpty) return SyncCredentialPersistence.failed;
    _session[target] = secret;
    if (!_persistent || !_vault.available) {
      return SyncCredentialPersistence.sessionOnly;
    }
    final saved = await _vault.save(target, secret, note: 'ARCHIVE 7 同步凭据');
    if (!saved || await _vault.lookup(target) != secret) {
      return SyncCredentialPersistence.sessionOnly;
    }
    return SyncCredentialPersistence.persistent;
  }

  @override
  Future<String?> read(String target) async {
    if (_persistent && _vault.available) {
      final stored = await _vault.lookup(target);
      if (stored != null && stored.isNotEmpty) return stored;
    }
    return _session[target];
  }

  @override
  Future<void> remove(String target) async {
    _session.remove(target);
    if (_persistent && _vault.available) {
      await _vault.remove(target);
    }
  }
}
