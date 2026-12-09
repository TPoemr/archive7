import 'dart:convert';

import 'package:http/http.dart' as http;

import 'organization_models.dart';

class OrganizationApiClient {
  OrganizationApiClient({
    required String serverUrl,
    required Future<String?> Function() accessToken,
    required Future<bool> Function() refresh,
    http.Client? client,
  })  : _baseUrl = serverUrl.replaceFirst(RegExp(r'/+$'), ''),
        _accessToken = accessToken,
        _refresh = refresh,
        _client = client ?? http.Client();

  final String _baseUrl;
  final Future<String?> Function() _accessToken;
  final Future<bool> Function() _refresh;
  final http.Client _client;

  Future<Map<String, dynamic>> getPublic(String path,
      {Map<String, String?>? query}) async {
    final response = await _send('GET', path, query: query);
    return _decode(response);
  }

  Future<Map<String, dynamic>> postPublic(
      String path, Map<String, Object?> body) async {
    final response = await _send('POST', path, body: body);
    return _decode(response);
  }

  Future<Map<String, dynamic>> get(String path,
      {Map<String, String?>? query}) async {
    final token = await _accessToken();
    if (token == null) throw const OrganizationException('请先登录组织账号');
    var response = await _send('GET', path, query: query, token: token);
    if (response.statusCode == 401 && await _refresh()) {
      final rotated = await _accessToken();
      response = await _send('GET', path, query: query, token: rotated);
    }
    return _decode(response);
  }

  Future<Map<String, dynamic>> post(
      String path, Map<String, Object?> body) async {
    final token = await _accessToken();
    if (token == null) throw const OrganizationException('请先登录组织账号');
    var response = await _send('POST', path, body: body, token: token);
    if (response.statusCode == 401 && await _refresh()) {
      final rotated = await _accessToken();
      response = await _send('POST', path, body: body, token: rotated);
    }
    return _decode(response);
  }

  Future<http.Response> _send(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String?>? query,
    String? token,
  }) async {
    final uri = Uri.parse('$_baseUrl$path').replace(queryParameters: query);
    final request = http.Request(method, uri)
      ..headers.addAll({
        'accept': 'application/json',
        if (body != null) 'content-type': 'application/json',
        if (token != null) 'authorization': 'Bearer $token',
      });
    if (body != null) request.body = jsonEncode(body);
    try {
      final streamed =
          await _client.send(request).timeout(const Duration(seconds: 20));
      return await http.Response.fromStream(streamed)
          .timeout(const Duration(seconds: 20));
    } on OrganizationException {
      rethrow;
    } on Object {
      throw const OrganizationException('无法连接组织服务器，请检查地址、网络和 TLS 证书');
    }
  }

  Map<String, dynamic> _decode(http.Response response) {
    if (response.statusCode == 401) {
      throw const OrganizationException('组织会话已失效，请重新登录', statusCode: 401);
    }
    if (response.statusCode == 403) {
      throw const OrganizationException('当前账号没有此操作权限', statusCode: 403);
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw OrganizationException('组织服务器返回错误（${response.statusCode}）',
          statusCode: response.statusCode);
    }
    if (response.body.isEmpty) return const {};
    final decoded = jsonDecode(utf8.decode(response.bodyBytes));
    if (decoded is! Map<String, dynamic>) {
      throw const OrganizationException('组织服务器响应格式无效');
    }
    return decoded;
  }

  void close() => _client.close();
}
