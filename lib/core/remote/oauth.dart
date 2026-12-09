// OAuth2 令牌模型与刷新逻辑。
//
// 设计约束：
// - **refresh_token 与 client_secret 绝不落进配置 JSON**，只进系统密钥环；
// - 访问令牌过期前主动刷新，刷新失败必须让调用方看到明确原因，
//   不能悄悄退回匿名请求；
// - 不内置任何「官方客户端密钥」：由用户自带 OAuth 应用（BYO client），
//   与项目 BYOS 方向一致。

import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

/// 一次 OAuth2 授权得到的令牌集合。
class OAuthTokens {
  const OAuthTokens({
    required this.accessToken,
    this.refreshToken = '',
    this.expiresAt,
    this.tokenType = 'Bearer',
    this.scope = '',
  });

  final String accessToken;
  final String refreshToken;

  /// 访问令牌到期时间；null 表示服务端未返回有效期。
  final DateTime? expiresAt;
  final String tokenType;
  final String scope;

  /// 是否已经过期（预留 60 秒余量，避免临界时刻请求失败）。
  bool get isExpired {
    final at = expiresAt;
    if (at == null) return false;
    return DateTime.now().add(const Duration(seconds: 60)).isAfter(at);
  }

  /// 序列化到密钥环。这里含 refresh token，因此目标位置必须是密钥环。
  String encode() => jsonEncode({
        'access_token': accessToken,
        'refresh_token': refreshToken,
        'expires_at': expiresAt?.toIso8601String(),
        'token_type': tokenType,
        'scope': scope,
      });

  static OAuthTokens? decode(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    try {
      final data = jsonDecode(raw);
      if (data is! Map) return null;
      final access = data['access_token']?.toString() ?? '';
      if (access.isEmpty) return null;
      return OAuthTokens(
        accessToken: access,
        refreshToken: data['refresh_token']?.toString() ?? '',
        expiresAt: DateTime.tryParse(data['expires_at']?.toString() ?? ''),
        tokenType: data['token_type']?.toString() ?? 'Bearer',
        scope: data['scope']?.toString() ?? '',
      );
    } catch (_) {
      return null;
    }
  }

  /// 用标准 token 端点响应体构造。
  static OAuthTokens fromTokenResponse(Map<String, dynamic> data) {
    final expiresIn = int.tryParse('${data['expires_in'] ?? ''}');
    return OAuthTokens(
      accessToken: data['access_token']?.toString() ?? '',
      refreshToken: data['refresh_token']?.toString() ?? '',
      expiresAt: expiresIn == null || expiresIn <= 0
          ? null
          : DateTime.now().add(Duration(seconds: expiresIn)),
      tokenType: data['token_type']?.toString() ?? 'Bearer',
      scope: data['scope']?.toString() ?? '',
    );
  }

  OAuthTokens copyWith({String? refreshToken}) => OAuthTokens(
        accessToken: accessToken,
        refreshToken: refreshToken ?? this.refreshToken,
        expiresAt: expiresAt,
        tokenType: tokenType,
        scope: scope,
      );
}

/// OAuth2 刷新结果。失败时给出可操作的提示。
class OAuthRefreshResult {
  const OAuthRefreshResult.ok(this.tokens) : error = null;
  const OAuthRefreshResult.fail(this.error) : tokens = null;

  final OAuthTokens? tokens;
  final String? error;

  bool get ok => error == null;
}

/// 用 refresh_token 换新的 access_token。
///
/// Microsoft 与 Google 的 token 端点都接受
/// `application/x-www-form-urlencoded` 的 `grant_type=refresh_token`，
/// 差别只在端点地址与 `scope` 是否必填，因此共用这一份实现。
class OAuthRefresher {
  OAuthRefresher({http.Client? client}) : _client = client;

  final http.Client? _client;

