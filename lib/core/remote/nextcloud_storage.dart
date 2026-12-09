import 'package:xml/xml.dart';

import 'models.dart';
import 'webdav_storage.dart';

/// Nextcloud 后端：文件传输走 WebDAV，分享走 OCS Share API。
///
/// 这样生成的是 Nextcloud 服务端真实创建的公开链接，而不是客户端伪造的地址。
class NextcloudStorage extends WebDavStorage {
  NextcloudStorage(super.config, {super.client});

  @override
  RemoteCapabilities get capabilities => const RemoteCapabilities(
        canList: true,
        canUpload: true,
        canDownload: true,
        canDelete: true,
        canMkdir: true,
        canShare: true,
        shareMode: 'ocs',
      );

  @override
  Future<RemoteQuery<RemoteShare?>> share(
    String path, {
    Duration expires = const Duration(days: 7),
  }) async {
    try {
      final endpoint = Uri.parse(config.baseUrl);
      final uri = endpoint.resolve(
        'ocs/v2.php/apps/files_sharing/api/v1/shares',
      );
      final segments = <String>[
        ...config.remoteDir.split('/'),
        ...path.split('/'),
      ].where((s) => s.isNotEmpty).toList();
      // 真实 Nextcloud 的 WebDAV 入口是 /remote.php/dav/files/<user>，
      // 而 OCS Share API 的 path 相对于用户文件根，必须剥掉这 4 段，
      // 否则服务端返回 "path not found"。普通 WebDAV 路径不受影响。
      var skip = 0;
      if (segments.length >= 4 &&
          segments[0] == 'remote.php' &&
          segments[1] == 'dav' &&
          segments[2] == 'files') {
        skip = 4;
      }
      final remotePath = segments.skip(skip).map(Uri.encodeComponent).join('/');
      final headers = <String, String>{
        ...authHeaders,
        'OCS-APIRequest': 'true',
        'Accept': 'application/xml',
        'Content-Type': 'application/x-www-form-urlencoded',
      };
      final resp = await client
          .post(
            uri,
            headers: headers,
            body: {
              'path': Uri.decodeComponent(remotePath),
              'shareType': '3',
              'permissions': '1',
            },
          )
          .timeout(const Duration(seconds: 20));
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        return RemoteQuery.fail(
          null,
          '创建分享失败：HTTP ${resp.statusCode}',
        );
      }
      final doc = XmlDocument.parse(resp.body);
      // xml 6.x：XmlElement.value 恒为 null（只有文本/属性节点才有 value），
      // 元素文本必须用 innerText。
      final code = int.tryParse(doc
              .findAllElements('statuscode', namespace: '*')
              .firstOrNull
              ?.innerText ??
          '');
      if (code == null || code < 200 || code >= 300) {
        final message = doc
                .findAllElements('message', namespace: '*')
                .firstOrNull
                ?.innerText ??
            '';
        return RemoteQuery.fail(
          null,
          'Nextcloud 拒绝创建分享（$code）：$message',
        );
      }
      final data = doc.findAllElements('data', namespace: '*').firstOrNull;
      final url =
          data?.findElements('url', namespace: '*').firstOrNull?.innerText;
      final token =
          data?.findElements('token', namespace: '*').firstOrNull?.innerText;
      if (url == null || url.isEmpty) {
        return const RemoteQuery.fail(
          null,
          'Nextcloud 未返回分享链接，不生成伪造地址',
        );
      }
      return RemoteQuery.ok(RemoteShare(
        url: url,
        kind: 'ocs',
        expiresAt: DateTime.now().add(expires),
        note: token == null || token.isEmpty ? 'Nextcloud 公开链接' : 'Token: $token',
      ));
    } catch (e) {
      return RemoteQuery.fail(
        null,
        e.toString().replaceFirst(RegExp(r'^[A-Za-z]+Exception:\s*'), ''),
      );
    }
  }
}
