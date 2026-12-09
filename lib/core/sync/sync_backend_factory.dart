import 'package:flutter/foundation.dart';

import 'seafile/seafile_backend.dart';
import 'syncthing/syncthing_backend.dart';
import 'sync_backend.dart';
import 'sync_center_state.dart';
import 'sync_credential_store.dart';

SyncBackend createSyncBackend(
  SyncCenterState config,
  SecureSyncCredentialStore credentials, {
  void Function(SyncCenterState state)? onStateChanged,
}) {
  if (kIsWeb) {
    throw const SyncException(
      SyncFailureCode.unsupported,
      'Web 端不提供本地文件夹同步，请使用桌面客户端',
    );
  }
  return switch (config.mode) {
    SyncMode.peerToPeer => SyncthingBackend(
        credentials: credentials,
        localDeviceName: config.deviceName,
      ),
    SyncMode.seafile => SeafileBackend(
        config,
        credentials,
        onStateChanged: onStateChanged,
      ),
    SyncMode.unconfigured => throw const SyncException(
        SyncFailureCode.unsupported,
        '请先选择同步模式',
      ),
  };
}
