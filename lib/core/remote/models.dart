// 自建服务器接入的数据模型。
//
// 设计原则：
// - 配置里绝不保存凭据，密码/密钥只存系统密钥环（见 VaultService）。
// - 结果类型沿用项目的 ArchiveQuery 风格：失败时给出明确原因，不把失败
//   伪装成空结果——「目录为空」与「连接失败」必须可区分。
// - 能力先协商再使用：不同服务端支持的操作不同，UI 只显示真实可用的功能。

/// 自建服务器协议类型。
enum RemoteKind {
  webdav,
  s3,
  nextcloud,
  smb,
  oneDrive,
  googleDrive;

  String get label => switch (this) {
        RemoteKind.webdav => 'WebDAV',
        RemoteKind.s3 => 'S3 兼容',
        RemoteKind.nextcloud => 'Nextcloud',
        RemoteKind.smb => 'SMB / 共享文件夹',
        RemoteKind.oneDrive => 'OneDrive',
        RemoteKind.googleDrive => 'Google Drive',
      };

  /// 是否走 OAuth2（凭据是 access/refresh token 而非密码）。
  bool get isOAuth => this == RemoteKind.oneDrive || this == RemoteKind.googleDrive;

  /// 是否由本机命令行工具（而非 HTTP）驱动。
  bool get isCommandLine => this == RemoteKind.smb;

  static RemoteKind from(String raw) => switch (raw.toLowerCase()) {
        's3' || 's3兼容' => RemoteKind.s3,
        'nextcloud' => RemoteKind.nextcloud,
        'smb' || 'cifs' => RemoteKind.smb,
        'onedrive' || 'one_drive' => RemoteKind.oneDrive,
        'googledrive' || 'google_drive' || 'gdrive' => RemoteKind.googleDrive,
        _ => RemoteKind.webdav,
      };
}

/// 一条自建服务器配置（不含凭据）。
class RemoteServerConfig {
  const RemoteServerConfig({
    required this.id,
    required this.name,
    required this.kind,
    required this.baseUrl,
    this.username = '',
    this.bucket = '',
    this.region = 'us-east-1',
    this.remoteDir = '/archive7',
    this.allowInsecure = false,
    this.smbShare = '',
    this.smbDomain = '',
    this.oauthClientId = '',
    this.oauthTenant = 'common',
    this.oauthRedirectUri = '',
  });

  /// 本地生成的稳定标识（用于密钥环 target 与配置索引）。
  final String id;
  final String name;
  final RemoteKind kind;

  /// WebDAV / Nextcloud 的服务根地址；S3 的 endpoint（含 http(s) 与端口）。
  final String baseUrl;

  /// WebDAV 用户名 / S3 AccessKeyId / Nextcloud 用户名。
  final String username;

  /// S3 存储桶（path-style 与 virtual-host 均支持）。
  final String bucket;

  /// S3 区域。
  final String region;

  /// 上传的根目录（S3 为 key 前缀）。
  final String remoteDir;

  /// 是否允许自签名证书。默认关闭；开启时必须由用户显式确认。
  final bool allowInsecure;

  /// SMB 共享名（`\\\\host\\share` 中的 share 部分）。baseUrl 只填 `smb://host`。
  final String smbShare;

  /// SMB 域/工作组，可选。
  final String smbDomain;

  /// OAuth2 客户端 ID（OneDrive / Google Drive）。不是机密，可随配置落盘。
  ///
  /// 客户端密钥与 refresh token 一律只进系统密钥环。
  final String oauthClientId;

  /// OneDrive 租户（`common` / `organizations` / 具体 tenant id）。
  final String oauthTenant;

  /// OAuth2 重定向地址；为空时使用内置回环地址。
  final String oauthRedirectUri;

  /// 配置是否足以建立连接。
  ///
  /// 不同协议对地址的合法形式不同，统一按 `scheme://authority` 校验：
  /// - HTTP 系（WebDAV / Nextcloud / S3）只接受 http/https；
  /// - SMB 接受 `smb://host`，且必须填共享名；
  /// - OAuth 系（OneDrive / Google Drive）地址固定，只要求客户端 ID。
  String? get validationError {
    if (id.isEmpty) return '配置缺少标识';
    if (name.isEmpty) return '请填写名称';
    switch (kind) {
      case RemoteKind.oneDrive:
        if (oauthClientId.trim().isEmpty) return 'OneDrive 需要 OAuth 客户端 ID';
        return null;
      case RemoteKind.googleDrive:
        if (oauthClientId.trim().isEmpty) return 'Google Drive 需要 OAuth 客户端 ID';
        return null;
      case RemoteKind.smb:
        final uri = Uri.tryParse(baseUrl.trim());
        if (uri == null || !uri.hasAuthority) {
          return 'SMB 地址应形如 smb://主机或IP';
        }
        if (smbShare.trim().isEmpty) return '请填写共享名（如 share）';
        return null;
      case RemoteKind.webdav:
      case RemoteKind.nextcloud:
      case RemoteKind.s3:
        final uri = Uri.tryParse(baseUrl.trim());
        if (uri == null || !uri.hasScheme || !uri.hasAuthority) {
          return '请填写完整地址（含 http:// 或 https://）';
        }
        if (uri.scheme != 'https' && uri.scheme != 'http') {
          return '地址必须以 http:// 或 https:// 开头';
        }
        return null;
    }
  }

