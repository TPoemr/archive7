import 'dart:convert';

import 'package:archive7/core/ai/ai_service.dart';
import 'package:archive7/core/remote/remote_registry.dart';
import 'package:archive7/core/state/preferences_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

class _Fake extends http.BaseClient {
  _Fake(this.handler);
  final Future<http.StreamedResponse> Function(http.BaseRequest) handler;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      handler(request);
}

void main() {
  test('BYOK 配置：密钥不进偏好，默认关闭时拒绝请求', () async {
    final prefs = PreferencesService.memory();
    final creds = RemoteCredentialStore(persistent: false);
    final service = AiService(prefs: prefs, credentials: creds);
    expect(service.enabled, isFalse);

    await service.configure(
      endpoint: 'https://api.example.com/v1/chat/completions',
      key: 'sk-secret',
      enabled: true,
    );
    expect(service.enabled, isTrue);
    expect(await service.hasKey(), isTrue);
    expect(prefs.getString('a7.ai.endpoint'), contains('api.example.com'));
    expect(prefs.getString(AiService.kCredentialTarget), isEmpty);
  });

  test('请求只带元数据与 Bearer 密钥，解析模型回复', () async {
    final prefs = PreferencesService.memory();
    final creds = RemoteCredentialStore(persistent: false);
    http.Request? captured;
    final client = _Fake((req) async {
      captured = req as http.Request;
      await req.finalize().drain<void>();
      final body = utf8.encode(jsonEncode({
        'choices': [{'message': {'content': '建议：先做重复检测'}}],
      }));
      return http.StreamedResponse(
        Stream.value(body),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
        contentLength: body.length,
        request: req,
      );
    });
    final service = AiService(
      prefs: prefs,
      credentials: creds,
      client: client,
    );
    await service.configure(
      endpoint: 'https://api.example.com/v1/chat/completions',
      key: 'sk-test',
      enabled: true,
    );
    final result = await service.ask(
      '这些文件怎么优化？',
      metadata: ['a.zip 12MB archive'],
    );
    expect(result.ok, isTrue, reason: result.error);
    expect(result.text, contains('重复检测'));
    expect(captured!.headers['Authorization'], 'Bearer sk-test');
    expect(captured!.body, contains('a.zip 12MB archive'));
  });
}
