import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive7/core/sync/seafile/seafile_client.dart';
import 'package:archive7/core/sync/seafile/seafile_models.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;

class SeafileTestResponse {
  const SeafileTestResponse(this.statusCode, this.body,
      {this.headers = const {}});

  final int statusCode;
  final List<int> body;
  final Map<String, String> headers;
}

class SeafileTestNode {
  SeafileTestNode(this.kind, this.data);

  final SeafileEntryKind kind;
  final List<int> data;
  String get hash => crypto.sha256.convert(data).toString();
}

class SeafileRecordedRequest {
  SeafileRecordedRequest(this.method, this.uri, this.headers, this.body);

  final String method;
  final Uri uri;
  final Map<String, String> headers;
  final List<int> body;

  String? get authorization =>
      headers['authorization'] ?? headers['Authorization'];
}

/// Protocol fake shared by MockClient tests and a real loopback HTTP server.
class SeafileTestServer {
  SeafileTestServer({this.origin = 'http://127.0.0.1:8000'});

  String origin;
  String? transferOrigin;
  static const token = 'test-token-DO-NOT-LOG';
  static const password = 'test-password-DO-NOT-LOG';
  final nodes = <String, Map<String, SeafileTestNode>>{};
  final requests = <SeafileRecordedRequest>[];
  final uploadBodies = <List<int>>[];
  final repositories = <SeafileRepositoryInfo>[];
  int? authStatus;
  int? pingStatus;
  int? accountStatus;
  int? reposStatus;
  int? directoryStatus;
  int uploadStatus = 200;
  int downloadStatus = 200;
  bool exposeHash = true;
  bool rejectToken = false;
  bool invalidDownloadLink = false;
  Set<String> failingDirectories = {};
  Completer<void>? downloadStarted;
  Completer<void>? downloadGate;
  bool stallDownload = false;

  http.Client client() => MockClient.streaming((request, body) async {
        final response = await route(
          request.method,
          request.url,
          request.headers,
          await body.toBytes(),
        );
        return http.StreamedResponse(
          Stream<List<int>>.value(response.body),
          response.statusCode,
          headers: response.headers,
          contentLength: response.body.length,
        );
      });

  void putFile(String repoId, String path, List<int> bytes) {
    final normalized = normalizeRemotePath(path);
    _tree(repoId)[normalized] = SeafileTestNode(SeafileEntryKind.file, bytes);
  }

  void putDirectory(String repoId, String path) {
    final normalized = normalizeRemotePath(path);
    _tree(repoId)[normalized] =
        SeafileTestNode(SeafileEntryKind.directory, const []);
  }

  List<int>? file(String repoId, String path) {
    final node = _tree(repoId)[normalizeRemotePath(path)];
    return node?.kind == SeafileEntryKind.file ? node!.data : null;
  }

  bool hasDirectory(String repoId, String path) =>
      _tree(repoId)[normalizeRemotePath(path)]?.kind ==
      SeafileEntryKind.directory;

  Map<String, SeafileTestNode> _tree(String repoId) {
    final root = _treeRoot(repoId);
    _ensureParents(root, '');
    return root;
  }

  Map<String, SeafileTestNode> _treeRoot(String repoId) => nodes.putIfAbsent(
      repoId,
      () => {'': SeafileTestNode(SeafileEntryKind.directory, const [])});

  void _ensureParents(Map<String, SeafileTestNode> tree, String path) {
    final parts = normalizeRemotePath(path)
        .split('/')
        .where((part) => part.isNotEmpty)
        .toList();
    var current = '';
    for (final part in parts) {
      current = current.isEmpty ? part : '$current/$part';
      tree.putIfAbsent(
          current, () => SeafileTestNode(SeafileEntryKind.directory, const []));
    }
  }

