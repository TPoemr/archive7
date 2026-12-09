/// 非 Linux 平台的应用内安装器占位。
///
/// 不伪造成功：桌面发行包与 HAP 都应该走系统安装渠道。
class UpdateInstallResult {
  const UpdateInstallResult({
    required this.ok,
    required this.message,
    this.backupPath = '',
    this.completionMarker = '',
    this.needsRestart = false,
  });

  final bool ok;
  final String message;
  final String backupPath;
  final String completionMarker;
  final bool needsRestart;
}

class UpdateInstaller {
  const UpdateInstaller({String? installRoot});

  static String? discoverInstallRoot() => null;

  Future<UpdateInstallResult> installTarGz(
    String archivePath, {
    String versionLabel = '',
  }) async {
    return const UpdateInstallResult(
      ok: false,
      message: '当前平台不支持应用内安装替换，请使用系统发行渠道',
    );
  }

  Future<UpdateInstallResult> installZip(
    String archivePath, {
    String versionLabel = '',
  }) async {
    return const UpdateInstallResult(
      ok: false,
      message: '当前平台不支持应用内安装替换，请使用系统发行渠道',
    );
  }

  Future<UpdateInstallResult> rollback(String backupPath) async {
    return const UpdateInstallResult(
      ok: false,
      message: '当前平台不支持应用内回滚',
    );
  }
}
