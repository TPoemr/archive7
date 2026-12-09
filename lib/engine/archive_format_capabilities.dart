/// 格式能力矩阵。
///
/// “可读取”不等于“可编辑”。这里描述的是重建/原位编辑能力，
/// UI 与后端共用同一份声明，避免界面允许了后端实际做不到的操作。
class ArchiveFormatCapabilities {
  static const Set<String> archiveExtensions = {
    '7z',
    'zip',
    'rar',
    'tar',
    'gz',
    'gzip',
    'tgz',
    'bz2',
    'bzip2',
    'tbz2',
    'xz',
    'txz',
    'zst',
    'zstd',
    'tzst',
    'lzma',
    'iso',
    'cab',
    'wim',
    'swm',
    'esd',
    'cpio',
    'arj',
    'lzh',
    'lha',
    'rpm',
    'deb',
    'z',
  };

  /// 使用统一格式表判断归档，避免统计、预览和文件表各自维护扩展名。
  static bool isArchiveExtension(String raw) =>
      archiveExtensions.contains(raw.toLowerCase());

  static bool isArchivePath(String path) {
    final lower = path.toLowerCase();
    for (final compound in const [
      'tar.gz',
      'tar.bz2',
      'tar.xz',
      'tar.zst',
      'tar.zstd',
    ]) {
      if (lower.endsWith('.$compound')) return true;
    }
    final slash = lower.lastIndexOf('/');
    final backslash = lower.lastIndexOf('\\');
    final dot = lower.lastIndexOf('.');
    if (dot <= slash || dot <= backslash) return false;
    return isArchiveExtension(lower.substring(dot + 1));
  }

  final String extension;
  final bool canRead;
  final bool canCreate;
  final bool canEdit;
  final bool canAdd;
  final bool canDelete;
  final bool canRename;
  final bool preservesUntouchedMetadata;
  final bool encryptContent;
  final bool encryptNames;
  final bool volumes;
  final bool recoveryRecord;
  final String editStrategy;
  final String? requiredTool;
  final bool canReplacePayload;
  final bool canMount;
  final String metadataNote;

  const ArchiveFormatCapabilities({
    required this.extension,
    required this.canRead,
    required this.canCreate,
    required this.canEdit,
    required this.canAdd,
    required this.canDelete,
    required this.canRename,
    required this.preservesUntouchedMetadata,
    required this.encryptContent,
    required this.encryptNames,
    required this.volumes,
    required this.recoveryRecord,
    required this.editStrategy,
    this.requiredTool,
    this.canReplacePayload = false,
    this.canMount = false,
    this.metadataNote = '',
  });

  static ArchiveFormatCapabilities forPath(String archivePath) {
    final lower = archivePath.toLowerCase();
    if (lower.endsWith('.tar.gz') || lower.endsWith('.tgz')) {
      return const ArchiveFormatCapabilities(
        extension: 'tar.gz',
        canRead: true,
        canCreate: true,
        canEdit: true,
        canAdd: true,
        canDelete: true,
        canRename: true,
        preservesUntouchedMetadata: true,
        encryptContent: false,
        encryptNames: false,
        volumes: false,
        recoveryRecord: false,
        editStrategy: 'bsdtar 解包/重建，保留 POSIX 元数据',
        requiredTool: 'bsdtar',
        metadataNote: '保留权限、时间、ACL、xattr 和硬链接',
      );
    }
    if (lower.endsWith('.tar.bz2') || lower.endsWith('.tbz2')) {
      return const ArchiveFormatCapabilities(
        extension: 'tar.bz2',
        canRead: true,
        canCreate: true,
        canEdit: true,
        canAdd: true,
        canDelete: true,
        canRename: true,
        preservesUntouchedMetadata: true,
        encryptContent: false,
        encryptNames: false,
        volumes: false,
        recoveryRecord: false,
        editStrategy: 'bsdtar 解包/重建，保留 POSIX 元数据',
        requiredTool: 'bsdtar',
        metadataNote: '保留权限、时间、ACL、xattr 和硬链接',
      );
    }
    if (lower.endsWith('.tar.xz') || lower.endsWith('.txz')) {
      return const ArchiveFormatCapabilities(
        extension: 'tar.xz',
        canRead: true,
        canCreate: true,
        canEdit: true,
        canAdd: true,
        canDelete: true,
        canRename: true,
        preservesUntouchedMetadata: true,
        encryptContent: false,
        encryptNames: false,
        volumes: false,
        recoveryRecord: false,
        editStrategy: 'bsdtar 解包/重建，保留 POSIX 元数据',
        requiredTool: 'bsdtar',
        metadataNote: '保留权限、时间、ACL、xattr 和硬链接',
      );
    }
    if (lower.endsWith('.tar.zst') || lower.endsWith('.tar.zstd')) {
      return const ArchiveFormatCapabilities(
        extension: 'tar.zst',
        canRead: true,
        canCreate: true,
        canEdit: true,
        canAdd: true,
        canDelete: true,
        canRename: true,
        preservesUntouchedMetadata: true,
        encryptContent: false,
        encryptNames: false,
        volumes: false,
        recoveryRecord: false,
        editStrategy: 'bsdtar 解包并以 zstd 重建 TAR，保留 POSIX 元数据',
        requiredTool: 'bsdtar',
        metadataNote: '保留权限、时间、ACL、xattr 和硬链接',
      );
    }
    final dot = lower.lastIndexOf('.');
    return forExtension(dot >= 0 ? lower.substring(dot + 1) : '');
  }

