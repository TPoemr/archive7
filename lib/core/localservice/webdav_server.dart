import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// 嵌入式轻量 WebDAV 服务。
///
/// 只实现客户端实际使用的标准方法：PROPFIND / GET / PUT / MKCOL / DELETE。
/// 设计约束：
/// - 路径沙箱：任何请求都被限制在 [root] 内，`..` 与绝对路径一律拒绝；
/// - Basic Auth：凭据只在内存，不写配置、不落盘；
/// - PROPFIND 必须读取请求体，否则 keep-alive 连接会被污染；
/// - 根目录 URL 前缀可通过 [urlPrefix] 指定，便于与客户端 baseUrl 对齐。
class LocalWebDavServer {
  LocalWebDavServer({
    required this.root,
    required this.user,
    required this.password,
    this.host = '127.0.0.1',
    this.port = 8084,
    this.urlPrefix = '/a7dav',
    this.allowRecursiveDelete = false,
  });

  final String root;
  final String host;
  final int port;
  final String user;
  final String password;
  final String urlPrefix;

  /// 是否允许 DELETE 递归删除非空目录。默认关闭，避免一次误删整棵目录树。
  final bool allowRecursiveDelete;

  HttpServer? _server;
  final List<String> _log = [];

  bool get isRunning => _server != null;

  List<String> get recentLog => List.unmodifiable(_log);

  String get endpoint => 'http://$host:${_server?.port ?? port}$urlPrefix/';

  Future<HttpServer> start() async {
    if (_server != null) return _server!;
    final dir = Directory(root);
    if (!await dir.exists()) await dir.create(recursive: true);
    final server = await HttpServer.bind(host, port);
    _server = server;
    _note('listening $endpoint root=$root');
    server.listen(_handle, onError: (Object e) => _note('server error: $e'));
    return server;
  }

  Future<void> stop() async {
    final s = _server;
    if (s == null) return;
    _server = null;
    await s.close(force: true);
    _note('stopped');
  }

  void _note(String message) {
    _log.add('${DateTime.now().toIso8601String()} $message');
    if (_log.length > 100) _log.removeAt(0);
  }

  Future<void> _handle(HttpRequest req) async {
    final res = req.response;
    try {
      // DNS rebinding 防护：只接受绑定地址Host，拒绝任意域名指向 127.0.0.1。
      if (!_hostAllowed(req)) {
        res.statusCode = HttpStatus.forbidden;
        res.headers.contentLength = 0;
        await res.close();
        return;
      }
      if (!_authorized(req)) {
        res.statusCode = HttpStatus.unauthorized;
        res.headers.add('WWW-Authenticate', 'Basic realm="a7"');
        res.headers.contentLength = 0;
        await res.close();
        return;
      }
      final path = _safePath(req.uri.path);
      if (path == null) {
        res.statusCode = HttpStatus.forbidden;
        res.headers.contentLength = 0;
        await res.close();
        return;
      }
      switch (req.method) {
        case 'PROPFIND':
          await _propfind(req, res, path);
        case 'GET':
        case 'HEAD':
          await _get(res, path, head: req.method == 'HEAD');
        case 'PUT':
          await _put(req, res, path);
        case 'MKCOL':
          await _mkcol(res, path);
        case 'DELETE':
          await _delete(res, path);
        case 'OPTIONS':
          res.statusCode = HttpStatus.ok;
          res.headers.add('DAV', '1,2');
          res.headers
              .add('Allow', 'OPTIONS,PROPFIND,GET,HEAD,PUT,MKCOL,DELETE');
          res.headers.contentLength = 0;
          await res.close();
        default:
          res.statusCode = HttpStatus.methodNotAllowed;
          res.headers.contentLength = 0;
          await res.close();
      }
      _note('${req.method} ${req.uri.path} -> ${res.statusCode}');
    } catch (e) {
      _note('${req.method} ${req.uri.path} error: $e');
      try {
        res.statusCode = HttpStatus.internalServerError;
        res.headers.contentLength = 0;
        await res.close();
      } catch (_) {
        // 响应已关闭时不能重复写头。
      }
    }
  }

  /// 仅接受本机 Host，阻断 DNS rebinding：浏览器可把任意域名解析到
  /// 127.0.0.1 并带上凭据发起请求，校验 Host 可让这类请求失效。
  bool _hostAllowed(HttpRequest req) {
    final raw = req.headers.value(HttpHeaders.hostHeader) ?? '';
    final hostOnly = raw.split(':').first.toLowerCase();
    if (hostOnly == '127.0.0.1' ||
        hostOnly == 'localhost' ||
        hostOnly == '[::1]') {
      return true;
    }
    return false;
  }

  bool _authorized(HttpRequest req) {
    final header = req.headers.value(HttpHeaders.authorizationHeader) ?? '';
    if (!header.startsWith('Basic ')) return false;
    try {
      final decoded = utf8.decode(base64.decode(header.substring(6)));
      return decoded == '$user:$password';
    } catch (_) {
      return false;
    }
  }

  /// 把 URL 路径映射到 root 下的真实路径；拒绝任何越界。
  String? _safePath(String rawPath) {
    var rel = Uri.decodeComponent(rawPath);
    if (urlPrefix.isNotEmpty) {
      if (!rel.startsWith(urlPrefix)) return null;
      rel = rel.substring(urlPrefix.length);
    }
    while (rel.startsWith('/')) {
      rel = rel.substring(1);
    }
    final normalizedRoot = p.normalize(root);
    final normalized = p.normalize(p.join(normalizedRoot, rel));
    if (!p.equals(normalizedRoot, normalized) &&
        !p.isWithin(normalizedRoot, normalized)) {
      return null;
    }
    return normalized;
  }

