import 'dart:convert';

import 'package:http/http.dart' as http;

import '../remote/remote_registry.dart';
import '../state/preferences_service.dart';

/// 自带模型服务（BYOK）的调用结果。
class AiResult {
  const AiResult({required this.ok, this.text = '', this.error = ''});

  final bool ok;
  final String text;
  final String error;
}

/// OpenAI 兼容的可选模型客户端。
///
/// 默认关闭；用户必须自己提供 endpoint 与密钥。只发送文件名/大小等元数据，
/// 从不发送归档内容；配置中的密钥只进系统密钥环，不写 settings.json。
class AiService {
  AiService({
    PreferencesService? prefs,
    RemoteCredentialStore? credentials,
    http.Client? client,
  })  : _prefs = prefs ?? PreferencesService.memory(),
        _credentials = credentials ?? RemoteCredentialStore(),
        _client = client;

  static const kEndpoint = 'a7.ai.endpoint';
  static const kEnabled = 'a7.ai.enabled';
  static const kModel = 'a7.ai.model';
  static const kCredentialTarget = 'a7.ai.apiKey';

  final PreferencesService _prefs;
  final RemoteCredentialStore _credentials;
  final http.Client? _client;

  String get endpoint => _prefs.getString(kEndpoint);
  String get model {
    final raw = _prefs.getString(kModel);
    return raw.isEmpty ? 'gpt-4o-mini' : raw;
  }

  bool get enabled => _prefs.getBool(kEnabled, fallback: false);

  Future<bool> hasKey() async =>
      (await _credentials.read(kCredentialTarget))?.isNotEmpty ?? false;

  Future<void> configure({
    required String endpoint,
    required String key,
    required bool enabled,
    String model = 'gpt-4o-mini',
  }) async {
    await _prefs.setString(kEndpoint, endpoint.trim());
    await _prefs.setString(
        kModel, model.trim().isEmpty ? 'gpt-4o-mini' : model.trim());
    await _prefs.setBool(kEnabled, enabled);
    if (key.trim().isNotEmpty) {
      await _credentials.save(kCredentialTarget, key.trim());
    }
  }

  Future<void> disable() async => _prefs.setBool(kEnabled, false);

  Future<AiResult> ask(
    String question, {
    List<String> metadata = const [],
    Duration timeout = const Duration(seconds: 30),
  }) async {
    if (!enabled || endpoint.isEmpty) {
      return const AiResult(ok: false, error: '自带 AI 服务未配置或未启用');
    }
    final key = await _credentials.read(kCredentialTarget);
    if (key == null || key.isEmpty) {
      return const AiResult(ok: false, error: '未配置 AI 服务密钥');
    }
    final uri = Uri.tryParse(endpoint);
    if (uri == null || !uri.hasAuthority) {
      return const AiResult(ok: false, error: 'AI 服务地址无效');
    }
    final payload = jsonEncode({
      'model': model,
      'messages': [
        {
          'role': 'system',
          'content': '你是归档工作台的元数据助手。只根据用户给出的文件名、大小和类型给出建议，'
              '不要请求或假设文件内容。',
        },
        {
          'role': 'user',
          'content': '$question\n\n元数据：\n${metadata.join('\n')}',
        },
      ],
      'max_tokens': 600,
    });
    final c = _client ?? http.Client();
    try {
      final response = await c
          .post(
            uri,
            headers: {
              'Content-Type': 'application/json',
              'Authorization': 'Bearer $key',
            },
            body: payload,
          )
          .timeout(timeout);
      if (response.statusCode < 200 || response.statusCode >= 300) {
        return AiResult(ok: false, error: 'HTTP ${response.statusCode}');
      }
      final decoded = jsonDecode(response.body);
      final content = decoded is Map
          ? decoded['choices']?.first?['message']?['content']?.toString()
          : null;
      if (content == null || content.isEmpty) {
        return const AiResult(ok: false, error: '模型未返回文本');
      }
      return AiResult(ok: true, text: content);
    } catch (e) {
      return AiResult(ok: false, error: '$e');
    } finally {
      if (_client == null) c.close();
    }
  }
}
