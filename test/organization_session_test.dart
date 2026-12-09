import 'dart:convert';

import 'package:archive7/core/organization/organization_models.dart';
import 'package:archive7/core/organization/organization_session.dart';
import 'package:archive7/core/state/preferences_service.dart';
import 'package:archive7/core/sync/sync_center_state.dart';
import 'package:archive7/core/sync/sync_credential_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const _tenant = '11111111-2222-3333-4444-555555555555';

void main() {
  test('organization configuration enforces HTTPS outside loopback', () {
    const remoteHttp = OrganizationConfig(
      serverUrl: 'http://archive.example.com',
      tenantId: _tenant,
      username: 'alice',
    );
    expect(remoteHttp.validationError, contains('HTTPS'));
    const loopback = OrganizationConfig(
      serverUrl: 'http://127.0.0.1:8080',
      tenantId: _tenant,
      username: 'alice',
    );
    expect(loopback.validationError, isNull);
  });

  test('LDAP login stores tokens only in secure vault and restores session',
      () async {
    final prefs = PreferencesService.memory();
    final vault = _Vault();
    final requests = <http.Request>[];
    Map<String, Object?> response({
      required String access,
      required String refresh,
      required DateTime expiry,
    }) =>
        {
          'accessToken': access,
          'refreshToken': refresh,
          'expiresAt': expiry.toUtc().toIso8601String(),
          'identity': {
            'tenantId': _tenant,
            'organizationId': 'org-1',
            'identityId': 'identity-1',
            'displayName': 'Alice',
            'roles': ['reader'],
          },
        };
    http.Client Function() factory() => () => MockClient((request) async {
          requests.add(request);
          if (request.url.path == '/v1/auth/ldap') {
            expect(jsonDecode(request.body)['password'], 'one-time-password');
            return http.Response(
                jsonEncode(response(
                    access: 'access-1',
                    refresh: 'refresh-1',
                    expiry: DateTime.now()
                        .toUtc()
                        .add(const Duration(minutes: 15)))),
                200,
                headers: {'content-type': 'application/json'});
          }
          if (request.url.path == '/v1/me') {
            expect(request.headers['authorization'], 'Bearer access-1');
            return http.Response(
                jsonEncode({
                  'tenantId': _tenant,
                  'organizationId': 'org-1',
                  'identityId': 'identity-1',
                  'displayName': 'Alice',
                  'roles': ['reader'],
                }),
                200,
                headers: {'content-type': 'application/json'});
          }
          return http.Response('{}', 404);
        });
    final credentials = SecureSyncCredentialStore(vault: vault);
    final session = OrganizationSession(
      preferences: prefs,
      credentials: credentials,
      clientFactory: factory(),
    );
    await session.loginLdap(
      serverUrl: 'https://archive.example.com',
      tenantId: _tenant,
      username: 'alice',
      password: 'one-time-password',
    );
    expect(session.isLoggedIn, isTrue);
    expect(session.credentialPersistence, SyncCredentialPersistence.persistent);
    final persistedConfig = prefs.getString(OrganizationSession.configKey);
    expect(persistedConfig, isNot(contains('access-1')));
    expect(persistedConfig, isNot(contains('refresh-1')));
    expect(persistedConfig, isNot(contains('one-time-password')));
    expect(
        vault.values.entries.single.key, startsWith('archive7-organization-'));
    expect(vault.values.entries.single.value, contains('refresh-1'));
    session.dispose();

    final restored = OrganizationSession(
      preferences: prefs,
      credentials: credentials,
      clientFactory: factory(),
    );
    await restored.restore();
    expect(restored.isLoggedIn, isTrue);
    expect(restored.identity?.displayName, 'Alice');
    await restored.logout();
    expect(vault.values, isEmpty);
    restored.dispose();
  });

  test('expired access token is rotated once and search is retried', () async {
    final prefs = PreferencesService.memory();
    final vault = _Vault();
    const config = OrganizationConfig(
      serverUrl: 'https://archive.example.com',
      tenantId: _tenant,
      username: 'alice',
    );
    final credentials = SecureSyncCredentialStore(vault: vault);
    await prefs.setString(
        OrganizationSession.configKey, jsonEncode(config.toJson()));
    await credentials.save(
        config.credentialTarget,
        jsonEncode({
          'accessToken': 'expired-access',
          'refreshToken': 'refresh-1',
          'expiresAt': DateTime.now()
              .toUtc()
              .subtract(const Duration(minutes: 1))
              .toIso8601String(),
        }));
    var archiveCalls = 0;
    final session = OrganizationSession(
      preferences: prefs,
      credentials: credentials,
      clientFactory: () => MockClient((request) async {
        if (request.url.path == '/v1/me') {
          return http.Response(
              jsonEncode({
                'tenantId': _tenant,
                'organizationId': 'org-1',
                'identityId': 'identity-1',
                'displayName': 'Alice',
                'roles': ['reader'],
              }),
              200,
              headers: {'content-type': 'application/json'});
        }
        if (request.url.path == '/v1/auth/refresh') {
          return http.Response(
              jsonEncode({
                'accessToken': 'fresh-access',
                'refreshToken': 'refresh-2',
                'expiresAt': DateTime.now()
                    .toUtc()
                    .add(const Duration(minutes: 15))
                    .toIso8601String(),
              }),
              200,
              headers: {'content-type': 'application/json'});
        }
        if (request.url.path == '/v1/archives') {
          archiveCalls++;
          if (archiveCalls == 1) return http.Response('', 401);
          expect(request.headers['authorization'], 'Bearer fresh-access');
          return http.Response(
              jsonEncode({
                'items': [
                  {
                    'id': 'unit-1',
                    'repositoryId': 'repo-1',
                    'accessionId': 'acc-1',
                    'archiveNumber': 'A-001',
                    'title': 'Contract',
                    'description': '',
                    'accessLevel': 'internal',
                    'createdAt': '2026-11-27T00:00:00Z',
                  }
                ],
                'nextOffset': null,
              }),
              200,
              headers: {'content-type': 'application/json'});
        }
        return http.Response('', 404);
      }),
    );
    await session.restore();
    await session.searchArchives('Contract');
    expect(archiveCalls, 2);
    expect(session.archives.single.title, 'Contract');
    expect(session.tokens?.refreshToken, 'refresh-2');
    session.dispose();
  });

  test('OIDC pending state survives a cold start and is cleared after login',
      () async {
    final prefs = PreferencesService.memory();
    final vault = _Vault();
    final credentials = SecureSyncCredentialStore(vault: vault);
    final first = OrganizationSession(
      preferences: prefs,
      credentials: credentials,
      clientFactory: () => MockClient((request) async => http.Response(
          jsonEncode({
            'state': 'state-cold-start',
            'authorizationUri': 'https://idp.example.com/authorize',
            'tenantId': _tenant,
          }),
          200,
          headers: {'content-type': 'application/json'})),
    );
    await first.startOidc(
      serverUrl: 'https://archive.example.com',
      tenantId: _tenant,
      username: 'alice',
    );
    expect(prefs.getString(OrganizationSession.pendingOidcKey),
        contains('state-cold-start'));
    first.dispose();

    final restored = OrganizationSession(
      preferences: prefs,
      credentials: credentials,
      clientFactory: () => MockClient((request) async {
        if (request.url.path == '/v1/me') {
          return http.Response(
              jsonEncode({
                'tenantId': _tenant,
                'organizationId': 'org-1',
                'identityId': 'identity-1',
                'displayName': 'Alice',
                'roles': ['reader'],
              }),
              200,
              headers: {'content-type': 'application/json'});
        }
        return http.Response('', 404);
      }),
    );
    await restored.restore();
    final expiry = DateTime.now().toUtc().add(const Duration(minutes: 15));
    await restored.completeOidcRedirect(
        'archive7://auth/callback#state=state-cold-start&accessToken=a&refreshToken=r'
        '&expiresAt=${Uri.encodeComponent(expiry.toIso8601String())}&tenantId=$_tenant');
    expect(restored.isLoggedIn, isTrue);
    expect(prefs.getString(OrganizationSession.pendingOidcKey), isEmpty);
    expect(vault.values, hasLength(1));
    restored.dispose();
  });

  test('OIDC redirect rejects malformed tokens without exposing them',
      () async {
    final session = OrganizationSession(
      preferences: PreferencesService.memory(),
      clientFactory: () => MockClient((request) async => http.Response(
          jsonEncode({
            'state': 'state-1',
            'authorizationUri': 'https://idp.example.com/authorize',
            'tenantId': _tenant,
          }),
          200,
          headers: {'content-type': 'application/json'})),
    );
    await session.startOidc(
      serverUrl: 'https://archive.example.com',
      tenantId: _tenant,
      username: 'alice',
    );
    await expectLater(
      session.completeOidcRedirect(
          'archive7://auth/callback#state=state-1&tenantId=$_tenant'),
      throwsA(isA<OrganizationException>().having(
        (error) => error.message,
        'message',
        contains('有效令牌'),
      )),
    );
    expect(session.isLoggedIn, isFalse);
    session.dispose();
  });

  test('OIDC redirect rejects another tenant', () async {
    final session = OrganizationSession(
      preferences: PreferencesService.memory(),
      clientFactory: () => MockClient((request) async => http.Response(
          jsonEncode({
            'state': 'state-1',
            'authorizationUri': 'https://idp.example.com/authorize',
            'tenantId': _tenant,
          }),
          200,
          headers: {'content-type': 'application/json'})),
    );
    await session.startOidc(
      serverUrl: 'https://archive.example.com',
      tenantId: _tenant,
      username: 'alice',
    );
    await expectLater(
      session.completeOidcRedirect(
          'archive7://auth/callback#state=attacker&accessToken=a&refreshToken=r&expiresAt=2026-11-27T00:00:00Z&tenantId=$_tenant'),
      throwsA(isA<OrganizationException>()),
    );
    await expectLater(
      session.completeOidcRedirect(
          'archive7://auth/callback#state=state-1&accessToken=a&refreshToken=r&expiresAt=2026-11-27T00:00:00Z&tenantId=99999999-2222-3333-4444-555555555555'),
      throwsA(isA<OrganizationException>()),
    );
    expect(session.isLoggedIn, isFalse);
    session.dispose();
  });
}

class _Vault implements SyncVaultGateway {
  @override
  bool get available => true;
  final values = <String, String>{};

  @override
  Future<bool> save(String target, String secret, {String? note}) async {
    values[target] = secret;
    return true;
  }

  @override
  Future<String?> lookup(String target) async => values[target];

  @override
  Future<bool> remove(String target) async => values.remove(target) != null;
}