  Future<void> _propfind(
    HttpRequest req,
    HttpResponse res,
    String path,
  ) async {
    // 客户端会发送 PROPFIND 请求体；不读掉会污染 keep-alive 连接。
    await req.drain<void>();
    final depth = req.headers.value('Depth') ?? '1';
    final entity = File(path);
    final dir = Directory(path);
    final targets = <FileSystemEntity>[];
    if (await dir.exists()) {
      targets.add(dir);
      if (depth != '0') {
        final children = await dir.list().toList();
        children
            .sort((a, b) => p.basename(a.path).compareTo(p.basename(b.path)));
        targets.addAll(children);
      }
    } else if (await entity.exists()) {
      targets.add(entity);
    } else {
      res.statusCode = HttpStatus.notFound;
      res.headers.contentLength = 0;
      await res.close();
      return;
    }

    final buf = StringBuffer('<?xml version="1.0" encoding="utf-8"?>'
        '<D:multistatus xmlns:D="DAV:">');
    for (final item in targets) {
      final rel = p.relative(item.path, from: root).replaceAll('\\', '/');
      final isDir = item is Directory;
      final href = '$urlPrefix/${rel.isEmpty ? '' : rel}'
          '${isDir && rel.isNotEmpty ? '/' : ''}';
      final stat = await item.stat();
      buf.write('<D:response><D:href>${_xml(href)}</D:href>');
      buf.write('<D:propstat><D:prop>');
      buf.write(
          '<D:displayname>${_xml(p.basename(item.path))}</D:displayname>');
      buf.write(isDir
          ? '<D:resourcetype><D:collection/></D:resourcetype>'
          : '<D:resourcetype/>');
      if (!isDir) {
        buf.write('<D:getcontentlength>${stat.size}</D:getcontentlength>');
      }
      buf.write(
          '<D:getlastmodified>${_httpDate(stat.modified)}</D:getlastmodified>');
      buf.write('</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat>');
      buf.write('</D:response>');
    }
    buf.write('</D:multistatus>');
    final bytes = utf8.encode(buf.toString());
    res.statusCode = 207; // Multi-Status
    res.headers.contentType =
        ContentType('application', 'xml', charset: 'utf-8');
    res.headers.contentLength = bytes.length;
    res.add(bytes);
    await res.close();
  }

  Future<void> _get(HttpResponse res, String path, {required bool head}) async {
    final file = File(path);
    if (!await file.exists()) {
      res.statusCode = HttpStatus.notFound;
      res.headers.contentLength = 0;
      await res.close();
      return;
    }
    final length = await file.length();
    res.statusCode = HttpStatus.ok;
    res.headers.contentType = ContentType.binary;
    res.headers.contentLength = length;
    if (head) {
      await res.close();
      return;
    }
    await file.openRead().pipe(res);
  }

  Future<void> _put(HttpRequest req, HttpResponse res, String path) async {
    final parent = Directory(p.dirname(path));
    if (!await parent.exists()) await parent.create(recursive: true);
    final target = File(path);
    final sink = target.openWrite();
    await for (final chunk in req) {
      sink.add(chunk);
    }
    await sink.close();
    res.statusCode = HttpStatus.created;
    res.headers.contentLength = 0;
    await res.close();
  }

  Future<void> _mkcol(HttpResponse res, String path) async {
    final dir = Directory(path);
    if (await dir.exists()) {
      res.statusCode = HttpStatus.methodNotAllowed;
    } else {
      await dir.create(recursive: true);
      res.statusCode = HttpStatus.created;
    }
    res.headers.contentLength = 0;
    await res.close();
  }

  Future<void> _delete(HttpResponse res, String path) async {
    final file = File(path);
    final dir = Directory(path);
    if (await file.exists()) {
      await file.delete();
    } else if (await dir.exists()) {
      // 默认禁止递归删除非空目录：一次 DELETE 就能抹掉整棵目录树风险过高。
      // 需要该能力时由应用显式开启 allowRecursiveDelete。
      if (!allowRecursiveDelete) {
        final hasChildren = await dir.list().take(1).isEmpty == false;
        if (hasChildren) {
          res.statusCode = HttpStatus.conflict;
          res.headers.contentLength = 0;
          await res.close();
          return;
        }
      }
      await dir.delete(recursive: allowRecursiveDelete);
    } else {
      res.statusCode = HttpStatus.notFound;
      res.headers.contentLength = 0;
      await res.close();
      return;
    }
    res.statusCode = HttpStatus.noContent;
    res.headers.contentLength = 0;
    await res.close();
  }

  static String _xml(String value) => value
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;')
      .replaceAll("'", '&apos;');

  static String _httpDate(DateTime time) {
    const weekdays = ['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat'];
    const months = [
      'Jan',
      'Feb',
      'Mar',
      'Apr',
      'May',
      'Jun',
      'Jul',
      'Aug',
      'Sep',
      'Oct',
      'Nov',
      'Dec',
    ];
    final u = time.toUtc();
    final wd = weekdays[u.weekday % 7];
    final mon = months[u.month - 1];
    final d = u.day.toString().padLeft(2, '0');
    final hh = u.hour.toString().padLeft(2, '0');
    final mm = u.minute.toString().padLeft(2, '0');
    final ss = u.second.toString().padLeft(2, '0');
    return '$wd, $d $mon ${u.year} $hh:$mm:$ss GMT';
  }
}
