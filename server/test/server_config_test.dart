import 'package:archive7_server/src/config/server_config.dart';
import 'package:test/test.dart';

void main() {
  test('server config rejects remote HTTP OIDC endpoints', () {
    final environment = {
      'A7_DB_NAME': 'archive7',
      'A7_DB_USER': 'archive7',
      'A7_DB_PASSWORD': 'secret',
      'A7_TOKEN_SECRET': 'a-secret-that-is-at-least-32-bytes',
      'A7_OIDC_ISSUER': 'http://idp.example.com',
      'A7_OIDC_CLIENT_ID': 'client',
      'A7_OIDC_CLIENT_SECRET': 'secret',
      'A7_OIDC_REDIRECT_URI':
          'https://archive.example.com/v1/auth/oidc/callback',
    };
    expect(() => ServerConfig.fromEnvironment(environment), throwsStateError);
  });
}
