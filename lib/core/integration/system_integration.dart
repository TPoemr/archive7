import 'dart:convert';
import 'dart:io';

/// 系统集成服务：注册应用到桌面环境。
///
/// 覆盖三项能力：
/// 1. **右键菜单** —— 写入归档类型的 MIME 关联 + `.desktop` 的 `MimeType`，
///    使 Nautilus / Dolphin / 文件管理器右键归档文件时出现「用 ARCHIVE 7 打开」
/// 2. **文件管理器扩展** —— 生成 Nautilus 扩展脚本，右键菜单额外提供
///    「解压到此处」「校验完整性」
/// 3. **拖拽打包** —— 由应用窗口内的原生 DropTarget 接收文件
///
/// **权限策略**：系统目录（`/usr/share`）需要 root，本服务只写**用户级** XDG 路径
/// （`~/.local/share/...`），无需提权即可生效，且完全可逆。
class SystemIntegrationService {
  const SystemIntegrationService();

  static bool? _nautilusPythonCache;

  /// 测试用的数据目录覆盖。
  static String? dataHomeOverride;

  /// 测试或安装脚本使用可执行文件路径覆盖。
  static String? executablePathOverride;

  /// 应用 ID。
  static const appId = 'com.archive7.studio';

  /// 应用可执行文件路径。
  static String get executablePath =>
      executablePathOverride ?? Platform.resolvedExecutable;

  /// 启动器路径：桌面入口直接启动当前安装的可执行文件。
  static String get launcherPath => executablePath;

  /// 应用图标路径。
  static String get iconPath {
    final exe = executablePath.replaceAll('\\', '/');
    final slash = exe.lastIndexOf('/');
    if (slash > 0) {
      final bundled = '${exe.substring(0, slash)}/resources/archive7.png';
      if (File(bundled).existsSync()) return bundled;
    }
    final home = Platform.environment['HOME'] ?? '';
    return '$home/.local/share/icons/hicolor/256x256/apps/archive7.png';
  }

  /// 用户级 XDG 数据目录。
  static String get dataHome {
    final override = dataHomeOverride;
    if (override != null && override.isNotEmpty) return override;
    final xdg = Platform.environment['XDG_DATA_HOME'];
    if (xdg != null && xdg.isNotEmpty) return xdg;
    final home = Platform.environment['HOME'] ?? '/tmp';
    return '$home/.local/share';
  }

  /// 用户级 applications 目录。
  static String get applicationsDir => '$dataHome/applications';

  /// 用户级 mime packages 目录。
  static String get mimePackagesDir => '$dataHome/mime/packages';

  /// 用户级 Nautilus 扩展目录。
  static String get nautilusExtDir => '$dataHome/nautilus-python/extensions';

  /// Nautilus 用户脚本目录（不依赖 nautilus-python）。
  static String get nautilusScriptsDir => '$dataHome/nautilus/scripts';

  /// 桌面文件路径。
  static String get desktopFile => '$applicationsDir/archive7.desktop';

  /// MIME 定义文件路径。
  static String get mimeFile => '$mimePackagesDir/com.archive7.studio.xml';

  /// Nautilus 扩展脚本路径。
  static String get nautilusScript => '$nautilusExtDir/archive7.py';

  static String get extractScript => '$nautilusScriptsDir/ARCHIVE 7 - 解压到此处';

  static String get testScript => '$nautilusScriptsDir/ARCHIVE 7 - 校验完整性';

  static String get compressScript => '$nautilusScriptsDir/ARCHIVE 7 - 压缩';

  /// 归档类型的 MIME 列表（用于 `.desktop` 的 MimeType 字段）。
  static const List<String> archiveMimeTypes = [
    'application/x-7z-compressed',
    'application/zip',
    'application/x-rar',
    'application/x-tar',
    'application/gzip',
    'application/x-bzip2',
    'application/x-xz',
    'application/zstd',
    'application/x-iso9660-image',
    'application/vnd.ms-cab-compressed',
    'application/x-lzh-compressed',
    'application/x-arj',
    'application/x-cpio',
    'application/x-rpm',
    'application/x-debian-package',
    'application/vnd.ms-wim',
    'application/x-compress',
    'application/x-lzma',
    'application/x-xar',
    'application/x-iso9660-image',
  ];

