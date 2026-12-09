import 'dart:convert';
import 'dart:io';

class FilePermissionSnapshot {
  final String path;
  final String mode;
  final int uid;
  final int gid;
  final String owner;
  final String group;
  final String acl;
  final Map<String, String> xattrs;

  const FilePermissionSnapshot({
    required this.path,
    required this.mode,
    required this.uid,
    required this.gid,
    required this.owner,
    required this.group,
    required this.acl,
    required this.xattrs,
  });
}

class FilePermissionService {
  const FilePermissionService._();

  static bool get supported => Platform.isLinux;

  static Future<FilePermissionSnapshot> inspect(String path) async {
    final mode = await _runText('stat', ['-c', '%a:%u:%g:%U:%G', path]);
    final parts = mode.split(':');
    if (parts.length < 5) {
      throw FileSystemException('无法读取权限信息', path);
    }
    final acl = await _runText('getfacl', ['-cp', path], allowFailure: true);
    final xattrs = <String, String>{};
    final rawAttrs = await _runText(
      'getfattr',
      ['-d', '-m', '-', '--absolute-names', '--encoding=base64', path],
      allowFailure: true,
    );
    for (final line in const LineSplitter().convert(rawAttrs)) {
      if (!line.startsWith('user.')) continue;
      final equal = line.indexOf('=');
      if (equal < 0) continue;
      var value = line.substring(equal + 1);
      if (value.startsWith('0s')) {
        try {
          value = utf8.decode(base64.decode(value.substring(2)));
        } catch (_) {}
      }
      xattrs[line.substring(0, equal)] = value;
    }
    return FilePermissionSnapshot(
      path: path,
      mode: parts[0],
      uid: int.tryParse(parts[1]) ?? 0,
      gid: int.tryParse(parts[2]) ?? 0,
      owner: parts[3],
      group: parts[4],
      acl: acl,
      xattrs: xattrs,
    );
  }

  static Future<void> apply({
    required List<String> paths,
    String? mode,
    String? owner,
    String? group,
    String? acl,
    Map<String, String>? xattrs,
  }) async {
    if (!supported) throw UnsupportedError('当前平台没有 POSIX 权限编辑器');
    for (final path in paths) {
      if (mode != null && mode.trim().isNotEmpty) {
        await _run('chmod', [mode.trim(), path]);
      }
      if ((owner != null && owner.trim().isNotEmpty) ||
          (group != null && group.trim().isNotEmpty)) {
        final value = '${(owner ?? '').trim()}:${(group ?? '').trim()}';
        await _run('chown', [value, path]);
      }
      if (acl != null) {
        final proc = await Process.start('setfacl', ['--set-file=-', path]);
        proc.stdin.write(acl);
        await proc.stdin.close();
        final stderr = await utf8.decodeStream(proc.stderr);
        if (await proc.exitCode != 0) {
          throw ProcessException('setfacl', [path], stderr);
        }
      }
      if (xattrs != null) {
        for (final entry in xattrs.entries) {
          if (!entry.key.startsWith('user.')) {
            throw const FormatException('仅允许编辑 user.* 扩展属性');
          }
          await _run(
            'setfattr',
            ['-n', entry.key, '-v', entry.value, path],
          );
        }
      }
    }
  }

  static Future<String> _runText(
    String command,
    List<String> args, {
    bool allowFailure = false,
  }) async {
    final result = await Process.run(command, args);
    if (result.exitCode != 0 && !allowFailure) {
      throw ProcessException(
          command, args, '${result.stderr}', result.exitCode);
    }
    return '${result.stdout}';
  }

  static Future<void> _run(String command, List<String> args) async {
    final result = await Process.run(command, args);
    if (result.exitCode != 0) {
      throw ProcessException(
          command, args, '${result.stderr}', result.exitCode);
    }
  }
}
