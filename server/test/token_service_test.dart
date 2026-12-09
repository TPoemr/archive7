import 'package:archive7_server/src/auth/token_service.dart';
import 'package:test/test.dart';

void main() {
  const identity = AuthenticatedIdentity(
    tenantId: 'tenant-a',
    organizationId: 'org-a',
    identityId: 'user-1',
    issuer: 'local',
    subject: 'user-1',
    displayName: 'Admin',
    roles: {'admin'},
    sessionId: 'session-1',
  );

  test('access token verifies tenant, organization, role and session claims',
      () async {
    final service = AccessTokenService(
      signingSecret: 'a-secret-that-is-at-least-32-bytes-long',
      issuer: 'archive7',
      audience: 'archive7-desktop',
    );
    final token = service.issue(identity);
    final verified = await service.verify(token);
    expect(verified?.tenantId, 'tenant-a');
    expect(verified?.organizationId, 'org-a');
    expect(verified?.roles, {'admin'});
    expect(verified?.sessionId, 'session-1');
  });

  test('tampered, wrong-audience and expired tokens are rejected', () async {
    final service = AccessTokenService(
      signingSecret: 'a-secret-that-is-at-least-32-bytes-long',
      issuer: 'archive7',
      audience: 'archive7-desktop',
    );
    final token = service.issue(identity);
    final parts = token.split('.');
    final tampered =
        '${parts[0]}.${parts[1]}.${parts[2].substring(1)}${parts[2][0]}';
    expect(await service.verify(tampered), isNull);
    final other = AccessTokenService(
      signingSecret: 'a-secret-that-is-at-least-32-bytes-long',
      issuer: 'archive7',
      audience: 'other',
    );
    expect(await other.verify(token), isNull);
    final expired = AccessTokenService(
      signingSecret: 'a-secret-that-is-at-least-32-bytes-long',
      issuer: 'archive7',
      audience: 'archive7-desktop',
      accessLifetime: const Duration(seconds: -1),
    );
    expect(await expired.verify(expired.issue(identity)), isNull);
  });
}
