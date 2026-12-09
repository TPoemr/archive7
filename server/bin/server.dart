import 'dart:io';
import 'dart:typed_data';

import 'package:archive7_server/src/api/archive_api.dart';
import 'package:archive7_server/src/auth/ldap_authenticator.dart';
import 'package:archive7_server/src/auth/oidc_authenticator.dart';
import 'package:archive7_server/src/auth/oidc_login_store.dart';
import 'package:archive7_server/src/auth/session_service.dart';
import 'package:archive7_server/src/auth/token_service.dart';
import 'package:archive7_server/src/authz/repository.dart';
import 'package:archive7_server/src/config/server_config.dart';
import 'package:archive7_server/src/db/connection.dart';
import 'package:archive7_server/src/storage/aws_kms_client.dart';
import 'package:archive7_server/src/storage/encrypted_object_service.dart';
import 'package:archive7_server/src/storage/envelope_cipher.dart';
import 'package:archive7_server/src/storage/s3_store.dart';
import 'package:archive7_server/src/storage/vault_kms_client.dart';
import 'package:shelf/shelf.dart';

Future<void> main(List<String> arguments) async {
  final config = ServerConfig.fromEnvironment(Platform.environment);
  final tempDirectory = Directory(
      '${config.tempDirectory}/archive7-api-$pid-${DateTime.now().microsecondsSinceEpoch}');
  await tempDirectory.create(recursive: true);
  if (!Platform.isWindows) {
    final result = await Process.run('chmod', ['700', tempDirectory.path]);
    if (result.exitCode != 0) {
      throw StateError('Unable to secure API temporary directory');
    }
  }
  final database = ArchiveDatabaseConnection(config.database);
  await database.open();
  try {
    final repository = OrganizationRepository(database);
    final tokens = AccessTokenService(
      signingSecret: config.signingSecret,
      issuer: 'archive7',
      audience: 'archive7-desktop',
    );
    final sessions = SessionService(database, tokens);
    final oidc = config.oidc == null
        ? null
        : OidcAuthenticator(config.oidc!, OidcLoginStore(database));
    final ldap = config.ldap == null ? null : LdapAuthenticator(config.ldap!);
    final EncryptedObjectService Function(String tenantId)? objectFactory;
    final KmsClient? kms;
    if (config.vault != null) {
      kms = VaultKmsClient(config.vault!);
    } else if (config.awsKms != null) {
      kms = AwsKmsClient(config.awsKms!);
    } else if (config.developmentKmsKey != null) {
      if (config.developmentKmsKey!.length != 32) {
        throw StateError(
            'A7_DEVELOPMENT_KMS_KEY must decode to exactly 32 bytes');
      }
      kms = LocalDevelopmentKms(Uint8List.fromList(config.developmentKmsKey!));
    } else {
      kms = null;
    }
    if (config.s3 != null && kms != null) {
      final store = S3ObjectStore(config.s3!);
      objectFactory = (tenantId) => EncryptedObjectService(
            kms: kms!,
            objects: store,
            tenantId: tenantId,
            dataKeyId: config.kmsDataKeyId,
          );
    } else {
      objectFactory = null;
    }
    final api = ArchiveApi(
      repository: repository,
      sessions: sessions,
      authenticate: sessions.validateAccessToken,
      readiness: () async {
        await database.adminTransaction((session) async {
          await session.execute('SELECT 1');
        });
        return true;
      },
      ldap: ldap,
      oidc: oidc,
      encryptedObjects: objectFactory,
      tempDirectory: tempDirectory,
      desktopCallback: config.desktopCallback,
    );
    final server = await HttpServer.bind(
      InternetAddress(config.listenHost),
      config.listenPort,
      shared: false,
    );
    server
        .forEach((request) => _serveRequest(request, api.handler, server.port));
    stdout.writeln(
        'ARCHIVE 7 organization API listening on ${config.listenHost}:${config.listenPort}');
    await Future.any([
      ProcessSignal.sigterm.watch().first,
      ProcessSignal.sigint.watch().first,
    ]);
    await server.close().timeout(const Duration(seconds: 30), onTimeout: () {
      server.close(force: true);
    }).whenComplete(() async {
      await database.close();
      await tempDirectory.delete(recursive: true);
    });
  } catch (_) {
    await database.close();
    await tempDirectory.delete(recursive: true);
    rethrow;
  }
}

Future<void> _serveRequest(
    HttpRequest request, Handler handler, int port) async {
  final headers = <String, String>{};
  request.headers.forEach((name, values) {
    headers[name] = values.join(',');
  });
  final shelfRequest = Request(
    request.method,
    Uri(
      scheme: 'http',
      host: request.connectionInfo?.remoteAddress.address ?? 'localhost',
      port: port,
      path: request.uri.path,
      query: request.uri.hasQuery ? request.uri.query : null,
    ),
    headers: headers,
    body: request,
  );
  try {
    final response = await handler(shelfRequest);
    request.response.statusCode = response.statusCode;
    response.headers.forEach((name, value) {
      request.response.headers.set(name, value);
    });
    if (response.statusCode != 204 && response.statusCode != 304) {
      await request.response.addStream(response.read());
    }
  } on Object {
    request.response.statusCode = 500;
    request.response.headers.contentType = ContentType.json;
    request.response.write('{"error":"internal_error"}');
  } finally {
    await request.response.close();
  }
}
