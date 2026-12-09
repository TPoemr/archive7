import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:jose/jose.dart';
import 'package:openid_client/openid_client.dart';

import 'oidc_login_store.dart';

class OidcConfig {
  const OidcConfig({
    required this.issuer,
    required this.clientId,
    required this.clientSecret,
    required this.redirectUri,
    this.allowInsecureTls = false,
  });

  final String issuer;
  final String clientId;
  final String clientSecret;
  final String redirectUri;
  final bool allowInsecureTls;
}

class OidcLoginStart {
  const OidcLoginStart({required this.state, required this.authorizationUri});

  final String state;
  final Uri authorizationUri;
}

class OidcIdentity {
  const OidcIdentity({
    required this.issuer,
    required this.subject,
    required this.displayName,
    this.email,
  });

  final String issuer;
  final String subject;
  final String displayName;
  final String? email;
}

class OidcAuthenticator {
  OidcAuthenticator(this.config, this.loginStore, {http.Client? httpClient})
      : _httpClient = httpClient ?? _defaultClient(config.allowInsecureTls);

  static http.Client _defaultClient(bool allowInsecureTls) {
    if (!allowInsecureTls) return http.Client();
    final client = HttpClient()..badCertificateCallback = (_, __, ___) => true;
    return IOClient(client);
  }

  final OidcConfig config;
  final OidcLoginStore loginStore;
  final http.Client _httpClient;
  static final _random = Random.secure();

  Future<OidcLoginStart> start({required String tenantId}) async {
    final issuer = await Issuer.discover(Uri.parse(config.issuer),
        httpClient: _httpClient);
    final client = Client(issuer, config.clientId,
        clientSecret: config.clientSecret, httpClient: _httpClient);
    final state = _randomString(32);
    final nonce = _randomString(32);
    final verifier = _randomString(64);
    final flow = Flow.authorizationCodeWithPKCE(
      client,
      state: state,
      codeVerifier: verifier,
      scopes: const ['openid', 'profile', 'email'],
      additionalParameters: {'nonce': nonce},
    )..redirectUri = Uri.parse(config.redirectUri);
    final expiresAt = DateTime.now().toUtc().add(const Duration(minutes: 5));
    await loginStore.save(
      state: state,
      nonce: nonce,
      codeVerifier: verifier,
      tenantId: tenantId,
      expiresAt: expiresAt,
    );
    return OidcLoginStart(
        state: state, authorizationUri: flow.authenticationUri);
  }

  Future<OidcIdentity> callback({
    required String state,
    required String code,
    required String tenantId,
  }) async {
    final login = await loginStore.consume(state);
    if (login == null || login.tenantId != tenantId) {
      throw StateError('OIDC login state is missing, expired or mismatched');
    }
    final issuer = await Issuer.discover(Uri.parse(config.issuer),
        httpClient: _httpClient);
    final client = Client(issuer, config.clientId,
        clientSecret: config.clientSecret, httpClient: _httpClient);
    final flow = Flow.authorizationCodeWithPKCE(
      client,
      state: state,
      codeVerifier: login.codeVerifier,
      scopes: const ['openid', 'profile', 'email'],
      additionalParameters: {'nonce': login.nonce},
    )..redirectUri = Uri.parse(config.redirectUri);
    final credential = await flow.callback({'state': state, 'code': code});
    final idToken = credential.idToken.toCompactSerialization();
    final jwksUri = issuer.metadata.jwksUri;
    if (jwksUri == null) throw StateError('OIDC JWKS endpoint is missing');
    final jwksResponse = await _httpClient.get(jwksUri);
    if (jwksResponse.statusCode != 200) {
      throw StateError('OIDC JWKS download failed');
    }
    final jwks = jsonDecode(jwksResponse.body) as Map<String, dynamic>;
    final keys = JsonWebKeyStore();
    for (final key in jwks['keys'] as List) {
      keys.addKey(JsonWebKey.fromJson(key as Map<String, dynamic>));
    }
    final signature = JsonWebSignature.fromCompactSerialization(idToken);
    await signature.getPayload(keys, allowedAlgorithms: const ['RS256']);
    final claims = signature.unverifiedPayload.jsonContent;
    if (claims is! Map<String, dynamic>) {
      throw StateError('OIDC claims are invalid');
    }
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final exp = claims['exp'];
    final iat = claims['iat'];
    final audience = claims['aud'];
    final audienceMatches = audience is String
        ? audience == config.clientId
        : audience is List && audience.contains(config.clientId);
    if (claims['iss'] != issuer.metadata.issuer.toString() ||
        !audienceMatches ||
        exp is! int ||
        iat is! int ||
        exp <= now ||
        iat > now + 30 ||
        claims['nonce'] != login.nonce) {
      throw StateError('OIDC token validation failed');
    }
    final subject = claims['sub'];
    if (subject is! String || subject.isEmpty) {
      throw StateError('OIDC subject is missing');
    }
    return OidcIdentity(
      issuer: config.issuer,
      subject: subject,
      displayName: claims['name']?.toString() ??
          claims['preferred_username']?.toString() ??
          subject,
      email: claims['email']?.toString(),
    );
  }

  String _randomString(int length) => base64Url
      .encode(List<int>.generate(length, (_) => _random.nextInt(256)))
      .replaceAll('=', '');
}
