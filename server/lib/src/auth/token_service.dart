import 'dart:convert';

import 'package:jose/jose.dart';

class AuthenticatedIdentity {
  const AuthenticatedIdentity({
    required this.tenantId,
    required this.organizationId,
    required this.identityId,
    required this.issuer,
    required this.subject,
    required this.displayName,
    this.email,
    this.roles = const {},
    this.sessionId,
  });

  final String tenantId;
  final String organizationId;
  final String identityId;
  final String issuer;
  final String subject;
  final String displayName;
  final String? email;
  final Set<String> roles;
  final String? sessionId;

  AuthenticatedIdentity withSession(String sessionId) => AuthenticatedIdentity(
        tenantId: tenantId,
        organizationId: organizationId,
        identityId: identityId,
        issuer: issuer,
        subject: subject,
        displayName: displayName,
        email: email,
        roles: roles,
        sessionId: sessionId,
      );
}

class AccessTokenService {
  AccessTokenService({
    required String signingSecret,
    required this.issuer,
    required this.audience,
    this.accessLifetime = const Duration(minutes: 15),
  }) : _key = JsonWebKey.fromJson({
          'kty': 'oct',
          'kid': 'archive7-access',
          'k': base64Url.encode(utf8.encode(signingSecret)),
        }) {
    if (utf8.encode(signingSecret).length < 32) {
      throw ArgumentError.value(signingSecret.length, 'signingSecret',
          'At least 32 bytes are required');
    }
  }

  final JsonWebKey _key;
  final String issuer;
  final String audience;
  final Duration accessLifetime;

  String issue(AuthenticatedIdentity identity) {
    final now = DateTime.now().toUtc();
    final builder = JsonWebSignatureBuilder()
      ..setProtectedHeader('typ', 'JWT')
      ..jsonContent = {
        'iss': issuer,
        'aud': audience,
        'sub': identity.identityId,
        'tid': identity.tenantId,
        'org': identity.organizationId,
        'roles': identity.roles.toList(),
        'sid': identity.sessionId,
        'iat': now.millisecondsSinceEpoch ~/ 1000,
        'exp': now.add(accessLifetime).millisecondsSinceEpoch ~/ 1000,
      }
      ..addRecipient(_key, algorithm: 'HS256');
    return builder.build().toCompactSerialization();
  }

  Future<AuthenticatedIdentity?> verify(String token) async {
    try {
      final signature = JsonWebSignature.fromCompactSerialization(token);
      final keys = JsonWebKeyStore()..addKey(_key);
      await signature.getPayload(keys, allowedAlgorithms: const ['HS256']);
      final claims = signature.unverifiedPayload.jsonContent;
      if (claims is! Map<String, dynamic>) return null;
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final exp = claims['exp'];
      final iat = claims['iat'];
      if (exp is! int || iat is! int || exp <= now || iat > now + 30) {
        return null;
      }
      if (claims['iss'] != issuer || claims['aud'] != audience) return null;
      final tenantId = claims['tid'];
      final organizationId = claims['org'];
      final subject = claims['sub'];
      final roles = claims['roles'];
      if (tenantId is! String ||
          organizationId is! String ||
          subject is! String ||
          roles is! List ||
          roles.any((role) => role is! String)) {
        return null;
      }
      return AuthenticatedIdentity(
        tenantId: tenantId,
        organizationId: organizationId,
        identityId: subject,
        issuer: issuer,
        subject: subject,
        displayName: subject,
        roles: roles.cast<String>().toSet(),
        sessionId: claims['sid'] as String?,
      );
    } on Object {
      return null;
    }
  }
}
