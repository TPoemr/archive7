import 'dart:io';

/// 调用操作系统的默认文件关联打开器。
///
/// 这类操作只负责把真实路径交给桌面环境；调用方仍需先确认文件存在。
/// 返回值表示启动器是否成功接受请求，而不是目标应用是否完成打开。
class SystemOpenService {
  const SystemOpenService._();

  static Future<void> open(String path) async {
    if (path.isEmpty) {
      throw const FileSystemException('文件路径为空');
    }
    final file = File(path);
    final directory = Directory(path);
    if (!await file.exists() && !await directory.exists()) {
      throw FileSystemException('文件不存在', path);
    }

    ProcessResult result;
    if (Platform.isLinux) {
      result = await Process.run('xdg-open', [path]);
      if (result.exitCode != 0) {
        result = await Process.run('gio', ['open', path]);
      }
    } else if (Platform.isMacOS) {
      result = await Process.run('open', [path]);
    } else if (Platform.isWindows) {
      result = await Process.run('explorer.exe', [path]);
    } else {
      throw UnsupportedError('当前平台没有可用的系统文件打开器');
    }

    if (result.exitCode != 0) {
      final detail = '${result.stderr}'.trim().isEmpty
          ? '${result.stdout}'.trim()
          : '${result.stderr}'.trim();
      throw ProcessException(
        '系统打开器',
        [path],
        detail,
        result.exitCode,
      );
    }
  }

  /// 用系统浏览器打开官方 HTTPS 页面（不读取本地文件、不执行下载）。
  static Future<void> openUrl(String url) async {
    final uri = Uri.tryParse(url);
    if (uri == null || uri.scheme != 'https' || !uri.hasAuthority) {
      throw ArgumentError.value(url, 'url', '只允许 HTTPS 官方页面');
    }
    ProcessResult result;
    if (Platform.isLinux) {
      result = await Process.run('xdg-open', [url]);
      if (result.exitCode != 0) {
        result = await Process.run('gio', ['open', url]);
      }
    } else if (Platform.isMacOS) {
      result = await Process.run('open', [url]);
    } else if (Platform.isWindows) {
      result =
          await Process.run('rundll32', ['url.dll,FileProtocolHandler', url]);
    } else {
      throw UnsupportedError('当前平台没有可用的浏览器启动器');
    }
    if (result.exitCode != 0) {
      throw ProcessException('浏览器', [url], '${result.stderr}', result.exitCode);
    }
  }
}
