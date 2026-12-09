import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../db/connection.dart';

class OidcPendingLogin {
  const OidcPendingLogin({
    required this.nonce,
    required this.codeVerifier,
    required this.tenantId,
    required this.expiresAt,
  });

  final String nonce;
  final String codeVerifier;
  final String tenantId;
  final DateTime expiresAt;
}

class OidcLoginStore {
  OidcLoginStore(this.database);

  final ArchiveDatabaseConnection database;

  Future<void> save({
    required String state,
    required String nonce,
    required String codeVerifier,
    required String tenantId,
    required DateTime expiresAt,
  }) =>
      database.adminTransaction((session) async {
        await session
            .execute('DELETE FROM oidc_login_states WHERE expires_at <= now()');
        await session.execute('''
          INSERT INTO oidc_login_states(
            state_hash, nonce, code_verifier, tenant_id, expires_at
          ) VALUES(\$1, \$2, \$3, \$4, \$5)
        ''', parameters: [
          _hash(state),
          nonce,
          codeVerifier,
          tenantId,
          expiresAt,
        ]);
      });

  Future<OidcPendingLogin?> consume(String state) =>
      database.adminTransaction((session) async {
        final rows = await session.execute('''
          DELETE FROM oidc_login_states
           WHERE state_hash = \$1 AND expires_at > now()
           RETURNING nonce, code_verifier, tenant_id, expires_at
        ''', parameters: [_hash(state)]);
        if (rows.isEmpty) return null;
        final row = rows.single;
        return OidcPendingLogin(
          nonce: row[0].toString(),
          codeVerifier: row[1].toString(),
          tenantId: row[2].toString(),
          expiresAt: DateTime.parse(row[3].toString()).toUtc(),
        );
      });

  String _hash(String value) => sha256.convert(utf8.encode(value)).toString();
}
