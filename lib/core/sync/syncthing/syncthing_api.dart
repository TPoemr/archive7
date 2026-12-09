import 'syncthing_runtime.dart';

class SyncthingApi {
  SyncthingApi(this.runtime, this.process);

  final SyncthingRuntime runtime;
  final SyncthingOwnedProcess process;

  Future<Map<String, dynamic>> getObject(
    String path, {
    Map<String, String> query = const {},
    bool authenticated = true,
  }) async {
    final response = await runtime.request(
      process,
      path,
      query: query,
      authenticated: authenticated,
    );
    return decodeSyncthingJson(response.body);
  }

  Future<List<Map<String, dynamic>>> getList(
    String path, {
    Map<String, String> query = const {},
  }) async {
    final response = await runtime.request(process, path, query: query);
    return decodeSyncthingJsonList(response.body);
  }

  Future<Map<String, dynamic>> sendObject(
    String path, {
    required String method,
    required Object body,
  }) async {
    final response =
        await runtime.request(process, path, method: method, body: body);
    if (response.body.trim().isEmpty) return const {};
    return decodeSyncthingJson(response.body);
  }

  Future<List<Map<String, dynamic>>> getKeyedObjects(String path) async {
    final object = await getObject(path);
    return object.entries.map((entry) => {entry.key: entry.value}).toList();
  }

  Future<void> patch(String path, Map<String, dynamic> body) async {
    await runtime.request(process, path, method: 'PATCH', body: body);
  }
}
