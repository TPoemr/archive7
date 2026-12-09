import 'dart:convert';
import 'dart:io';

import 'package:archive7_server/src/auth/ldap_authenticator.dart';
import 'package:archive7_server/src/auth/oidc_authenticator.dart';
import 'package:archive7_server/src/db/connection.dart';
import 'package:archive7_server/src/storage/aws_kms_client.dart';
import 'package:archive7_server/src/storage/s3_store.dart';
import 'package:archive7_server/src/storage/vault_kms_client.dart';
import 'package:postgres/postgres.dart';

class ServerConfig {
  const ServerConfig({
    required this.database,
    required this.signingSecret,
    required this.listenHost,
    required this.listenPort,
    this.oidc,
    this.ldap,
    this.s3,
    this.awsKms,
    this.vault,
    this.kmsDataKeyId = 'archive7-platform-data-key',
    this.developmentKmsKey,
    this.tempDirectory = '/tmp',
    this.desktopCallback = 'archive7://auth/callback',
  });

  final DatabaseConfig database;
  final String signingSecret;
  final String listenHost;
  final int listenPort;
  final OidcConfig? oidc;
  final LdapAuthConfig? ldap;
  final S3Config? s3;
  final AwsKmsConfig? awsKms;
  final VaultKmsConfig? vault;
  final String kmsDataKeyId;
  final List<int>? developmentKmsKey;
  final String tempDirectory;
  final String desktopCallback;

  factory ServerConfig.fromEnvironment(Map<String, String> environment) {
    final oidcIssuer = environment['A7_OIDC_ISSUER'];
    final oidc = oidcIssuer == null
        ? null
        : OidcConfig(
            issuer: _requireHttps(oidcIssuer, 'A7_OIDC_ISSUER'),
            clientId: _required(environment, 'A7_OIDC_CLIENT_ID'),
            clientSecret: _required(environment, 'A7_OIDC_CLIENT_SECRET'),
            redirectUri: _requireHttps(
                _required(environment, 'A7_OIDC_REDIRECT_URI'),
                'A7_OIDC_REDIRECT_URI'),
            allowInsecureTls: environment['A7_OIDC_INSECURE_TLS'] == 'true',
          );
    final ldapHost = environment['A7_LDAP_HOST'];
    final ldap = ldapHost == null
        ? null
        : LdapAuthConfig(
            host: ldapHost,
            baseDn: _required(environment, 'A7_LDAP_BASE_DN'),
            bindDnTemplate: _required(environment, 'A7_LDAP_BIND_DN_TEMPLATE'),
            port: int.parse(environment['A7_LDAP_PORT'] ?? '389'),
            useTls: environment['A7_LDAP_TLS'] != 'false',
          );
    final s3Endpoint = environment['A7_S3_ENDPOINT'];
    final s3 = s3Endpoint == null
        ? null
        : S3Config(
            endpoint: s3Endpoint,
            bucket: _required(environment, 'A7_S3_BUCKET'),
            region: environment['A7_S3_REGION'] ?? 'us-east-1',
            accessKey: _required(environment, 'A7_S3_ACCESS_KEY'),
            secretKey: _required(environment, 'A7_S3_SECRET_KEY'),
            sessionToken: environment['A7_S3_SESSION_TOKEN'],
          );
    final kmsDataKeyId = environment['A7_KMS_DATA_KEY_ID'];
    final vaultAddress = environment['A7_VAULT_ADDR'];
    final vault = vaultAddress == null
        ? null
        : VaultKmsConfig(
            address: vaultAddress,
            token: _required(environment, 'A7_VAULT_TOKEN'),
            mount: environment['A7_VAULT_KMS_MOUNT'] ?? 'transit',
          );
    final awsKms = kmsDataKeyId == null || vault != null
        ? null
        : AwsKmsConfig(
            region: environment['A7_KMS_REGION'] ?? 'us-east-1',
            accessKey: _required(environment, 'A7_KMS_ACCESS_KEY'),
            secretKey: _required(environment, 'A7_KMS_SECRET_KEY'),
            sessionToken: environment['A7_KMS_SESSION_TOKEN'],
            endpoint: environment['A7_KMS_ENDPOINT'],
          );
    final kmsKey = environment['A7_DEVELOPMENT_KMS_KEY'];
    if ((awsKms != null || vault != null) && kmsKey != null) {
      throw StateError(
          'Configure either a KMS provider or development KMS, not both');
    }
    return ServerConfig(
      database: DatabaseConfig(
        host: environment['A7_DB_HOST'] ?? '127.0.0.1',
        port: int.parse(environment['A7_DB_PORT'] ?? '5432'),
        database: _required(environment, 'A7_DB_NAME'),
        username: _required(environment, 'A7_DB_USER'),
        password: _required(environment, 'A7_DB_PASSWORD'),
        sslMode: switch (environment['A7_DB_SSL_MODE']) {
          'disable' => SslMode.disable,
          'require' => SslMode.require,
          _ => SslMode.verifyFull,
        },
      ),
      signingSecret: _required(environment, 'A7_TOKEN_SECRET'),
      listenHost: environment['A7_LISTEN_HOST'] ?? '127.0.0.1',
      listenPort: int.parse(environment['A7_LISTEN_PORT'] ?? '8080'),
      oidc: oidc,
      ldap: ldap,
      s3: s3,
      awsKms: awsKms,
      vault: vault,
      kmsDataKeyId: kmsDataKeyId ?? 'archive7-platform-data-key',
      developmentKmsKey:
          kmsKey == null ? null : base64Url.decode(base64Url.normalize(kmsKey)),
      tempDirectory: environment['A7_TEMP_DIR'] ?? Directory.systemTemp.path,
      desktopCallback:
          environment['A7_DESKTOP_CALLBACK'] ?? 'archive7://auth/callback',
    );
  }

  static String _requireHttps(String value, String name) {
    final uri = Uri.parse(value);
    if (uri.scheme != 'https' &&
        !(uri.scheme == 'http' &&
            (uri.host == '127.0.0.1' || uri.host == 'localhost'))) {
      throw StateError('$name must use HTTPS outside loopback');
    }
    return value;
  }

  static String _required(Map<String, String> environment, String name) {
    final value = environment[name];
    if (value == null || value.isEmpty) {
      throw StateError('Missing required environment variable $name');
    }
    return value;
  }
}
