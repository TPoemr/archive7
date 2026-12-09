import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'models.dart';
import 'remote_storage.dart';

/// SMB / CIFS 共享后端。
///
/// 走系统 `smbclient`（Samba 客户端），而不是在 Dart 里手写 SMB2 协议栈：
/// - 认证协商（NTLMv2 / Kerberos）、签名、方言选择全部交给 libsmbclient；
/// - 与项目里 7-Zip / bsdtar / ffprobe 的处理方式一致：外部进程 + 明确错误；
/// - 避免在应用里重复实现一套容易被绕过的安全协议。
///
/// 凭据通过环境变量 `PASSWD` 传给 smbclient，不出现在进程参数里
/// （`ps` 与 `/proc/<pid>/cmdline` 都不会泄露）。
class SmbStorage extends RemoteStorage {
  SmbStorage(this.config, {String? executable, Duration? timeout})
      : _executableOverride = executable,
        _timeout = timeout ?? const Duration(seconds: 20);

  @override
  final RemoteServerConfig config;

  final String? _executableOverride;
  final Duration _timeout;

  String _password = '';
  String? _resolvedExecutable;

  /// 凭据由外部注入（来自系统密钥环）。
  void setCredential(String password) => _password = password;

  final RemoteCapabilities _capabilities = const RemoteCapabilities(
    canList: true,
    canUpload: true,
    canDownload: true,
    canDelete: true,
    canMkdir: true,
    // 共享文件夹没有「生成公开链接」的服务端能力：SMB 本身就是内网协议。
    canShare: false,
    shareMode: '',
    canMove: false,
  );

  @override
  RemoteCapabilities get capabilities => _capabilities;

  /// 解析 smbclient 可执行文件。找不到时返回 null，由调用方给出明确失败原因。
  Future<String?> _executable() async {
    if (_resolvedExecutable != null) return _resolvedExecutable;
    final explicit = _executableOverride;
    if (explicit != null && File(explicit).existsSync()) {
      return _resolvedExecutable = explicit;
    }
    for (final path in const [
      '/usr/bin/smbclient',
      '/usr/local/bin/smbclient',
      '/bin/smbclient',
    ]) {
      if (File(path).existsSync()) return _resolvedExecutable = path;
    }
    final which = await Process.run('which', ['smbclient']).catchError(
      (Object _) => ProcessResult(0, 1, '', ''),
    );
    if (which.exitCode == 0) {
      final path = '${which.stdout}'.trim();
      if (path.isNotEmpty && File(path).existsSync()) {
        return _resolvedExecutable = path;
      }
    }
    return null;
  }

  /// `smb://host/share` 形式的 service 名。
  String get _service {
    final uri = Uri.tryParse(config.baseUrl.trim());
    final host = uri?.host ?? config.baseUrl.trim();
    if (host.isEmpty) return '';
    return '//$host/${config.smbShare.trim()}';
  }

  /// 归档目录在共享内的相对路径（smbclient 用反斜杠或正斜杠均可）。
  String _remoteDir() {
    final dir = config.remoteDir.trim();
    if (dir.isEmpty || dir == '/') return '';
    return dir.replaceAll(RegExp(r'^/+|/+$'), '');
  }

  /// 把接口里的 `/a/b` 路径映射到共享内路径。
  String _sharePath(String path) {
    final base = _remoteDir();
    final child = path.replaceAll(RegExp(r'^/+'), '');
    if (base.isEmpty) return child;
    if (child.isEmpty) return base;
    return '$base/$child';
  }

  Future<ProcessResult?> _run(List<String> args) async {
    final exe = await _executable();
    if (exe == null) return null;
    final env = <String, String>{
      'PASSWD': _password,
      // 阻止 smbclient 交互式索要密码，避免进程挂起。
      'LC_ALL': 'C',
    };
    final user = config.username.trim();
    if (user.isNotEmpty) {
      final domain = config.smbDomain.trim();
      env['USER'] = domain.isEmpty ? user : '$domain\\$user';
    }
    return Process.run(
      exe,
      args,
      environment: env,
      // smbclient 需要一个明确的 HOME 才肯运行；沙箱里 HOME 可能不可写。
      runInShell: false,
      stdoutEncoding: utf8,
      stderrEncoding: utf8,
    ).timeout(_timeout);
  }