  /// 安装全部系统集成组件。
  ///
  /// [enableContextMenu] / [enableFileManagerExt] / [enableDragDrop]
  /// 分别控制三项能力；未启用的项会从产物中移除。
  InstallResult install({
    bool enableContextMenu = true,
    bool enableFileManagerExt = true,
    bool enableDragDrop = true,
  }) {
    if (Platform.isWindows) {
      return _installWindows(enableContextMenu: enableContextMenu);
    }
    final installed = <String>[];
    try {
      _ensureDirs();

      if (enableContextMenu) {
        _writeMimeDefinition();
        installed.add('mime');
      } else {
        _delete(mimeFile);
      }

      _writeDesktopFile(
        enableContextMenu: enableContextMenu,
      );
      installed.add('desktop');

      if (enableFileManagerExt) {
        _writeNautilusExtension();
        _writeNautilusScripts();
        installed.add('nautilus');
        installed.add('nautilus-scripts');
      } else {
        _delete(nautilusScript);
        _delete(extractScript);
        _delete(testScript);
        _delete(compressScript);
      }

      _refreshMimeDatabase();
      if (enableContextMenu) _setDefaultAssociations();

      return InstallResult(ok: true, installed: installed);
    } catch (e) {
      return InstallResult(ok: false, error: '$e');
    }
  }

  /// 卸载全部系统集成组件。
  InstallResult uninstall() {
    if (Platform.isWindows) return _uninstallWindows();
    try {
      _delete(mimeFile);
      _delete(desktopFile);
      _delete(nautilusScript);
      _delete(extractScript);
      _delete(testScript);
      _delete(compressScript);
      _refreshMimeDatabase();
      return const InstallResult(ok: true, installed: []);
    } catch (e) {
      return InstallResult(ok: false, error: '$e');
    }
  }

  /// 检测当前安装状态。
  Map<String, bool> status() {
    if (Platform.isWindows) return _windowsStatus();
    final desktop = File(desktopFile);
    final desktopText = desktop.existsSync() ? desktop.readAsStringSync() : '';
    return {
      'desktop': desktopText.contains('Exec=$executablePath'),
      'mime': File(mimeFile).existsSync(),
      'nautilus': (File(nautilusScript).existsSync() &&
              _nautilusPythonAvailable()) ||
          (File(extractScript).existsSync() && File(testScript).existsSync()),
      'nautilus_scripts': File(extractScript).existsSync() &&
          File(testScript).existsSync() &&
          File(compressScript).existsSync(),
      'nautilus_python': _nautilusPythonAvailable(),
    };
  }

  // ── 内部实现 ────────────────────────────────────────────────

  static const _windowsExtensions = [
    '.7z',
    '.zip',
    '.rar',
    '.tar',
    '.gz',
    '.bz2',
    '.xz',
    '.zst',
    '.iso',
    '.cab',
    '.lzh',
    '.arj',
    '.cpio',
    '.rpm',
    '.deb',
    '.wim',
    '.lzma',
  ];

  InstallResult _installWindows({required bool enableContextMenu}) {
    try {
      _registerUrlScheme();
      if (enableContextMenu) {
        _installWindowsExplorerMenu();
        return const InstallResult(
            ok: true, installed: ['url_scheme', 'explorer']);
      }
      _uninstallWindowsExplorerMenu();
      return const InstallResult(ok: true, installed: ['url_scheme']);
    } catch (error) {
      return InstallResult(ok: false, error: '$error');
    }
  }

  void _installWindowsExplorerMenu() {
    final executable = executablePath.replaceAll('"', '');
    for (final extension in _windowsExtensions) {
      final key = _windowsKey(extension);
      _reg(['add', key, '/v', 'MUIVerb', '/d', 'ARCHIVE 7', '/f']);
      _reg(
          ['add', '$key\\Open', '/v', 'MUIVerb', '/d', '用 ARCHIVE 7 打开', '/f']);
      _reg([
        'add',
        '$key\\Open\\command',
        '/ve',
        '/d',
        '"$executable" "%1"',
        '/f'
      ]);
      _reg(['add', '$key\\Test', '/v', 'MUIVerb', '/d', '校验完整性', '/f']);
      _reg([
        'add',
        '$key\\Test\\command',
        '/ve',
        '/d',
        '"$executable" --test "%1"',
        '/f'
      ]);
      _reg(['add', '$key\\ExtractHere', '/v', 'MUIVerb', '/d', '解压到此处', '/f']);
      _reg([
        'add',
        '$key\\ExtractHere\\command',
        '/ve',
        '/d',
        '"$executable" --extract-here "%1"',
        '/f'
      ]);
    }
  }

