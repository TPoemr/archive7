import 'models.dart';
import 'remote_registry.dart';
import 'remote_storage.dart';

/// 编排「上传归档 → 生成分享链接」的完整流程。
///
/// 失败时明确区分三个阶段：连接/能力、上传、分享。上传成功但分享失败时
/// 不伪造链接，并在错误里说明文件已上传，用户可到服务端手动处理。
class RemoteUploadService {
  const RemoteUploadService(this.registry);

  final RemoteRegistry registry;

  Future<RemoteQuery<RemoteShare?>> uploadAndShare({
    required String serverId,
    required String localPath,
    required String remoteName,
    bool generateShare = true,
    Duration expires = const Duration(days: 7),
    void Function(int done, int total)? onProgress,
  }) async {
    RemoteStorage storage;
    try {
      storage = await registry.create(serverId);
    } catch (e) {
      return RemoteQuery.fail(null, e.toString());
    }
    final probe = await storage.testConnection();
    if (probe.failed) {
      return RemoteQuery.fail(null, '连接失败：${probe.error}');
    }
    if (!probe.data.canUpload) {
      return const RemoteQuery.fail(
        null,
        '该服务端不支持上传（能力协商结果）',
      );
    }
    if (!generateShare) return const RemoteQuery.ok(null);
    // 分享能力在上传之前判定：无分享 API 的服务端不做无用上传。
    if (!probe.data.canShare) {
      return const RemoteQuery.fail(
        null,
        '该服务端不支持生成分享链接；'
        '请到服务端手动分享，或改用 S3 兼容 / Nextcloud 类型。',
      );
    }
    final uploaded = await storage.upload(
      localPath,
      remoteName,
      onProgress: onProgress,
    );
    if (uploaded.failed) {
      return RemoteQuery.fail(null, uploaded.error);
    }
    final shared = await storage.share(remoteName, expires: expires);
    if (shared.failed) {
      return RemoteQuery.fail(
        null,
        '归档已上传，但生成分享链接失败：${shared.error}',
      );
    }
    return shared;
  }
}
