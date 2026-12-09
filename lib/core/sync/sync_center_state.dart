enum SyncMode { unconfigured, peerToPeer, seafile }

enum SyncConnectionState { disconnected, connecting, connected, error }

enum SyncItemStatus { idle, syncing, paused, offline, conflict, error }

enum SyncDirection { upload, download }

enum SyncCredentialPersistence { persistent, sessionOnly, failed }

enum ConflictResolutionPolicy {
  manual,
  keepLocal,
  keepRemote,
  newest,
  keepBoth
}

String conflictResolutionPolicyLabel(ConflictResolutionPolicy policy) =>
    switch (policy) {
      ConflictResolutionPolicy.manual => '手动处理',
      ConflictResolutionPolicy.keepLocal => '保留本地',
      ConflictResolutionPolicy.keepRemote => '保留远端',
      ConflictResolutionPolicy.newest => '保留较新版本',
      ConflictResolutionPolicy.keepBoth => '保留两者',
    };

class SyncCapabilities {
  const SyncCapabilities({
    this.devicePairing = false,
    this.folderSync = false,
    this.backgroundSync = false,
    this.pauseFolder = false,
    this.cancelTransfer = false,
    this.remoteStorage = false,
    this.conflictResolution = false,
  });

  final bool devicePairing;
  final bool folderSync;
  final bool backgroundSync;
  final bool pauseFolder;
  final bool cancelTransfer;
  final bool remoteStorage;
  final bool conflictResolution;
}

class SyncDevice {
  const SyncDevice({
    required this.id,
    required this.name,
    required this.platform,
    this.status = SyncItemStatus.offline,
    this.lastSeenAt,
    this.usedBytes = 0,
    this.totalBytes = 0,
  });

  final String id;
  final String name;
  final String platform;
  final SyncItemStatus status;
  final DateTime? lastSeenAt;
  final int usedBytes;
  final int totalBytes;
}

class SyncFolder {
  const SyncFolder({
    required this.id,
    required this.name,
    required this.localPath,
    required this.remotePath,
    this.status = SyncItemStatus.idle,
    this.paused = false,
    this.localBytes = 0,
    this.remoteBytes = 0,
    this.lastSyncedAt,
    this.conflictCount = 0,
    this.remoteRepoId = '',
    this.deviceIds = const [],
    this.error = '',
  });

  final String id;
  final String name;
  final String localPath;
  final String remotePath;
  final SyncItemStatus status;
  final bool paused;
  final int localBytes;
  final int remoteBytes;
  final DateTime? lastSyncedAt;
  final int conflictCount;
  final String remoteRepoId;
  final List<String> deviceIds;
  final String error;

  Map<String, dynamic> toConfigJson() => {
        'id': id,
        'name': name,
        'localPath': localPath,
        'remotePath': remotePath,
        'paused': paused,
        'remoteRepoId': remoteRepoId,
        'deviceIds': deviceIds,
      };

  factory SyncFolder.fromConfigJson(Map<String, dynamic> json) => SyncFolder(
        id: '${json['id'] ?? ''}',
        name: '${json['name'] ?? ''}',
        localPath: '${json['localPath'] ?? ''}',
        remotePath: '${json['remotePath'] ?? ''}',
        paused: json['paused'] == true,
        remoteRepoId: '${json['remoteRepoId'] ?? ''}',
        deviceIds: (json['deviceIds'] as List? ?? const [])
            .map((value) => '$value')
            .toList(growable: false),
        status: SyncItemStatus.offline,
      );
}

class SyncTransfer {
  const SyncTransfer({
    required this.id,
    required this.folderId,
    required this.fileName,
    required this.direction,
    this.status = SyncItemStatus.syncing,
    this.totalBytes = 0,
    this.transferredBytes = 0,
    this.bytesPerSecond = 0,
    this.aggregate = false,
  });

  final String id;
  final String folderId;
  final String fileName;
  final SyncDirection direction;
  final SyncItemStatus status;
  final int totalBytes;
  final int transferredBytes;
  final int bytesPerSecond;
  final bool aggregate;

  double get progress =>
      totalBytes <= 0 ? 0 : (transferredBytes / totalBytes).clamp(0, 1);
}

class SyncConflict {
  const SyncConflict({
    required this.id,
    required this.folderId,
    required this.path,
    required this.detectedAt,
    this.conflictPath = '',
    this.localModified,
    this.remoteModified,
  });

  final String id;
  final String folderId;
  final String path;
  final DateTime detectedAt;
  final String conflictPath;
  final DateTime? localModified;
  final DateTime? remoteModified;
}

class SyncStorageSummary {
  const SyncStorageSummary({
    this.localTotalBytes = 0,
    this.localUsedBytes = 0,
    this.cacheBytes = 0,
    this.remoteQuotaBytes,
    this.remoteUsedBytes,
  });

  final int localTotalBytes;
  final int localUsedBytes;
  final int cacheBytes;
  final int? remoteQuotaBytes;
  final int? remoteUsedBytes;

  int get localFreeBytes =>
      localTotalBytes <= localUsedBytes ? 0 : localTotalBytes - localUsedBytes;
}