  void _registerUrlScheme() {
    const key = r'HKCU\Software\Classes\archive7';
    final executable = executablePath.replaceAll('"', '');
    _reg(['add', key, '/ve', '/d', 'URL:ARCHIVE 7 Protocol', '/f']);
    _reg(['add', key, '/v', 'URL Protocol', '/d', '', '/f']);
    _reg([
      'add',
      '$key\\shell\\open\\command',
      '/ve',
      '/d',
      '"$executable" "%1"',
      '/f',
    ]);
  }

  void _uninstallWindowsExplorerMenu() {
    for (final extension in _windowsExtensions) {
      _reg(['delete', _windowsKey(extension), '/f'], ignoreMissing: true);
    }
  }

  InstallResult _uninstallWindows() {
    try {
      _uninstallWindowsExplorerMenu();
      _reg(['delete', r'HKCU\Software\Classes\archive7', '/f'],
          ignoreMissing: true);
      return const InstallResult(ok: true, installed: []);
    } catch (error) {
      return InstallResult(ok: false, error: '$error');
    }
  }

  Map<String, bool> _windowsStatus() {
    var installed = true;
    for (final extension in _windowsExtensions) {
      if (!_windowsKeyExists(_windowsKey(extension))) {
        installed = false;
        break;
      }
    }
    return {
      'desktop': true,
      'explorer': installed,
      'url_scheme': _windowsKeyExists(r'HKCU\Software\Classes\archive7'),
      'mime': installed,
      'windows': true
    };
  }

  String _windowsKey(String extension) =>
      'HKCU\\Software\\Classes\\SystemFileAssociations\\$extension\\shell\\ARCHIVE7';

  bool _windowsKeyExists(String key) =>
      Process.runSync('reg.exe', ['query', key]).exitCode == 0;

  void _reg(List<String> arguments, {bool ignoreMissing = false}) {
    final result = Process.runSync('reg.exe', arguments);
    if (result.exitCode != 0 && !ignoreMissing) {
      throw ProcessException(
          'reg.exe', arguments, '${result.stderr}', result.exitCode);
    }
  }

  void _ensureDirs() {
    for (final d in [
      applicationsDir,
      mimePackagesDir,
      nautilusExtDir,
      nautilusScriptsDir,
    ]) {
      final dir = Directory(d);
      if (!dir.existsSync()) dir.createSync(recursive: true);
    }
  }

  /// 写入 MIME 定义（把归档类型关联到本应用）。
  void _writeMimeDefinition() {
    final builder = StringBuffer()
      ..writeln('<?xml version="1.0" encoding="UTF-8"?>')
      ..writeln(
          '<mime-info xmlns="http://www.freedesktop.org/standards/shared-mime-info">')
      ..writeln('  <mime-type type="application/x-archive7">')
      ..writeln('    <comment>ARCHIVE 7 归档</comment>')
      ..writeln('    <glob pattern="*.7z"/>')
      ..writeln('    <glob pattern="*.zip"/>')
      ..writeln('    <glob pattern="*.rar"/>')
      ..writeln('    <glob pattern="*.tar"/>')
      ..writeln('    <glob pattern="*.tar.gz"/>')
      ..writeln('    <glob pattern="*.tar.bz2"/>')
      ..writeln('    <glob pattern="*.tar.xz"/>')
      ..writeln('    <glob pattern="*.tgz"/>')
      ..writeln('    <glob pattern="*.iso"/>')
      ..writeln('    <glob pattern="*.cab"/>')
      ..writeln('    <glob pattern="*.lzh"/>')
      ..writeln('    <glob pattern="*.arj"/>')
      ..writeln('    <glob pattern="*.cpio"/>')
      ..writeln('    <glob pattern="*.rpm"/>')
      ..writeln('    <glob pattern="*.deb"/>')
      ..writeln('    <glob pattern="*.wim"/>')
      ..writeln('    <glob pattern="*.zst"/>')
      ..writeln('    <glob pattern="*.lzma"/>')
      ..writeln('  </mime-type>')
      ..writeln('</mime-info>');

    File(mimeFile).writeAsStringSync(builder.toString());
  }

