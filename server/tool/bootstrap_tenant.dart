import 'dart:convert';
import 'dart:io';

import 'package:archive7_server/src/authz/repository.dart';
import 'package:archive7_server/src/db/connection.dart';
import 'package:postgres/postgres.dart';

Future<void> main(List<String> arguments) async {
  final options = _parse(arguments);
  final membersFile = options['members'];
  if (membersFile == null) throw ArgumentError('--members is required');
  final members = jsonDecode(await File(membersFile).readAsString()) as List;
  final database = ArchiveDatabaseConnection(DatabaseConfig(
    host: Platform.environment['A7_DB_HOST'] ?? '127.0.0.1',
    port: int.parse(Platform.environment['A7_DB_PORT'] ?? '55432'),
    database: Platform.environment['A7_DB_NAME'] ?? 'archive7',
    username: Platform.environment['A7_DB_USER'] ?? 'archive7',
    password: Platform.environment['A7_DB_PASSWORD'] ?? 'archive7-dev-only',
    sslMode: SslMode.disable,
  ));
  await database.open();
  try {
    final repository = OrganizationRepository(database);
    final suffix = DateTime.now().microsecondsSinceEpoch;
    final tenant = await repository.bootstrap(
      tenantName: 'Live integration $suffix',
      organizationName: 'Live integration $suffix',
      issuer: 'integration-admin',
      subject: 'admin',
      displayName: 'Integration Admin',
    );
    final identity = await repository.resolveIdentity(
      tenantId: tenant['tenantId']!,
      issuer: 'integration-admin',
      subject: 'admin',
      displayName: 'Integration Admin',
    );
    final context = await repository.accessContext(identity);
    for (final raw in members) {
      final member = raw as Map<String, dynamic>;
      await repository.assignMember(
        context,
        issuer: member['issuer'] as String,
        subject: member['subject'] as String,
        displayName: member['displayName'] as String,
        email: member['email'] as String?,
        role: member['role'] as String,
      );
    }
    stdout.writeln(jsonEncode(tenant));
  } finally {
    await database.close();
  }
}

Map<String, String> _parse(List<String> arguments) {
  final result = <String, String>{};
  for (var i = 0; i < arguments.length; i++) {
    if (arguments[i].startsWith('--') && i + 1 < arguments.length) {
      result[arguments[i].substring(2)] = arguments[i + 1];
      i++;
    }
  }
  return result;
}
