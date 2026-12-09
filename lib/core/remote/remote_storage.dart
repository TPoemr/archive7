// 自建服务器的统一存储接口。
//
// 所有实现都必须：
// - 把网络异常转换为 RemoteQuery.fail，绝不吞成空结果；
// - 只声明 capabilities 中真实支持的能力，UI 据此隐藏不可用操作；
// - 分享必须返回服务端真实生成的链接，拿不到就明确失败。

import 'models.dart';

abstract class RemoteStorage {
  const RemoteStorage();

  RemoteServerConfig get config;

  /// 服务端真实能力（连接测试后由实现填充）。
  RemoteCapabilities get capabilities;

  /// 列出目录下的条目。
  Future<RemoteQuery<List<RemoteEntry>>> list(String path);

  /// 上传本地文件到远端路径。进度单位：字节。
  Future<RemoteQuery<bool>> upload(
    String localPath,
    String remotePath, {
    void Function(int done, int total)? onProgress,
  });

  /// 下载远端文件到本地路径。
  Future<RemoteQuery<bool>> download(
    String remotePath,
    String localPath, {
    void Function(int done, int total)? onProgress,
  });

  /// 删除远端条目。不支持时返回失败并说明原因。
  Future<RemoteQuery<bool>> delete(String path);

  /// 创建远端目录（含逐级创建）。
  Future<RemoteQuery<bool>> createDirectory(String path);

  /// 生成分享链接。只有服务端真实返回时才成功。
  Future<RemoteQuery<RemoteShare?>> share(
    String path, {
    Duration expires = const Duration(days: 7),
  });

  /// 连接测试：验证地址、凭据、协议可用性与能力。
  Future<RemoteQuery<RemoteCapabilities>> testConnection();

  /// 释放底层 HTTP 客户端。
  void close();
}