  /// 写入 `.desktop` 文件。
  ///
  /// 关键字段：
  /// - `MimeType=` —— 让文件管理器把归档文件关联到本应用（右键菜单）
  /// - `Actions=` + `Actions/ExtractHere;` —— 右键菜单的额外动作
  void _writeDesktopFile({
    required bool enableContextMenu,
  }) {
    final exec = launcherPath.isNotEmpty ? launcherPath : executablePath;

    final builder = StringBuffer()
      ..writeln('[Desktop Entry]')
      ..writeln('Type=Application')
      ..writeln('Name=ARCHIVE 7')
      ..writeln('GenericName=归档工作台')
      ..writeln('Comment=基于 7-Zip 的跨平台归档工作台 — 压缩、解压、校验、哈希')
      ..writeln('Exec=$exec %F')
      ..writeln('Path=${_appDir()}')
      ..writeln('Icon=$iconPath')
      ..writeln('Terminal=false')
      ..writeln('Categories=Utility;Archiving;Compression;FileTools;GTK;')
      ..writeln('Keywords=archive;zip;7z;compress;extract;归档;压缩;解压;')
      ..writeln('StartupNotify=true')
      ..writeln('StartupWMClass=archive7');

    if (enableContextMenu) {
      builder
        ..writeln('MimeType=${archiveMimeTypes.join(';')};')
        ..writeln('Actions=ExtractHere;TestArchive;Compress;');
    }

    if (enableContextMenu) {
      // 右键动作：解压到此处
      builder
        ..writeln('')
        ..writeln('[Desktop Action ExtractHere]')
        ..writeln('Name=用 ARCHIVE 7 解压到此处')
        ..writeln('Exec=$exec --extract-here %F')
        ..writeln('Icon=$iconPath');

      // 右键动作：校验完整性
      builder
        ..writeln('')
        ..writeln('[Desktop Action TestArchive]')
        ..writeln('Name=用 ARCHIVE 7 校验完整性')
        ..writeln('Exec=$exec --test %F')
        ..writeln('Icon=$iconPath');

      builder
        ..writeln('')
        ..writeln('[Desktop Action Compress]')
        ..writeln('Name=添加到 ARCHIVE 7 压缩包')
        ..writeln('Exec=$exec --compress %F')
        ..writeln('Icon=$iconPath');
    }

    File(desktopFile).writeAsStringSync(builder.toString());
  }

  /// 写入 Nautilus 扩展脚本。
  ///
  /// Nautilus 4.x 的 Python 扩展在归档文件的右键菜单里追加两项：
  /// 「用 ARCHIVE 7 解压到此处」「用 ARCHIVE 7 校验完整性」。
  ///
  /// 说明：若系统未安装 `nautilus-python`，该脚本不会被加载，
  /// 但 `.desktop` 的 Actions 仍会提供同等能力（右键菜单里的
  /// 「用 ARCHIVE 7 解压到此处」来自那里）。
  void _writeNautilusExtension() {
    final executable = jsonEncode(executablePath);
    final script = '''
# ARCHIVE 7 —— Nautilus 扩展
#
# 在归档文件的右键菜单中追加「用 ARCHIVE 7 解压到此处」与
# 「用 ARCHIVE 7 校验完整性」。
#
# 需要 nautilus-python（Ubuntu: python3-nautilus）。
# 未安装时扩展不会加载，但 .desktop 的 Actions 仍提供同等功能。

import os
import subprocess

import gi

gi.require_version("Nautilus", "4.0")
from gi.repository import GObject, Nautilus

ARCHIVE7_EXECUTABLE = $executable

ARCHIVE_MIMES = (
    "application/x-7z-compressed",
    "application/zip",
    "application/x-rar",
    "application/x-tar",
    "application/gzip",
    "application/x-bzip2",
    "application/x-xz",
    "application/zstd",
    "application/x-iso9660-image",
    "application/vnd.ms-cab-compressed",
)


class Archive7Extension(GObject.GObject, Nautilus.MenuProvider):
    def _make_item(self, name, script, files):
        paths = [
            f.get_location().get_path()
            for f in files
            if f.get_location() is not None
        ]
        paths = [p for p in paths if p]
        if not paths:
            return None
        item = Nautilus.MenuItem(
            name=name,
            label=name,
            tip=name,
        )
        item.connect("activate", self._on_activate, script, paths)
        return item

    def _on_activate(self, _item, script, paths):
        subprocess.Popen([ARCHIVE7_EXECUTABLE, script] + paths)

    def get_background_items(self, *args):
        return []

    def get_file_items(self, files):
        if not files:
            return []
        first = files[0]
        if first.get_uri_scheme() != "file":
            return []
        items = []
        compress = self._make_item(
            "\u6dfb\u52a0\u5230 ARCHIVE 7 \u538b\u7f29\u5305",
            "--compress",
            files
        )
        if compress is not None:
            items.append(compress)

        mime = first.get_mime_type()
        if mime in ARCHIVE_MIMES:
            extract = self._make_item(
                "\u7528 ARCHIVE 7 \u89e3\u538b\u5230\u6b64\u5904",
                "--extract-here",
                files,
            )
            if extract is not None:
                items.append(extract)

            test = self._make_item(
                "\u7528 ARCHIVE 7 \u6821\u9a8c\u5b8c\u6574\u6027",
                "--test",
                files,
            )
            if test is not None:
                items.append(test)

        return items
''';
    File(nautilusScript).writeAsStringSync(script);
  }

