import 'dart:convert';
import 'dart:io';

import 'package:archive7_server/src/authz/repository.dart';
import 'package:archive7_server/src/db/connection.dart';
import 'package:postgres/postgres.dart';
import 'package:uuid/uuid.dart';

Future<void> main(List<String> arguments) async {
  final count = int.parse(_option(arguments, 'objects') ?? '100000');
  final iterations = int.parse(_option(arguments, 'iterations') ?? '200');
  if (count < 1 || iterations < 1) {
    throw ArgumentError('Invalid benchmark size');
  }
  final password =
      Platform.environment['A7_DB_PASSWORD'] ?? 'archive7-dev-only';
  final database = ArchiveDatabaseConnection(DatabaseConfig(
    host: Platform.environment['A7_DB_HOST'] ?? '127.0.0.1',
    port: int.parse(Platform.environment['A7_DB_PORT'] ?? '55432'),
    database: Platform.environment['A7_DB_NAME'] ?? 'archive7',
    username: Platform.environment['A7_DB_USER'] ?? 'archive7',
    password: password,
    sslMode: SslMode.disable,
  ));
  await database.open();
  final repository = OrganizationRepository(database);
  final suffix = const Uuid().v4();
  Map<String, String>? tenant;
  try {
    tenant = await repository.bootstrap(
      tenantName: 'Search benchmark $suffix',
      organizationName: 'Search benchmark $suffix',
      issuer: 'benchmark',
      subject: 'benchmark',
      displayName: 'Benchmark',
    );
    final identity = await repository.resolveIdentity(
      tenantId: tenant['tenantId']!,
      issuer: 'benchmark',
      subject: 'benchmark',
      displayName: 'Benchmark',
    );
    final context = await repository.accessContext(identity);
    final baselineRss = ProcessInfo.currentRss;
    final seedStarted = DateTime.now();
    await database.adminTransaction((session) async {
      await session.execute('''
        INSERT INTO archival_units(
          id, tenant_id, organization_id, repository_id, accession_id,
          archive_number, title, description, access_level
        )
        SELECT gen_random_uuid(), \$1, \$2, \$3,
               'accession-' || n, 'A-' || lpad(n::text, 8, '0'),
               CASE WHEN n % 5 = 0 THEN 'Contract record ' ELSE 'Archive record ' END || n,
               'Benchmark dataset contract metadata for object ' || n,
               CASE WHEN n % 17 = 0 THEN 'confidential' ELSE 'internal' END
          FROM generate_series(1, \$4::int) AS n
      ''', parameters: [
        tenant!['tenantId'],
        tenant['organizationId'],
        tenant['repositoryId'],
        count
      ]);
      await session.execute('ANALYZE archival_units');
    });
    final seedMs = DateTime.now().difference(seedStarted).inMilliseconds;
    for (var i = 0; i < 10; i++) {
      await repository.search(context, query: 'contract', limit: 50);
    }
    final samples = <int>[];
    var maxRss = baselineRss;
    for (var i = 0; i < iterations; i++) {
      final stopwatch = Stopwatch()..start();
      final page =
          await repository.search(context, query: 'contract', limit: 50);
      stopwatch.stop();
      if (page.units.length != 50) {
        throw StateError(
            'Benchmark search returned ${page.units.length} items');
      }
      samples.add(stopwatch.elapsedMicroseconds);
      final rss = ProcessInfo.currentRss;
      if (rss > maxRss) maxRss = rss;
    }
    samples.sort();
    final p95 = samples[(samples.length * 0.95).ceil() - 1] / 1000.0;
    final p50 = samples[samples.length ~/ 2] / 1000.0;
    final rssDeltaMb = (maxRss - baselineRss) / (1024 * 1024);
    final report = {
      'benchmark': 'postgres-fulltext-search',
      'objects': count,
      'iterations': iterations,
      'query': 'contract',
      'limit': 50,
      'seedMs': seedMs,
      'p50Ms': double.parse(p50.toStringAsFixed(3)),
      'p95Ms': double.parse(p95.toStringAsFixed(3)),
      'maxMs': double.parse((samples.last / 1000.0).toStringAsFixed(3)),
      'baselineRssBytes': baselineRss,
      'maxRssBytes': maxRss,
      'additionalRssMb': double.parse(rssDeltaMb.toStringAsFixed(3)),
      'p95Under1Second': p95 < 1000,
      'additionalRssUnder512Mb': rssDeltaMb <= 512,
      'measuredAt': DateTime.now().toUtc().toIso8601String(),
    };
    stdout.writeln(jsonEncode(report));
    if (p95 >= 1000 || rssDeltaMb > 512) exitCode = 1;
  } finally {
    if (tenant != null) await _cleanup(database, tenant);
    await database.close();
  }
}

Future<void> _cleanup(
    ArchiveDatabaseConnection database, Map<String, String> tenant) async {
  await database.adminTransaction((session) async {
    const tables = [
      'sessions',
      'audit_events',
      'upload_jobs',
      'backup_manifests',
      'content_objects',
      'acl_entries',
      'memberships',
      'identities',
      'repositories',
      'organizations',
    ];
    for (final table in tables) {
      await session.execute('DELETE FROM $table WHERE tenant_id = \$1',
          parameters: [tenant['tenantId']]);
    }
    while (true) {
      final deleted = await session.execute('''
        DELETE FROM archival_units
         WHERE id IN (
           SELECT id FROM archival_units WHERE tenant_id = \$1 LIMIT 5000
         ) RETURNING id
      ''', parameters: [tenant['tenantId']]);
      if (deleted.isEmpty) break;
    }
    await session.execute('DELETE FROM tenants WHERE id = \$1',
        parameters: [tenant['tenantId']]);
  });
}

String? _option(List<String> arguments, String name) {
  for (var i = 0; i < arguments.length; i++) {
    if (arguments[i] == '--$name' && i + 1 < arguments.length) {
      return arguments[i + 1];
    }
  }
  return null;
}