  RemoteQuery<T> _fail<T>(T empty, String message) => RemoteQuery.fail(empty, message);

  String _explain(ProcessResult result) {
    final err = '${result.stderr}'.trim();
    final out = '${result.stdout}'.trim();
    final detail = err.isNotEmpty ? err : out;
    if (detail.isEmpty) return 'smbclient 退出码 ${result.exitCode}';
    // 常见错误给出可执行的提示，而不是把原始 stderr 直接抛给用户。
    final lower = detail.toLowerCase();
    if (lower.contains('logon failure') ||
        lower.contains('nt_status_logon_failure')) {
      return '登录失败：用户名或密码错误（$detail）';
    }
    if (lower.contains('nt_status_bad_network_name')) {
      return '共享不存在或无权访问：请检查共享名';
    }
    if (lower.contains('nt_status_host_unreachable') || lower.contains('connection refused')) {
      return '无法连接到主机：请检查地址与网络';
    }
    if (lower.contains('nt_status_access_denied')) {
      return '访问被拒绝：账号没有该目录的权限';
    }
    return detail;
  }

  @override
  Future<RemoteQuery<RemoteCapabilities>> testConnection() async {
    if (_service.isEmpty) {
      return _fail(
        const RemoteCapabilities(canDelete: false),
        '请填写主机与共享名',
      );
    }
    final exe = await _executable();
    if (exe == null) {
      return _fail(
        const RemoteCapabilities(canDelete: false),
        '未找到 smbclient：请安装 samba-client 后重试',
      );
    }
    final version = await Process.run(exe, ['--version'])
        .timeout(_timeout)
        .catchError((Object _) => ProcessResult(0, 1, '', ''));
    final label = version.exitCode == 0
        ? '${version.stdout}'.trim().split('\n').first.trim()
        : 'smbclient';
    // 用 `.` 表示共享根：smbclient 对空字符串路径不可靠。
    final root = _sharePath('');
    final result = await _run([
      _service,
      '--command=ls "${_q(root.isEmpty ? '.' : root)}"',
      '--grepable',
    ]).catchError((Object e) => ProcessResult(0, 1, '', '$e'));
    if (result == null) {
      return _fail(const RemoteCapabilities(canDelete: false), 'smbclient 不可用');
    }
    if (result.exitCode != 0) {
      return _fail(
        const RemoteCapabilities(canDelete: false),
        _explain(result),
      );
    }
    return RemoteQuery.ok(
      RemoteCapabilities(
        canDelete: true,
        shareMode: 'smb',
        maxUploadBytes: 0,
        backendLabel: label,
      ),
    );
  }

  @override
  Future<RemoteQuery<List<RemoteEntry>>> list(String path) async {
    final target = _sharePath(path);
    final result = await _run([
      _service,
      '--command=ls "${_q(target.isEmpty ? '.' : target)}"',
      '--grepable',
    ]).catchError((Object e) => ProcessResult(0, 1, '', '$e'));
    if (result == null) {
      return _fail(const <RemoteEntry>[], '未找到 smbclient');
    }
    if (result.exitCode != 0) {
      return _fail(const <RemoteEntry>[], _explain(result));
    }
    return RemoteQuery.ok(_parseGrepable('${result.stdout}', path));
  }