  void _writeNautilusScripts() {
    final exe = executablePath.replaceAll('"', r'\"');
    Directory(nautilusScriptsDir).createSync(recursive: true);
    File(extractScript).writeAsStringSync('''#!/bin/sh
IFS='
'
set -- \$NAUTILUS_SCRIPT_SELECTED_FILE_PATHS
exec "$exe" --extract-here "\$@"
''');
    File(testScript).writeAsStringSync('''#!/bin/sh
IFS='
'
set -- \$NAUTILUS_SCRIPT_SELECTED_FILE_PATHS
exec "$exe" --test "\$@"
''');
    File(compressScript).writeAsStringSync('''#!/bin/sh
IFS='
'
set -- \$NAUTILUS_SCRIPT_SELECTED_FILE_PATHS
exec "$exe" --compress "\$@"
''');
    Process.runSync(
      'chmod',
      ['755', extractScript, testScript, compressScript],
    );
  }

  /// 刷新 MIME 数据库（让新增的 glob 立即生效）。
  void _refreshMimeDatabase() {
    try {
      // 无该命令时忽略（不影响 .desktop 生效）
      Process.runSync('update-mime-database', [dataHome]);
    } catch (_) {
      // 忽略
    }
  }

  void _setDefaultAssociations() {
    if (Platform.environment['FLUTTER_TEST'] == 'true') return;
    for (final mime in archiveMimeTypes.toSet()) {
      try {
        Process.runSync(
          'xdg-mime',
          ['default', 'archive7.desktop', mime],
        );
      } catch (_) {
        // 某些最小桌面环境没有 xdg-mime，不影响 `.desktop` 本身。
      }
    }
  }

  bool _nautilusPythonAvailable() {
    if (_nautilusPythonCache != null) return _nautilusPythonCache!;
    try {
      final r = Process.runSync('python3', [
        '-c',
        'import gi;gi.require_version("Nautilus","4.0");'
            'from gi.repository import Nautilus',
      ]);
      return _nautilusPythonCache = r.exitCode == 0;
    } catch (_) {
      return _nautilusPythonCache = false;
    }
  }

  void _delete(String path) {
    try {
      final f = File(path);
      if (f.existsSync()) f.deleteSync();
    } catch (_) {
      // 忽略
    }
  }

  String _appDir() {
    final exe = executablePath.replaceAll('\\', '/');
    final slash = exe.lastIndexOf('/');
    return slash > 0 ? exe.substring(0, slash) : '.';
  }
}

/// 系统集成安装结果。
class InstallResult {
  /// 是否成功。
  final bool ok;

  /// 已安装的组件（`mime` / `desktop` / `nautilus`）。
  final List<String> installed;

  /// 错误信息。
  final String? error;

  const InstallResult({
    required this.ok,
    this.installed = const [],
    this.error,
  });
}