  Future<SeafileTestResponse> route(
    String method,
    Uri uri,
    Map<String, String> headers,
    List<int> body,
  ) async {
    requests.add(SeafileRecordedRequest(method, uri, headers, body));
    final path = uri.path;
    if (path == '/api2/auth-token/') {
      if (authStatus != null) return _error(authStatus!);
      final form = Uri.splitQueryString(utf8.decode(body));
      if (form['username'] != 'alice' || form['password'] != password) {
        return _error(401);
      }
      return _json({'token': token});
    }
    if (path.startsWith('/api2/')) {
      final authorization =
          headers['authorization'] ?? headers['Authorization'];
      if (rejectToken || authorization != 'Token $token') {
        return _error(401);
      }
      if (path == '/api2/auth/ping/') {
        return pingStatus == null
            ? SeafileTestResponse(200, utf8.encode('"pong"'))
            : _error(pingStatus!);
      }
      if (path == '/api2/account/info/') {
        return accountStatus == null
            ? _json(
                {'email': 'alice@example.test', 'usage': 321, 'quota': 10000})
            : _error(accountStatus!);
      }
      if (path == '/api2/repos/') {
        if (reposStatus != null) return _error(reposStatus!);
        return _json(repositories
            .map((repo) => {
                  'id': repo.id,
                  'name': repo.name,
                  'permission': repo.permission,
                  'encrypted': repo.encrypted,
                  'size': repo.size,
                })
            .toList());
      }
      final match = RegExp(r'^/api2/repos/([^/]+)/(dir|file|upload-link)/$')
          .firstMatch(path);
      if (match != null) {
        final repoId = match.group(1)!;
        final endpoint = match.group(2)!;
        final remotePath = normalizeRemotePath(uri.queryParameters['p'] ?? '');
        final tree = _tree(repoId);
        if (endpoint == 'dir') {
          if (method == 'GET') {
            if (directoryStatus != null) return _error(directoryStatus!);
            if (failingDirectories.contains(remotePath)) return _error(500);
            if (tree[remotePath]?.kind != SeafileEntryKind.directory) {
              return _error(404);
            }
            final prefix = remotePath.isEmpty ? '' : '$remotePath/';
            final entries = <Map<String, dynamic>>[];
            for (final entry in tree.entries) {
              if (entry.key == remotePath || !entry.key.startsWith(prefix)) {
                continue;
              }
              final suffix = entry.key.substring(prefix.length);
              if (suffix.isEmpty || suffix.contains('/')) continue;
              final node = entry.value;
              entries.add({
                'name': suffix,
                'type':
                    node.kind == SeafileEntryKind.directory ? 'dir' : 'file',
                'size': node.data.length,
                'mtime': 1,
                'id': 'version-${node.hash}',
                if (exposeHash && node.kind == SeafileEntryKind.file)
                  'sha256': node.hash,
              });
            }
            return _json(entries);
          }
          if (method == 'POST') {
            final form = Uri.splitQueryString(utf8.decode(body));
            if (form['operation'] != 'mkdir') return _error(400);
            final target = remotePath;
            if (target.isEmpty || tree.containsKey(target)) {
              return _error(400);
            }
            final parent = parentRemotePath(target);
            if (tree[parent]?.kind != SeafileEntryKind.directory) {
              return _error(404);
            }
            tree[target] =
                SeafileTestNode(SeafileEntryKind.directory, const []);
            return SeafileTestResponse(201, utf8.encode('{}'));
          }
          if (method == 'DELETE') {
            if (directoryStatus != null) return _error(directoryStatus!);
            final target = tree.remove(remotePath);
            if (target?.kind != SeafileEntryKind.directory) return _error(404);
            tree.removeWhere((key, value) => key.startsWith('$remotePath/'));
            return SeafileTestResponse(200, utf8.encode('{}'));
          }
        }
        if (endpoint == 'file' && method == 'DELETE') {
          if (directoryStatus != null) return _error(directoryStatus!);
          if (tree.remove(remotePath)?.kind != SeafileEntryKind.file) {
            return _error(404);
          }
          return SeafileTestResponse(200, utf8.encode('{}'));
        }
        if (endpoint == 'upload-link' && method == 'GET') {
          if (uploadStatus != 200) return _error(uploadStatus);
          final base = transferOrigin ?? origin;
          return SeafileTestResponse(
              200,
              utf8.encode(
                  jsonEncode('$base/transfer/upload?sig=SIGNED-DO-NOT-LOG')));
        }
        if (endpoint == 'file' && method == 'GET') {
          if (invalidDownloadLink) {
            return _json({'download_url': 'file:///etc/passwd'});
          }
          final base = transferOrigin ?? origin;
          return SeafileTestResponse(
              200,
              utf8.encode(jsonEncode(
                  '$base/transfer/download?p=${Uri.encodeQueryComponent(remotePath)}&sig=SIGNED-DO-NOT-LOG')));
        }
      }
      return _error(404);
    }
    if (path == '/transfer/upload' && method == 'POST') {
      if (headers.containsKey('authorization') ||
          headers.containsKey('Authorization')) {
        return _error(403);
      }
      if (uri.queryParameters['ret-json'] != '1') return _error(400);
      uploadBodies.add(body);
      final fields = _multipartFields(body);
      final parent = normalizeRemotePath(
          utf8.decode(fields['parent_dir'] ?? const [], allowMalformed: true));
      final relative = normalizeRemotePath(utf8
          .decode(fields['relative_path'] ?? const [], allowMalformed: true));
      final name =
          utf8.decode(fields['__filename'] ?? const [], allowMalformed: true);
      final repoId = repositories.first.id;
      final tree = _tree(repoId);
      if (uploadStatus != 200) return _error(uploadStatus);
      if (!isSafeRelativeSyncPath(name) || name.contains('/')) {
        return _error(400);
      }
      final directory =
          [parent, relative].where((part) => part.isNotEmpty).join('/');
      var target = directory.isEmpty ? name : '$directory/$name';
      final replace = utf8.decode(fields['replace'] ?? const []) == '1';
      if (!replace && tree[target]?.kind == SeafileEntryKind.file) {
        final extension = p.extension(name);
        final stem = extension.isEmpty
            ? name
            : name.substring(0, name.length - extension.length);
        var suffix = 1;
        do {
          final candidate = '$stem($suffix)$extension';
          target = parent.isEmpty ? candidate : '$parent/$candidate';
          suffix++;
        } while (tree[target]?.kind == SeafileEntryKind.file);
      }
      putFile(repoId, target, fields['file'] ?? const []);
      return _json([
        {
          'name': baseRemotePath(target),
          'size': (fields['file'] ?? const []).length,
          'id': 'uploaded'
        }
      ]);
    }
    if (path == '/transfer/download' && method == 'GET') {
      if (headers.containsKey('authorization') ||
          headers.containsKey('Authorization')) {
        return _error(403);
      }
      if (downloadStatus != 200) return _error(downloadStatus);
      final path = normalizeRemotePath(uri.queryParameters['p'] ?? '');
      final repoId = repositories.first.id;
      final bytes = file(repoId, path);
      if (bytes == null) return _error(404);
      if (stallDownload) {
        if (downloadStarted != null && !downloadStarted!.isCompleted) {
          downloadStarted!.complete();
        }
        if (downloadGate != null) await downloadGate!.future;
      }
      return SeafileTestResponse(200, bytes,
          headers: {'content-type': 'application/octet-stream'});
    }
    return _error(404);
  }

