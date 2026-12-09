import 'dart:io';

import 'package:postgres/postgres.dart';

class DatabaseConfig {
  const DatabaseConfig({
    required this.host,
    required this.database,
    required this.username,
    required this.password,
    this.port = 5432,
    this.sslMode = SslMode.verifyFull,
  });

  final String host;
  final int port;
  final String database;
  final String username;
  final String password;
  final SslMode sslMode;
}

class ArchiveDatabaseConnection {
  ArchiveDatabaseConnection(this.config);

  final DatabaseConfig config;
  Connection? _connection;

  Future<void> open() async {
    if (_connection != null) return;
    final connection = await Connection.open(
      Endpoint(
        host: config.host,
        port: config.port,
        database: config.database,
        username: config.username,
        password: config.password,
      ),
      settings: ConnectionSettings(
        applicationName: 'archive7-server',
        sslMode: config.sslMode,
      ),
    );
    try {
      await _migrate(connection);
      _connection = connection;
    } catch (_) {
      await connection.close();
      rethrow;
    }
  }

  Future<void> _migrate(Connection connection) async {
    final migrationTable = await connection
        .execute("SELECT to_regclass('public.schema_migrations')");
    final applied = <String>{};
    if (migrationTable.first.single != null) {
      final rows =
          await connection.execute('SELECT version FROM schema_migrations');
      applied.addAll(rows.map((row) => row.single.toString()));
    }
    final files = Directory('migrations')
        .listSync()
        .whereType<File>()
        .where((file) => file.path.endsWith('.sql'))
        .toList()
      ..sort((a, b) => a.path.compareTo(b.path));
    for (final file in files) {
      final version = file.uri.pathSegments.last.replaceFirst('.sql', '');
      if (applied.contains(version)) continue;
      await connection.runTx((session) async {
        await session.execute(await file.readAsString(),
            queryMode: QueryMode.simple);
        await session.execute(
          'INSERT INTO schema_migrations(version) VALUES(\$1) ON CONFLICT (version) DO NOTHING',
          parameters: [version],
        );
      });
    }
  }

  Future<T> withTenant<T>(
    String tenantId,
    Future<T> Function(TxSession session) action,
  ) async {
    final connection = _connection;
    if (connection == null) throw StateError('Database is not open');
    return connection.runTx((session) async {
      await session.execute(
        "SELECT set_config('app.tenant_id', \$1, true)",
        parameters: [tenantId],
      );
      await session.execute('SET LOCAL ROLE archive7_app');
      return action(session);
    });
  }

  Future<T> adminTransaction<T>(
      Future<T> Function(TxSession session) action) async {
    final connection = _connection;
    if (connection == null) throw StateError('Database is not open');
    return connection.runTx(action);
  }

  Future<void> close() async {
    final connection = _connection;
    _connection = null;
    await connection?.close();
  }
}
