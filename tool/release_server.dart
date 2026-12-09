// 本地自建发布服务：把 tool/release_out/ 下的真实资产通过 HTTP 提供给应用。
//
// 仅监听 127.0.0.1，端口默认 8765（A7_RELEASE_PORT 可改）。
// 更新客户端只对 loopback 放行 HTTP；任何远程地址仍强制 HTTPS。
import 'dart:io';

Future<void> main(List<String> args) async {
  final port = int.tryParse(Platform.environment['A7_RELEASE_PORT'] ?? '8765') ?? 8765;
  final root = Directory('tool/release_out').absolute;
  if (!root.existsSync()) {
    stderr.writeln('找不到 ${root.path}，请先运行 python3 tool/release_assets.py');
    exitCode = 2;
    return;
  }
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
  stdout.writeln('A7 本地发布服务：http://127.0.0.1:${server.port}/ （${root.path}）');
  await for (final request in server) {
    try {
      var name = Uri.decodeFull(request.uri.pathSegments.join('/'));
      if (name.isEmpty || name.endsWith('/')) name += 'index.html';
      final file = File('${root.path}/$name');
      if (!file.existsSync()) {
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
        continue;
      }
      final resolved = file.resolveSymbolicLinksSync();
      if (!resolved.startsWith(root.path)) {
        request.response.statusCode = HttpStatus.forbidden;
        await request.response.close();
        continue;
      }
      request.response.headers.contentType = ContentType(
        name.endsWith('.json') ? 'application' : 'application',
        name.endsWith('.json') ? 'json' : 'octet-stream',
        charset: name.endsWith('.json') ? 'utf-8' : null,
      );
      await file.openRead().pipe(request.response);
      stdout.writeln('${request.method} ${request.uri.path} → ${file.lengthSync()} 字节');
    } catch (e) {
      request.response.statusCode = HttpStatus.internalServerError;
      await request.response.close();
      stderr.writeln('服务错误：$e');
    }
  }
}