  Map<String, List<int>> _multipartFields(List<int> body) {
    final text = latin1.decode(body, allowInvalid: false);
    final boundary = RegExp(r'name="([^"]+)"').firstMatch(text)?.group(0);
    final rawBoundary = RegExp(r'--([^\r\n]+)\r\n').firstMatch(text)?.group(1);
    if (rawBoundary == null) {
      throw const FormatException('missing multipart boundary');
    }
    final result = <String, List<int>>{};
    final delimiter = '--$rawBoundary';
    for (final section in text.split(delimiter)) {
      final name = RegExp(r'name="([^"]+)"').firstMatch(section)?.group(1);
      if (name == null || boundary == null) continue;
      final separator = section.indexOf('\r\n\r\n');
      if (separator < 0) continue;
      var data = section.substring(separator + 4);
      if (data.endsWith('\r\n')) data = data.substring(0, data.length - 2);
      result[name] = latin1.encode(data);
      if (name == 'file') {
        final filename =
            RegExp(r'filename="([^"]+)"').firstMatch(section)?.group(1);
        if (filename != null) result['__filename'] = latin1.encode(filename);
      }
    }
    return result;
  }

  static SeafileTestResponse _json(Object? value) => SeafileTestResponse(
        200,
        utf8.encode(jsonEncode(value)),
        headers: {'content-type': 'application/json'},
      );

  static SeafileTestResponse _error(int status) => SeafileTestResponse(
        status,
        utf8.encode(jsonEncode({'error': 'status $status'})),
        headers: {'content-type': 'application/json'},
      );

  Future<HttpServer> listen({int port = 0}) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
    server.listen((request) async {
      try {
        final bytes = await request
            .fold<List<int>>([], (buffer, chunk) => buffer..addAll(chunk));
        if (stallDownload && request.uri.path == '/transfer/download') {
          request.response.statusCode = 200;
          request.response.contentLength = file(repositories.first.id,
                      request.uri.queryParameters['p'] ?? '')
                  ?.length ??
              0;
          request.response.headers.contentType = ContentType.binary;
          final data = file(repositories.first.id,
                  request.uri.queryParameters['p'] ?? '') ??
              const [];
          request.response.add(data.take(seafileSyncChunkForTest).toList());
          await request.response.flush();
          if (downloadStarted != null && !downloadStarted!.isCompleted) {
            downloadStarted!.complete();
          }
          if (downloadGate != null) await downloadGate!.future;
          try {
            request.response.add(data.skip(seafileSyncChunkForTest).toList());
            await request.response.close();
          } catch (_) {
            // Cancellation closes the client socket; the .part is removed by
            // the backend, not by the server.
          }
          return;
        }
        final headers = <String, String>{};
        request.headers.forEach((name, values) {
          headers[name.toLowerCase()] = values.join(',');
        });
        final response = await route(
          request.method,
          request.uri,
          headers,
          bytes,
        );
        request.response.statusCode = response.statusCode;
        response.headers.forEach(request.response.headers.set);
        request.response.add(response.body);
        await request.response.close();
      } catch (_) {
        try {
          request.response.statusCode = 500;
          await request.response.close();
        } catch (_) {}
      }
    });
    return server;
  }
}

const seafileSyncChunkForTest = 64 * 1024;