  /// smbclient `--grepable` 每行形如：
  /// `  filename.txt   A  1234  Thu Nov 21 20:00:00 2026`
  /// 目录为 `D`，隐藏/系统位为 `N`/`H`/`S` 等，需把属性串整体判断。
  static List<RemoteEntry> _parseGrepable(String raw, String parent) {    final out = <RemoteEntry>[];
    for (final line in const LineSplitter().convert(raw)) {
      final trimmed = line.trim();
      if (trimmed.isEmpty) continue;
      // 以空白折叠切分：名称可能含空格，属性串是唯一的单段大写字母组合。
      final match = RegExp(r'^(\S(?:.*?))\s{2,}([A-Z]+)\s+(\d+)\s+(.*)$')
          .firstMatch(trimmed);
      if (match == null) continue;
      final name = match.group(1)!.trim();
      if (name.isEmpty || name == '.' || name == '..') continue;
      final attrs = match.group(2) ?? '';
      final size = int.tryParse(match.group(3) ?? '') ?? 0;
      final modified = _parseDate(match.group(4) ?? '');
      out.add(RemoteEntry(
        name: name,
        path: parent.isEmpty ? name : '$parent/$name',
        size: attrs.contains('D') ? 0 : size,
        modified: modified,
        isDirectory: attrs.contains('D'),
      ));
    }
    out.sort((a, b) {
      if (a.isDirectory != b.isDirectory) return a.isDirectory ? -1 : 1;
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
    return out;
  }

  static DateTime? _parseDate(String raw) {
    // 形如 `Thu Nov 21 20:00:00 2026`；解析失败就返回 null，不猜测。
    final m = RegExp(r'([A-Z][a-z]{2})\s+(\d{1,2})\s+(\d{1,2}):(\d{2}):(\d{2})\s+(\d{4})')
        .firstMatch(raw.trim());
    if (m == null) return null;
    const months = {
      'Jan': 1, 'Feb': 2, 'Mar': 3, 'Apr': 4, 'May': 5, 'Jun': 6,
      'Jul': 7, 'Aug': 8, 'Sep': 9, 'Oct': 10, 'Nov': 11, 'Dec': 12,
    };
    final month = months[m.group(1)];
    if (month == null) return null;
    return DateTime.tryParse(
      '${m.group(6)}-${month.toString().padLeft(2, '0')}-'
      '${m.group(2)!.padLeft(2, '0')}T'
      '${m.group(3)!.padLeft(2, '0')}:${m.group(4)}:${m.group(5)}',
    );
  }

  /// 解析逻辑的测试入口：`--grepable` 输出不含网络依赖，
  /// 单独暴露以便在无 SMB 服务端的环境下验证解析正确性。
  @visibleForTesting
  static List<RemoteEntry> parseGrepableForTest(String raw, String parent) =>
      _parseGrepable(raw, parent);

  @visibleForTesting
  static DateTime? parseDateForTest(String raw) => _parseDate(raw);

  @override
  Future<RemoteQuery<bool>> upload(
    String localPath,
    String remotePath, {
    void Function(int done, int total)? onProgress,
  }) async {
    final local = File(localPath);
    if (!await local.exists()) {
      return _fail(false, '本地文件不存在：$localPath');
    }
    final total = await local.length();
    // smbclient 不提供可靠的上传进度；先报 0，完成后再报满，
    // 不伪造中间进度值。
    onProgress?.call(0, total);
    final dir = _sharePath(_dirname(remotePath));
    final result = await _run([
      _service,
      if (dir.isNotEmpty) '--directory=$dir',
      '--command=put "${_q(localPath)}" "${_q(_basename(remotePath))}"',
    ]).catchError((Object e) => ProcessResult(0, 1, '', '$e'));
    if (result == null) return _fail(false, '未找到 smbclient');
    if (result.exitCode != 0) return _fail(false, _explain(result));
    onProgress?.call(total, total);
    return const RemoteQuery.ok(true);
  }

  @override
  Future<RemoteQuery<bool>> download(
    String remotePath,
    String localPath, {
    void Function(int done, int total)? onProgress,
  }) async {
    final dir = _sharePath(_dirname(remotePath));
    onProgress?.call(0, 0);
    final result = await _run([
      _service,
      if (dir.isNotEmpty) '--directory=$dir',
      '--command=get "${_q(_basename(remotePath))}" "${_q(localPath)}"',
    ]).catchError((Object e) => ProcessResult(0, 1, '', '$e'));
    if (result == null) return _fail(false, '未找到 smbclient');
    if (result.exitCode != 0) return _fail(false, _explain(result));
    final file = File(localPath);
    final size = await file.exists() ? await file.length() : 0;
    onProgress?.call(size, size);
    return const RemoteQuery.ok(true);
  }

  @override
  Future<RemoteQuery<bool>> delete(String path) async {
    final target = _sharePath(path);
    if (target.isEmpty) {
      // 共享根不允许删除：那会把整个共享清空。
      return _fail(false, '不允许删除共享根目录');
    }
    final result = await _run([
      _service,
      '--command=del "${_q(target)}"',
    ]).catchError((Object e) => ProcessResult(0, 1, '', '$e'));
    if (result == null) return _fail(false, '未找到 smbclient');
    if (result.exitCode != 0) return _fail(false, _explain(result));
    return const RemoteQuery.ok(true);
  }

  @override
  Future<RemoteQuery<bool>> createDirectory(String path) async {
    final target = _sharePath(path);
    if (target.isEmpty) return const RemoteQuery.ok(true);
    // 逐级创建，已存在时忽略错误（smbclient 的 mkdir 不幂等）。
    final segments = target.split('/').where((s) => s.isNotEmpty).toList();
    final builder = <String>[];
    for (final seg in segments) {
      builder.add(seg);
      await _run([
        _service,
        '--command=mkdir "${_q(builder.join('/'))}"',
      ]).catchError((Object e) => ProcessResult(0, 1, '', '$e'));
    }
    // 创建后用 ls 复核，避免把「部分创建成功」当成完全成功。
    final check = await _run([
      _service,
      '--command=ls "${_q(target)}"',
    ]).catchError((Object e) => ProcessResult(0, 1, '', '$e'));
    if (check == null) return _fail(false, '未找到 smbclient');
    if (check.exitCode != 0) {
      return _fail(false, '目录创建后校验失败：${_explain(check)}');
    }
    return const RemoteQuery.ok(true);
  }

  @override
  Future<RemoteQuery<RemoteShare?>> share(
    String path, {
    Duration expires = const Duration(days: 7),
  }) {
    // SMB 没有服务端分享链接能力——如实返回失败，不拼接假的 smb:// 地址
    // 冒充「分享链接」（那需要对方同网段且有凭据，等于没分享）。
    return Future.value(_fail<RemoteShare?>(
      null,
      'SMB 共享不支持生成下载链接：请改用 WebDAV/S3/OneDrive 等支持分享的存储',
    ));
  }

  @override
  void close() {
    // 无长连接可释放：每次操作都是独立进程。
  }

  static String _dirname(String path) {
    final normalized = path.replaceAll(RegExp(r'^/+'), '');
    final idx = normalized.lastIndexOf('/');
    return idx <= 0 ? '' : normalized.substring(0, idx);
  }

  /// 转义 smbclient 命令解释器中的路径参数。
  ///
  /// smbclient 的 `-c` 自身解析命令，双引号内的 `"` 可闭合并注入子命令
  /// （如 `del`）。这里拒绝控制字符与换行，并转义反斜杠与双引号。
  static String _q(String value) {
    for (final unit in value.runes) {
      if (unit < 0x20 || unit == 0x7F) {
        throw ArgumentError.value(value, 'path', '路径含控制字符');
      }
    }
    return value.replaceAll('\\', '\\\\').replaceAll('"', '\\"');
  }

  static String _basename(String path) {
    final normalized = path.replaceAll(RegExp(r'/+$'), '');
    final idx = normalized.lastIndexOf('/');
    return idx < 0 ? normalized : normalized.substring(idx + 1);
  }
}