  Future<OAuthRefreshResult> refresh({
    required Uri tokenEndpoint,
    required String clientId,
    required String refreshToken,
    String clientSecret = '',
    String? scope,
    Duration timeout = const Duration(seconds: 20),
  }) async {
    if (refreshToken.trim().isEmpty) {
      return const OAuthRefreshResult.fail('缺少 refresh token，需要重新授权');
    }
    final body = <String, String>{
      'grant_type': 'refresh_token',
      'client_id': clientId,
      'refresh_token': refreshToken,
      if (clientSecret.isNotEmpty) 'client_secret': clientSecret,
      if (scope != null && scope.isNotEmpty) 'scope': scope,
    };
    final c = _client ?? http.Client();
    try {
      final response = await c
          .post(
            tokenEndpoint,
            headers: const {
              'Content-Type': 'application/x-www-form-urlencoded',
              'Accept': 'application/json',
            },
            body: body,
          )
          .timeout(timeout);
      final text = response.body;
      Map<String, dynamic> data;
      try {
        final decoded = jsonDecode(text);
        data = decoded is Map<String, dynamic> ? decoded : <String, dynamic>{};
      } catch (_) {
        return OAuthRefreshResult.fail(
          '令牌刷新返回的不是 JSON（HTTP ${response.statusCode}）',
        );
      }
      if (response.statusCode < 200 || response.statusCode >= 300) {
        return OAuthRefreshResult.fail(_describeError(response.statusCode, data));
      }
      final tokens = OAuthTokens.fromTokenResponse(data);
      if (tokens.accessToken.isEmpty) {
        return const OAuthRefreshResult.fail('令牌刷新响应缺少 access_token');
      }
      // 刷新响应可能不带新的 refresh_token，此时沿用旧的。
      return OAuthRefreshResult.ok(
        tokens.copyWith(
          refreshToken: tokens.refreshToken.isEmpty ? refreshToken : null,
        ),
      );
    } on TimeoutException {
      return const OAuthRefreshResult.fail('刷新令牌超时，请检查网络');
    } catch (e) {
      return OAuthRefreshResult.fail('刷新令牌失败：$e');
    } finally {
      if (_client == null) c.close();
    }
  }

  /// 把 OAuth 错误码翻译成用户能照做的提示。
  static String _describeError(int status, Map<String, dynamic> data) {
    final code = data['error']?.toString() ?? '';
    final desc = data['error_description']?.toString() ?? '';
    final base = switch (code) {
      'invalid_grant' => '授权已失效或被撤销，需要重新登录',
      'invalid_client' => '客户端 ID 或密钥不正确',
      'unauthorized_client' => '该客户端类型不允许此授权方式',
      'invalid_scope' => '授权范围不完整，需要重新登录并同意全部权限',
      _ => '令牌刷新失败（HTTP $status${code.isEmpty ? '' : '，$code'}）',
    };
    if (desc.isEmpty) return base;
    return '$base：$desc';
  }
}

/// OAuth2 设备码流（RFC 8628）。
///
/// 用于无法开浏览器回调的桌面环境：显示一个短码让用户在任意设备上完成授权。
class DeviceCodeFlow {
  const DeviceCodeFlow({this.client});

  final http.Client? client;

  Future<DeviceCodeChallenge?> requestCode({
    required Uri deviceEndpoint,
    required String clientId,
    required String scope,
  }) async {
    final c = client ?? http.Client();
    try {
      final response = await c
          .post(
            deviceEndpoint,
            headers: const {'Content-Type': 'application/x-www-form-urlencoded'},
            body: {
              'client_id': clientId,
              'scope': scope,
            },
          )
          .timeout(const Duration(seconds: 20));
      if (response.statusCode < 200 || response.statusCode >= 300) return null;
      final data = jsonDecode(response.body);
      if (data is! Map) return null;
      final deviceCode = data['device_code']?.toString() ?? '';
      final userCode = data['user_code']?.toString() ?? '';
      final verifyUri = data['verification_uri']?.toString() ??
          data['verification_url']?.toString() ??
          '';
      if (deviceCode.isEmpty || userCode.isEmpty || verifyUri.isEmpty) {
        return null;
      }
      return DeviceCodeChallenge(
        deviceCode: deviceCode,
        userCode: userCode,
        verificationUri: verifyUri,
        interval: Duration(seconds: int.tryParse('${data['interval'] ?? ''}') ?? 5),
        expiresIn: Duration(seconds: int.tryParse('${data['expires_in'] ?? ''}') ?? 900),
      );
    } catch (_) {
      return null;
    } finally {
      if (client == null) c.close();
    }
  }

