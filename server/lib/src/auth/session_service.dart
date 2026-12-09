import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:uuid/uuid.dart';

import '../db/connection.dart';
import 'token_service.dart';

class IssuedSession {
  const IssuedSession({
    required this.identity,
    required this.accessToken,
    required this.refreshToken,
    required this.expiresAt,
    required this.accessExpiresAt,
  });

  final AuthenticatedIdentity identity;
  final String accessToken;
  final String refreshToken;
  final DateTime expiresAt;
  final DateTime accessExpiresAt;
}

class SessionService {
  SessionService(this.database, this.tokens, {DateTime Function()? now})
      : _now = now ?? DateTime.now;

  final ArchiveDatabaseConnection database;
  final AccessTokenService tokens;
  final DateTime Function() _now;
  static final _uuid = Uuid();
  static final _random = Random.secure();

  Future<IssuedSession> create(
    AuthenticatedIdentity identity, {
    String? userAgent,
  }) async {
    final sessionId = _uuid.v4();
    final refreshToken = _randomToken();
    final now = _now().toUtc();
    final expiresAt = now.add(const Duration(days: 14));
    final accessExpiresAt = now.add(tokens.accessLifetime);
    await database.withTenant(identity.tenantId, (session) async {
      await session.execute('''
        INSERT INTO sessions(
          id, tenant_id, identity_id, refresh_hash, expires_at, family_id,
          user_agent
        ) VALUES(\$1, \$2, \$3, \$4, \$5, \$6, \$7)
      ''', parameters: [
        sessionId,
        identity.tenantId,
        identity.identityId,
        _hash(refreshToken),
        expiresAt,
        sessionId,
        userAgent,
      ]);
    });
    final authenticated = identity.withSession(sessionId);
    return IssuedSession(
      identity: authenticated,
      accessToken: tokens.issue(authenticated),
      refreshToken: refreshToken,
      expiresAt: expiresAt,
      accessExpiresAt: accessExpiresAt,
    );
  }

  Future<AuthenticatedIdentity?> validateAccessToken(String token) async {
    final claims = await tokens.verify(token);
    final sessionId = claims?.sessionId;
    if (claims == null || sessionId == null) return null;
    return database.withTenant(claims.tenantId, (session) async {
      final rows = await session.execute('''
        SELECT i.issuer, i.subject, i.display_name, i.email,
               m.organization_id, m.role, s.expires_at, s.revoked_at,
               s.rotated_at
          FROM sessions s
          JOIN identities i ON i.id = s.identity_id
          JOIN memberships m ON m.identity_id = i.id
         WHERE s.id = \$1 AND s.tenant_id = \$2 AND i.id = \$3
           AND m.organization_id = \$4 AND m.status = 'active'
           AND s.revoked_at IS NULL AND s.rotated_at IS NULL
           AND s.expires_at > now()
      ''', parameters: [
        sessionId,
        claims.tenantId,
        claims.identityId,
        claims.organizationId
      ]);
      if (rows.isEmpty) return null;
      final row = rows.single;
      return AuthenticatedIdentity(
        tenantId: claims.tenantId,
        organizationId: claims.organizationId,
        identityId: claims.identityId,
        issuer: row[0].toString(),
        subject: row[1].toString(),
        displayName: row[2].toString(),
        email: row[3]?.toString(),
        roles: {row[5].toString()},
        sessionId: sessionId,
      );
    });
  }

  Future<IssuedSession?> refresh({
    required String tenantId,
    required String refreshToken,
    String? userAgent,
  }) =>
      database.withTenant(tenantId, (session) async {
        final rows = await session.execute('''
          SELECT id, identity_id, family_id, expires_at, revoked_at, rotated_at
            FROM sessions
           WHERE tenant_id = \$1 AND refresh_hash = \$2
             FOR UPDATE
        ''', parameters: [tenantId, _hash(refreshToken)]);
        if (rows.isEmpty) return null;
        final row = rows.single;
        final expiresAt = DateTime.parse(row[3].toString()).toUtc();
        final revoked = row[4] != null;
        final rotated = row[5] != null;
        if (revoked || rotated || expiresAt.isBefore(_now().toUtc())) {
          if (!revoked) {
            await session.execute('''
              UPDATE sessions SET revoked_at = now()
               WHERE tenant_id = \$1 AND family_id = \$2
            ''', parameters: [tenantId, row[2].toString()]);
          }
          return null;
        }
        final identities = await session.execute('''
          SELECT i.issuer, i.subject, i.display_name, i.email,
                 m.organization_id, m.role
            FROM identities i
            JOIN memberships m ON m.identity_id = i.id
           WHERE i.tenant_id = \$1 AND i.id = \$2 AND m.status = 'active'
             AND m.organization_id = (
               SELECT m2.organization_id FROM memberships m2
                WHERE m2.tenant_id = \$1 AND m2.identity_id = \$2
                  AND m2.status = 'active'
                ORDER BY m2.created_at LIMIT 1
             )
        ''', parameters: [tenantId, row[1].toString()]);
        if (identities.isEmpty) return null;
        final identityRow = identities.single;
        final replacement = _randomToken();
        final sessionId = _uuid.v4();
        final now = _now().toUtc();
        final nextExpiry = expiresAt.isBefore(now.add(const Duration(days: 14)))
            ? expiresAt
            : now.add(const Duration(days: 14));
        final accessExpiresAt = now.add(tokens.accessLifetime);
        await session.execute('''
          UPDATE sessions SET rotated_at = now() WHERE id = \$1
        ''', parameters: [row[0].toString()]);
        await session.execute('''
          INSERT INTO sessions(
            id, tenant_id, identity_id, refresh_hash, expires_at, family_id,
            user_agent
          ) VALUES(\$1, \$2, \$3, \$4, \$5, \$6, \$7)
        ''', parameters: [
          sessionId,
          tenantId,
          row[1].toString(),
          _hash(replacement),
          nextExpiry,
          row[2].toString(),
          userAgent,
        ]);
        final identity = AuthenticatedIdentity(
          tenantId: tenantId,
          organizationId: identityRow[4].toString(),
          identityId: row[1].toString(),
          issuer: identityRow[0].toString(),
          subject: identityRow[1].toString(),
          displayName: identityRow[2].toString(),
          email: identityRow[3]?.toString(),
          roles: {identityRow[5].toString()},
        ).withSession(sessionId);
        return IssuedSession(
          identity: identity,
          accessToken: tokens.issue(identity),
          refreshToken: replacement,
          expiresAt: nextExpiry,
          accessExpiresAt: accessExpiresAt,
        );
      });

  Future<void> logout({
    required String tenantId,
    required String sessionId,
  }) =>
      database.withTenant(tenantId, (session) async {
        await session.execute('''
          UPDATE sessions SET revoked_at = now()
           WHERE tenant_id = \$1 AND id = \$2 AND revoked_at IS NULL
        ''', parameters: [tenantId, sessionId]);
      });

  String _randomToken() => base64Url
      .encode(List<int>.generate(32, (_) => _random.nextInt(256)))
      .replaceAll('=', '');

  String _hash(String token) => sha256.convert(utf8.encode(token)).toString();
}
