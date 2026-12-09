import 'sync_center_state.dart';

enum SyncFailureCode {
  cancelled,
  credentialUnavailable,
  authRequired,
  permissionDenied,
  notFound,
  conflict,
  quotaExceeded,
  encryptedRepository,
  network,
  timeout,
  tls,
  sidecarMissing,
  sidecarCrashed,
  alreadyRunning,
  unsupported,
  invalidPath,
  diskSpace,
  protocol,
  unknown,
}

class SyncException implements Exception {
  const SyncException(this.code, this.message, {this.retryable = false});

  final SyncFailureCode code;
  final String message;
  final bool retryable;

  @override
  String toString() => message;
}

class SyncFolderInput {
  const SyncFolderInput({
    required this.name,
    required this.localPath,
    this.remotePath = '',
    this.remoteRepoId = '',
    this.deviceIds = const [],
  });

  final String name;
  final String localPath;
  final String remotePath;
  final String remoteRepoId;
  final List<String> deviceIds;
}

class SyncRepository {
  const SyncRepository({
    required this.id,
    required this.name,
    required this.permission,
    this.encrypted = false,
  });

  final String id;
  final String name;
  final String permission;
  bool get readOnly => permission == 'r';
  final bool encrypted;
}

abstract class SyncCredentialStore {
  Future<SyncCredentialPersistence> save(String target, String secret);
  Future<String?> read(String target);
  Future<void> remove(String target);
}

abstract class SyncBackend {
  SyncCapabilities get capabilities;

  Future<SyncCenterState> connect({String? secret});

  Future<SyncCenterState> refresh();

  Future<void> disconnect();

  Future<SyncCenterState> addDevice(String deviceId, {String? name});

  Future<SyncCenterState> acceptPendingDevice(String deviceId);

  Future<SyncCenterState> addFolder(SyncFolderInput input);

  Future<SyncCenterState> setFolderPaused(String folderId, bool paused);

  Future<void> cancelTransfer(String transferId);

  Future<SyncCenterState> resolveConflict(
    SyncConflict conflict,
    ConflictResolutionPolicy policy,
  ) async =>
      throw const SyncException(
        SyncFailureCode.unsupported,
        '当前同步后端不支持冲突裁决',
      );

  Future<List<SyncRepository>> listRepositories() async => const [];
}