  /// 轮询直到用户完成授权、或超时/被拒绝。
  Future<OAuthRefreshResult> poll({
    required Uri tokenEndpoint,
    required String clientId,
    required DeviceCodeChallenge challenge,
    String clientSecret = '',
    Duration? maxWait,
  }) async {
    final deadline = DateTime.now().add(
      maxWait ?? challenge.expiresIn,
    );
    var interval = challenge.interval;
    final c = client ?? http.Client();
    try {
      while (DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(interval);
        final response = await c
            .post(
              tokenEndpoint,
              headers: const {'Content-Type': 'application/x-www-form-urlencoded'},
              body: {
                'grant_type': 'urn:ietf:params:oauth:grant-type:device_code',
                'device_code': challenge.deviceCode,
                'client_id': clientId,
                if (clientSecret.isNotEmpty) 'client_secret': clientSecret,
              },
            )
            .timeout(const Duration(seconds: 20));
        Map<String, dynamic> data;
        try {
          final decoded = jsonDecode(response.body);
          data = decoded is Map<String, dynamic> ? decoded : <String, dynamic>{};
        } catch (_) {
          return const OAuthRefreshResult.fail('设备码轮询返回的不是 JSON');
        }
        if (response.statusCode >= 200 && response.statusCode < 300) {
          final tokens = OAuthTokens.fromTokenResponse(data);
          if (tokens.accessToken.isEmpty) {
            return const OAuthRefreshResult.fail('授权成功但未返回 access_token');
          }
          return OAuthRefreshResult.ok(tokens);
        }
        final code = data['error']?.toString() ?? '';
        if (code == 'authorization_pending' || code == 'slow_down') {
          // slow_down 要求放宽轮询间隔，否则会被服务端持续拒绝。
          if (code == 'slow_down') {
            interval += const Duration(seconds: 5);
          }
          continue;
        }
        if (code == 'authorization_declined') {
          return const OAuthRefreshResult.fail('用户拒绝了授权');
        }
        if (code == 'expired_token') {
          return const OAuthRefreshResult.fail('设备码已过期，请重新发起授权');
        }
        return OAuthRefreshResult.fail(
          _errorText(response.statusCode, data),
        );
      }
      return const OAuthRefreshResult.fail('等待授权超时');
    } on TimeoutException {
      return const OAuthRefreshResult.fail('轮询授权超时');
    } catch (e) {
      return OAuthRefreshResult.fail('轮询授权失败：$e');
    } finally {
      if (client == null) c.close();
    }
  }

  static String _errorText(int status, Map<String, dynamic> data) {
    final code = data['error']?.toString() ?? '';
    final desc = data['error_description']?.toString() ?? '';
    final base = code.isEmpty ? '授权失败（HTTP $status）' : '授权失败：$code';
    return desc.isEmpty ? base : '$base（$desc）';
  }
}

/// 设备码挑战信息（展示给用户）。
class DeviceCodeChallenge {
  const DeviceCodeChallenge({
    required this.deviceCode,
    required this.userCode,
    required this.verificationUri,
    required this.interval,
    required this.expiresIn,
  });

  final String deviceCode;
  final String userCode;
  final String verificationUri;
  final Duration interval;
  final Duration expiresIn;
}
