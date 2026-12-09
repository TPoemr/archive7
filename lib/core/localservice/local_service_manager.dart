import 'dart:async';
import 'dart:io';

import '../state/app_paths.dart';
import '../state/preferences_service.dart';
import 'webdav_credential.dart';
import 'webdav_server.dart';

enum LocalServiceKind { webdav, minio, smb, release }

/// 本地服务状态（UI 直接消费）。
class LocalServiceInfo {
  const LocalServiceInfo({
    required this.kind,
    required this.name,
    required this.endpoint,
    required this.status,
    required this.detail,
  });

  final LocalServiceKind kind;
  final String name;
  final String endpoint;
  final String status; // 运行中 / 未启动 / 外部服务
  final String detail;
}

/// 本机服务管理器。
///
/// 嵌入式 WebDAV 由应用直接托管；MinIO / SMB / 本地发布服务是外部工具，
/// 这里只做状态呈现与配置入口，绝不假装已经启动。
class LocalServiceManager {
  LocalServiceManager({PreferencesService? prefs, LocalWebDavServer? server, WebDavCredentialService? credentials})
      : _prefs = prefs,
        _serverOverride = server,
        _credentials = credentials;

  final PreferencesService? _prefs;
  final LocalWebDavServer? _serverOverride;
  final WebDavCredentialService? _credentials;
  LocalWebDavServer? _server;
  WebDavCredential? _credential;

  PreferencesService get _store => _prefs ?? PreferencesService.open();

  int get port {
    final raw = _store.getString(PreferencesService.kLocalWebDavPort);
    final parsed = int.tryParse(raw);
    return (parsed ?? 8084).clamp(1024, 65535);
  }

  String get root {
    final raw = _store.getString(PreferencesService.kLocalWebDavRoot);
    return raw.isNotEmpty
        ? raw
        : '${AppPaths.ensureDataDir()}/local-dav';
  }

  bool get isWebDavRunning => _server?.isRunning ?? false;

  String get webDavEndpoint =>
      'http://127.0.0.1:$port/a7dav/';

  Future<void> setPort(int value) async {
    final v = value.clamp(1024, 65535);
    await _store.setString(PreferencesService.kLocalWebDavPort, '$v');
    if (isWebDavRunning) {
      await stopWebDav();
      await startWebDav();
    }
  }

  Future<void> setRoot(String value) async {
    final v = value.trim();
    if (v.isEmpty || v == root) return;
    await _store.setString(PreferencesService.kLocalWebDavRoot, v);
    if (isWebDavRunning) {
      await stopWebDav();
      await startWebDav();
    }
  }

  /// 当前 WebDAV 凭据（启动后可用）。口令只在此对象与密钥环中，
  /// UI 可展示一次供用户配置客户端，不写入任何配置。
  WebDavCredential? get webDavCredential => _credential;

  /// 轮换 WebDAV 口令：旧口令立即失效，返回新凭据供 UI 展示一次。
  Future<WebDavCredential> rotateWebDavPassword() async {
    final service = _credentials ?? WebDavCredentialService();
    final next = await service.rotateCredential();
    _credential = next;
    if (isWebDavRunning) {
      await stopWebDav();
      await startWebDav();
    }
    return next;
  }

  Future<LocalServiceInfo> startWebDav() async {
    final service = _credentials ?? WebDavCredentialService();
    final credential = await service.ensureCredential();
    _credential = credential;
    final server = _serverOverride ??
        LocalWebDavServer(
          root: root,
          user: credential.user,
          password: credential.password,
          host: '127.0.0.1',
          port: port,
        );
    // 确保客户端默认 remoteDir 存在，避免「连接测试 404」。
    final dir = Directory('${server.root}/archive7');
    if (!await dir.exists()) await dir.create(recursive: true);
    try {
      await server.start();
      _server = server;
      return LocalServiceInfo(
        kind: LocalServiceKind.webdav,
        name: '嵌入式 WebDAV',
        endpoint: webDavEndpoint,
        status: '运行中',
        detail: '仅监听 127.0.0.1，${service.describeStore(credential.store)}；'
            '口令仅在启动时展示一次',
      );
    } catch (e) {
      return LocalServiceInfo(
        kind: LocalServiceKind.webdav,
        name: '嵌入式 WebDAV',
        endpoint: webDavEndpoint,
        status: '启动失败',
        detail: '$e',
      );
    }
  }

  Future<void> stopWebDav() async {
    await _server?.stop();
    _server = null;
  }

  Future<List<LocalServiceInfo>> status() async {
    final dav = LocalServiceInfo(
      kind: LocalServiceKind.webdav,
      name: '嵌入式 WebDAV',
      endpoint: webDavEndpoint,
      status: isWebDavRunning ? '运行中' : '未启动',
      detail: isWebDavRunning
          ? '根目录 $root'
          : '点击启动后仅监听本机，凭据不落盘',
    );
    return [
      dav,
      const LocalServiceInfo(
        kind: LocalServiceKind.minio,
        name: 'MinIO（S3 兼容）',
        endpoint: 'http://127.0.0.1:9000（需自行启动二进制）',
        status: '外部服务',
        detail: '真实 MinIO 已端到端验证 11/11；本应用不代为启动',
      ),
      const LocalServiceInfo(
        kind: LocalServiceKind.smb,
        name: 'SMB / CIFS',
        endpoint: '由目标 NAS 或本机 smbd 提供',
        status: '外部服务',
        detail: '密码经环境变量 PASSWD 传给 smbclient，不进进程参数',
      ),
      const LocalServiceInfo(
        kind: LocalServiceKind.release,
        name: '本地发布服务',
        endpoint: 'http://127.0.0.1:8765/',
        status: '按需启动',
        detail: 'dart run tool/release_server.dart；更新清单与市场索引',
      ),
    ];
  }

  void dispose() {
    unawaited(stopWebDav());
  }
}