class SyncCenterState {
  const SyncCenterState({
    this.mode = SyncMode.unconfigured,
    this.connection = SyncConnectionState.disconnected,
    this.deviceName = '本机',
    this.serverUrl = '',
    this.username = '',
    this.devices = const [],
    this.folders = const [],
    this.transfers = const [],
    this.conflicts = const [],
    this.storage = const SyncStorageSummary(),
    this.lastSyncedAt,
    this.localDeviceId = '',
    this.pendingDevices = const [],
    this.pendingFolders = const [],
    this.capabilities = const SyncCapabilities(),
    this.lastError = '',
    this.credentialPersistence,
    this.autoConflictPolicy = ConflictResolutionPolicy.manual,
  });

  final SyncMode mode;
  final SyncConnectionState connection;
  final String deviceName;
  final String serverUrl;
  final String username;
  final List<SyncDevice> devices;
  final List<SyncFolder> folders;
  final List<SyncTransfer> transfers;
  final List<SyncConflict> conflicts;
  final SyncStorageSummary storage;
  final DateTime? lastSyncedAt;
  final String localDeviceId;
  final List<SyncDevice> pendingDevices;
  final List<SyncFolder> pendingFolders;
  final SyncCapabilities capabilities;
  final String lastError;
  final SyncCredentialPersistence? credentialPersistence;
  final ConflictResolutionPolicy autoConflictPolicy;

  bool get configured => mode != SyncMode.unconfigured;
  bool get connected => connection == SyncConnectionState.connected;
  bool get busy => connection == SyncConnectionState.connecting;

  String get modeLabel => switch (mode) {
        SyncMode.unconfigured => '未选择',
        SyncMode.peerToPeer => '无服务器 P2P',
        SyncMode.seafile => 'Seafile 服务器',
      };

  String get connectionLabel => switch (connection) {
        SyncConnectionState.disconnected => '未连接',
        SyncConnectionState.connecting => '连接中',
        SyncConnectionState.connected => '已连接',
        SyncConnectionState.error => '连接异常',
      };

  SyncCenterState copyWith({
    SyncMode? mode,
    SyncConnectionState? connection,
    String? deviceName,
    String? serverUrl,
    String? username,
    List<SyncDevice>? devices,
    List<SyncFolder>? folders,
    List<SyncTransfer>? transfers,
    List<SyncConflict>? conflicts,
    SyncStorageSummary? storage,
    DateTime? lastSyncedAt,
    bool clearLastSyncedAt = false,
    String? localDeviceId,
    List<SyncDevice>? pendingDevices,
    List<SyncFolder>? pendingFolders,
    SyncCapabilities? capabilities,
    String? lastError,
    bool clearLastError = false,
    SyncCredentialPersistence? credentialPersistence,
    ConflictResolutionPolicy? autoConflictPolicy,
  }) =>
      SyncCenterState(
        mode: mode ?? this.mode,
        connection: connection ?? this.connection,
        deviceName: deviceName ?? this.deviceName,
        serverUrl: serverUrl ?? this.serverUrl,
        username: username ?? this.username,
        devices: devices ?? this.devices,
        folders: folders ?? this.folders,
        transfers: transfers ?? this.transfers,
        conflicts: conflicts ?? this.conflicts,
        storage: storage ?? this.storage,
        lastSyncedAt:
            clearLastSyncedAt ? null : (lastSyncedAt ?? this.lastSyncedAt),
        localDeviceId: localDeviceId ?? this.localDeviceId,
        pendingDevices: pendingDevices ?? this.pendingDevices,
        pendingFolders: pendingFolders ?? this.pendingFolders,
        capabilities: capabilities ?? this.capabilities,
        lastError: clearLastError ? '' : (lastError ?? this.lastError),
        credentialPersistence:
            credentialPersistence ?? this.credentialPersistence,
        autoConflictPolicy: autoConflictPolicy ?? this.autoConflictPolicy,
      );

  Map<String, dynamic> toJson() => {
        'schemaVersion': 2,
        'mode': mode.name,
        'deviceName': deviceName,
        'serverUrl': mode == SyncMode.seafile ? serverUrl : '',
        'username': username,
        'folders': folders.map((folder) => folder.toConfigJson()).toList(),
        'lastSyncedAt': lastSyncedAt?.toIso8601String(),
        'autoConflictPolicy': autoConflictPolicy.name,
      };

  factory SyncCenterState.fromJson(Map<String, dynamic> json) {
    DateTime? parseDate(String? raw) =>
        raw == null || raw.isEmpty ? null : DateTime.tryParse(raw);
    final folders = (json['folders'] as List? ?? const [])
        .whereType<Map>()
        .map((value) =>
            SyncFolder.fromConfigJson(Map<String, dynamic>.from(value)))
        .where((folder) =>
            folder.id.isNotEmpty &&
            folder.localPath.isNotEmpty &&
            folder.name.isNotEmpty)
        .toList(growable: false);
    return SyncCenterState(
      mode: SyncMode.values.firstWhere(
        (value) => value.name == json['mode'],
        orElse: () => SyncMode.unconfigured,
      ),
      connection: SyncConnectionState.disconnected,
      deviceName: '${json['deviceName'] ?? '本机'}',
      serverUrl: '${json['serverUrl'] ?? ''}',
      username: '${json['username'] ?? ''}',
      folders: folders,
      lastSyncedAt: parseDate(json['lastSyncedAt']?.toString()),
      autoConflictPolicy: ConflictResolutionPolicy.values.firstWhere(
        (value) => value.name == json['autoConflictPolicy'],
        orElse: () => ConflictResolutionPolicy.manual,
      ),
    );
  }
}