  static ArchiveFormatCapabilities forExtension(String raw) {
    final ext = raw.toLowerCase();
    if (const {
      'tar.gz',
      'tgz',
      'tar.bz2',
      'tbz2',
      'tar.xz',
      'txz',
      'tar.zst',
      'tar.zstd',
    }.contains(ext)) {
      return forPath('/archive.$ext');
    }
    switch (ext) {
      case '7z':
        return const ArchiveFormatCapabilities(
          extension: '7z',
          canRead: true,
          canCreate: true,
          canEdit: true,
          canAdd: true,
          canDelete: true,
          canRename: true,
          preservesUntouchedMetadata: true,
          encryptContent: true,
          encryptNames: true,
          volumes: true,
          recoveryRecord: true,
          editStrategy: '7-Zip 原位更新工作副本，保留未修改条目元数据',
          metadataNote: '未修改条目的时间与权限保留；7z 格式不支持 ACL/xattr',
        );
      case 'zip':
        return const ArchiveFormatCapabilities(
          extension: 'zip',
          canRead: true,
          canCreate: true,
          canEdit: true,
          canAdd: true,
          canDelete: true,
          canRename: true,
          preservesUntouchedMetadata: true,
          encryptContent: true,
          encryptNames: false,
          volumes: true,
          recoveryRecord: false,
          editStrategy: '7-Zip 原位更新工作副本；ZIP 不支持文件名加密',
          canMount: true,
          metadataNote: 'ZIP 保留基础时间与 Unix 权限；不保证 ACL/xattr',
        );
      case 'tar':
        return const ArchiveFormatCapabilities(
          extension: 'tar',
          canRead: true,
          canCreate: true,
          canEdit: true,
          canAdd: true,
          canDelete: true,
          canRename: true,
          preservesUntouchedMetadata: true,
          encryptContent: false,
          encryptNames: false,
          volumes: false,
          recoveryRecord: false,
          editStrategy: '7-Zip 原位更新 TAR 工作副本，保留条目属性',
          metadataNote: '7-Zip TAR 保留基础权限与时间；ACL/xattr 建议使用 TAR.GZ 工作流',
        );
      case 'rar':
        return const ArchiveFormatCapabilities(
          extension: 'rar',
          canRead: true,
          canCreate: false,
          canEdit: true,
          canAdd: true,
          canDelete: true,
          canRename: true,
          preservesUntouchedMetadata: false,
          encryptContent: false,
          encryptNames: false,
          volumes: true,
          recoveryRecord: true,
          editStrategy: '检测到 RARLAB rar 时解包重建，否则只读',
          requiredTool: 'rar',
          metadataNote: '依赖 rar 工具，ACL/xattr/硬链接不保证保留',
        );
      case 'cab':
        return const ArchiveFormatCapabilities(
          extension: 'cab',
          canRead: true,
          canCreate: true,
          canEdit: true,
          canAdd: true,
          canDelete: true,
          canRename: true,
          preservesUntouchedMetadata: false,
          encryptContent: false,
          encryptNames: false,
          volumes: false,
          recoveryRecord: false,
          editStrategy: 'gcab 解包后重建 CAB',
          requiredTool: 'gcab',
          metadataNote: 'CAB 只保留有限文件属性，不保留 ACL/xattr',
        );
      case 'iso':
        return const ArchiveFormatCapabilities(
          extension: 'iso',
          canRead: true,
          canCreate: true,
          canEdit: true,
          canAdd: true,
          canDelete: true,
          canRename: true,
          preservesUntouchedMetadata: true,
          encryptContent: false,
          encryptNames: false,
          volumes: false,
          recoveryRecord: false,
          editStrategy: 'xorriso 原位更新并保留 El Torito 启动信息',
          requiredTool: 'xorriso',
          metadataNote: '保留 ISO 卷信息与启动配置，不保留 POSIX ACL/xattr',
        );
      case 'wim':
        return const ArchiveFormatCapabilities(
          extension: 'wim',
          canRead: true,
          canCreate: true,
          canEdit: true,
          canAdd: true,
          canDelete: true,
          canRename: true,
          preservesUntouchedMetadata: true,
          encryptContent: false,
          encryptNames: false,
          volumes: false,
          recoveryRecord: false,
          editStrategy: 'wimlib-imagex 更新首个镜像',
          requiredTool: 'wimlib-imagex',
          metadataNote: '保留 WIM 中未修改文件的 NTFS 元数据',
        );
      case 'cpio':
        return const ArchiveFormatCapabilities(
          extension: 'cpio',
          canRead: true,
          canCreate: true,
          canEdit: true,
          canAdd: true,
          canDelete: true,
          canRename: true,
          preservesUntouchedMetadata: true,
          encryptContent: false,
          encryptNames: false,
          volumes: false,
          recoveryRecord: false,
          editStrategy: 'bsdtar 解包并重建 CPIO (ustar/cpio)',
          requiredTool: 'bsdtar',
          metadataNote: '保留权限、时间与符号链接；不保证 ACL/xattr',
        );
      case 'arj':
        return const ArchiveFormatCapabilities(
          extension: 'arj',
          canRead: true,
          canCreate: true,
          canEdit: true,
          canAdd: true,
          canDelete: true,
          canRename: true,
          preservesUntouchedMetadata: false,
          encryptContent: false,
          encryptNames: false,
          volumes: true,
          recoveryRecord: false,
          editStrategy: '检测到 arj 工具时解包并重建 ARJ',
          requiredTool: 'arj',
          metadataNote: 'ARJ 格式仅保留有限文件属性',
        );
      case 'deb':
        return const ArchiveFormatCapabilities(
          extension: 'deb',
          canRead: true,
          canCreate: true,
          canEdit: true,
          canAdd: true,
          canDelete: true,
          canRename: true,
          preservesUntouchedMetadata: true,
          encryptContent: false,
          encryptNames: false,
          volumes: false,
          recoveryRecord: false,
          editStrategy: 'dpkg-deb 解包数据树并重建 Debian 包',
          requiredTool: 'dpkg-deb',
          metadataNote: '保留 DEBIAN 控制信息与 Unix 权限',
        );
      case 'rpm':
        return const ArchiveFormatCapabilities(
          extension: 'rpm',
          canRead: true,
          canCreate: false,
          canEdit: false,
          canAdd: false,
          canDelete: false,
          canRename: false,
          preservesUntouchedMetadata: false,
          encryptContent: false,
          encryptNames: false,
          volumes: false,
          recoveryRecord: false,
          editStrategy: '仅读取；重建 RPM 需要原始 spec、签名与构建元数据',
          metadataNote: 'RPM 不是可安全通用重打包的普通归档',
        );
      case 'gz':
      case 'gzip':
      case 'bz2':
      case 'xz':
      case 'zst':
      case 'zstd':
      case 'lzma':
        return ArchiveFormatCapabilities(
          extension: ext,
          canRead: true,
          canCreate: true,
          canEdit: false,
          canAdd: false,
          canDelete: false,
          canRename: false,
          preservesUntouchedMetadata: false,
          encryptContent: false,
          encryptNames: false,
          volumes: false,
          recoveryRecord: false,
          editStrategy: '单流压缩只包含一个负载；支持替换负载，不能保存多条目',
          canReplacePayload: true,
          metadataNote: '单流格式没有内部文件表',
        );
      default:
        return ArchiveFormatCapabilities(
          extension: ext,
          canRead: true,
          canCreate: false,
          canEdit: false,
          canAdd: false,
          canDelete: false,
          canRename: false,
          preservesUntouchedMetadata: false,
          encryptContent: false,
          encryptNames: false,
          volumes: false,
          recoveryRecord: false,
          editStrategy: '当前仅读取或使用系统关联工具处理',
        );
    }
  }

  ArchiveFormatCapabilities withToolAvailability(bool available) {
    if (requiredTool == null || available) return this;
    return ArchiveFormatCapabilities(
      extension: extension,
      canRead: canRead,
      canCreate: canCreate,
      canEdit: false,
      canAdd: false,
      canDelete: false,
      canRename: false,
      preservesUntouchedMetadata: preservesUntouchedMetadata,
      encryptContent: encryptContent,
      encryptNames: encryptNames,
      volumes: volumes,
      recoveryRecord: recoveryRecord,
      editStrategy: '$editStrategy（未检测到 $requiredTool）',
      requiredTool: requiredTool,
      canReplacePayload: canReplacePayload,
      canMount: canMount,
      metadataNote: metadataNote,
    );
  }
}
