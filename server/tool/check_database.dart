import 'package:archive7_server/src/db/connection.dart';
import 'package:postgres/postgres.dart';

Future<void> main() async {
  final database = ArchiveDatabaseConnection(const DatabaseConfig(
    host: '127.0.0.1',
    port: 55432,
    database: 'archive7',
    username: 'archive7',
    password: 'archive7-dev-only',
    sslMode: SslMode.disable,
  ));
  await database.open();
  final result = await database.adminTransaction((session) async {
    final rows =
        await session.execute('SELECT current_database(), current_user');
    return rows.single.map((value) => value.toString()).toList();
  });
  print(result);
  await database.close();
}