  bool get isValid => validationError == null;

  String get credentialTarget => 'remote:$id';

  Map<String, String> toMap() => {
        'id': id,
        'name': name,
        'kind': kind.name,
        'baseUrl': baseUrl,
        'username': username,
        'bucket': bucket,
        'region': region,
        'remoteDir': remoteDir,
        'allowInsecure': allowInsecure ? '1' : '0',
        if (smbShare.isNotEmpty) 'smbShare': smbShare,
        if (smbDomain.isNotEmpty) 'smbDomain': smbDomain,
        if (oauthClientId.isNotEmpty) 'oauthClientId': oauthClientId,
        if (oauthTenant.isNotEmpty) 'oauthTenant': oauthTenant,
        if (oauthRedirectUri.isNotEmpty) 'oauthRedirectUri': oauthRedirectUri,
      };

  static RemoteServerConfig? fromMap(Map<String, String> m) {
    final id = m['id']?.trim() ?? '';
    final baseUrl = m['baseUrl']?.trim() ?? '';
    if (id.isEmpty) return null;
    final kind = RemoteKind.from(m['kind'] ?? 'webdav');
    // OAuth 系不需要用户填地址，缺省即用官方端点。
    if (baseUrl.isEmpty && !kind.isOAuth) return null;
    final dir = m['remoteDir']?.trim() ?? '/archive7';
    return RemoteServerConfig(
      id: id,
      name: m['name']?.trim().isEmpty ?? true ? baseUrl : m['name']!.trim(),
      kind: kind,
      baseUrl: baseUrl,
      username: m['username'] ?? '',
      bucket: m['bucket'] ?? '',
      region: m['region']?.trim().isEmpty ?? true ? 'us-east-1' : m['region']!,
      remoteDir: dir.startsWith('/') ? dir : '/$dir',
      allowInsecure: m['allowInsecure'] == '1',
      smbShare: m['smbShare'] ?? '',
      smbDomain: m['smbDomain'] ?? '',
      oauthClientId: m['oauthClientId'] ?? '',
      oauthTenant: m['oauthTenant']?.trim().isEmpty ?? true
          ? 'common'
          : m['oauthTenant']!,
      oauthRedirectUri: m['oauthRedirectUri'] ?? '',
    );
  }

  RemoteServerConfig copyWith({
    String? name,
    RemoteKind? kind,
    String? baseUrl,
    String? username,
    String? bucket,
    String? region,
    String? remoteDir,
    bool? allowInsecure,
    String? smbShare,
    String? smbDomain,
    String? oauthClientId,
    String? oauthTenant,
    String? oauthRedirectUri,
  }) =>
      RemoteServerConfig(
        id: id,
        name: name ?? this.name,
        kind: kind ?? this.kind,
        baseUrl: baseUrl ?? this.baseUrl,
        username: username ?? this.username,
        bucket: bucket ?? this.bucket,
        region: region ?? this.region,
        remoteDir: remoteDir ?? this.remoteDir,
        allowInsecure: allowInsecure ?? this.allowInsecure,
        smbShare: smbShare ?? this.smbShare,
        smbDomain: smbDomain ?? this.smbDomain,
        oauthClientId: oauthClientId ?? this.oauthClientId,
        oauthTenant: oauthTenant ?? this.oauthTenant,
        oauthRedirectUri: oauthRedirectUri ?? this.oauthRedirectUri,
      );
}

/// 远端条目。
class RemoteEntry {
  const RemoteEntry({
    required this.name,
    required this.path,
    this.size = 0,
    this.modified,
    this.isDirectory = false,
  });

  final String name;
  final String path;
  final int size;
  final DateTime? modified;
  final bool isDirectory;
}

/// 服务端真实支持的能力。
class RemoteCapabilities {
  const RemoteCapabilities({
    this.canList = true,
    this.canUpload = true,
    this.canDownload = true,
    this.canDelete = false,
    this.canMkdir = true,
    this.canShare = false,
    this.shareMode = '',
    this.canMove = false,
    this.maxUploadBytes = 0,
    this.backendLabel = '',
  });

  final bool canList;
  final bool canUpload;
  final bool canDownload;
  final bool canDelete;
  final bool canMkdir;
  final bool canShare;

  /// `presigned` / `ocs` / `webdav` / `graph` / `gdrive` / 空。
  final String shareMode;

  /// 是否支持服务端重命名/移动（SMB 与 Graph 支持，WebDAV 部分支持）。
  final bool canMove;

  /// 单次上传上限（字节）；0 表示未声明。
  final int maxUploadBytes;

  /// 后端自描述（如 `smbclient 4.25.1`），供 UI 与诊断信息展示。
  final String backendLabel;
}

/// 分享结果。只有服务端真实返回链接时才有 [url]。
class RemoteShare {
  const RemoteShare({
    required this.url,
    this.kind = 'link',
    this.expiresAt,
    this.note = '',
  });

  final String url;
  final String kind;
  final DateTime? expiresAt;
  final String note;
}

/// 带失败原因的通用查询结果。
class RemoteQuery<T> {
  const RemoteQuery.ok(this.data) : error = null;
  const RemoteQuery.fail(this.data, this.error);

  final T data;
  final String? error;

  bool get ok => error == null;
  bool get failed => error != null;
}
