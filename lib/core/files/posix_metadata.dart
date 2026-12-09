import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// `.a7-meta/metadata.json` 清单中的一条 POSIX 元数据记录。
class PosixMetaEntry {
  PosixMetaEntry({
    required this.path,
    required this.type,
    required this.mode,
    required this.uid,
    required this.gid,
    required this.atime,
    required this.mtime,
    this.symlink,
    this.hardlinkGroup,
    this.acl,
    this.xattrs,
  });

  /// 归档内相对路径（与 7-Zip 存储的条目路径一致）。
  final String path;

  /// file / dir / symlink。
  final String type;
  final String mode;
  final int uid;
  final int gid;

  /// epoch 秒。
  final int atime;
  final int mtime;
  final String? symlink;
  final int? hardlinkGroup;

  /// getfacl 文本（仅扩展 ACL 才记录）。
  final String? acl;

  /// 名称 → `0s<base64>` 编码值（排除 system.posix_acl_*）。
  final Map<String, String>? xattrs;

  Map<String, dynamic> toJson() => {
        'path': path,
        'type': type,
        'mode': mode,
        'uid': uid,
        'gid': gid,
        'atime': atime,
        'mtime': mtime,
        if (symlink != null) 'symlink': symlink,
        if (hardlinkGroup != null) 'hardlinkGroup': hardlinkGroup,
        if (acl != null) 'acl': acl,
        if (xattrs != null && xattrs!.isNotEmpty) 'xattrs': xattrs,
      };

  static PosixMetaEntry? fromJson(Map<String, dynamic> j) {
    final path = j['path'];
    final type = j['type'];
    final mode = j['mode'];
    if (path is! String || type is! String || mode is! String) return null;
    return PosixMetaEntry(
      path: path,
      type: type,
      mode: mode,
      uid: (j['uid'] as num?)?.toInt() ?? 0,
      gid: (j['gid'] as num?)?.toInt() ?? 0,
      atime: (j['atime'] as num?)?.toInt() ?? 0,
      mtime: (j['mtime'] as num?)?.toInt() ?? 0,
      symlink: j['symlink'] as String?,
      hardlinkGroup: (j['hardlinkGroup'] as num?)?.toInt(),
      acl: j['acl'] as String?,
      xattrs: (j['xattrs'] as Map?)?.map(
        (k, v) => MapEntry('$k', '$v'),
      ),
    );
  }
}

/// 恢复失败的一条诊断：失败阶段、原因与可执行建议。
class PosixMetaRestoreIssue {
  const PosixMetaRestoreIssue({
    required this.path,
    required this.stage,
    required this.detail,
    required this.advice,
  });

  final String path;

  /// mode / owner / times / acl / xattr / hardlink / symlink / missing。
  final String stage;
  final String detail;
  final String advice;

  String describe() => '$path [$stage] $detail（$advice）';
}

class PosixMetaRestoreReport {
  PosixMetaRestoreReport();

  int entries = 0;
  int aclApplied = 0;
  int xattrApplied = 0;
  int hardlinkGroups = 0;
  int symlinks = 0;
  final List<PosixMetaRestoreIssue> issues = [];

  bool get hasIssues => issues.isNotEmpty;

  String summary() {
    final base = 'POSIX 元数据已恢复 $entries 项'
        '（ACL $aclApplied · xattr $xattrApplied · '
        '硬链接组 $hardlinkGroups · 符号链接 $symlinks）';
    if (issues.isEmpty) return base;
    final head = issues.take(3).map((i) => i.describe()).join('；');
    final more = issues.length > 3 ? '；另有 ${issues.length - 3} 项失败' : '';
    return '$base；${issues.length} 项失败：$head$more';
  }
}

/// 7z/ZIP 的 POSIX 元数据清单（`.a7-meta/metadata.json`）。
///
/// 7z/ZIP 格式本身不保存 ACL/xattr/硬链接关系。压缩时把真实元数据
/// 写入归档内的清单文件，解压时按顺序恢复：
/// mode/uid/gid/时间 → ACL → xattr → 硬链接 → 符号链接。
/// 任何一步失败都记录明确诊断，绝不静默丢失。
class PosixMetadataService {
  static const manifestDirName = '.a7-meta';
  static const manifestFileName = 'metadata.json';
  static const schemaVersion = 1;
  static const _batchSize = 400;

  /// 采集 [inputs] 的 POSIX 元数据，生成临时 `.a7-meta` 目录。
  ///
  /// 返回的 `metaDir` 可直接追加进 7-Zip 压缩输入；为 null 表示
  /// 采集失败（原因在 warnings 中），调用方应继续压缩但明确告知。
  static Future<({String? metaDir, List<String> warnings})> capture(
    List<String> inputs,
  ) async {
    final warnings = <String>[];
    if (!Platform.isLinux && !Platform.isMacOS) {
      return (
        metaDir: null,
        warnings: ['POSIX 元数据清单仅支持 Linux/macOS，本次未写入'],
      );
    }

    // 归档内相对路径 → 磁盘绝对路径。7-Zip 对绝对路径输入只保留
    //  basename，目录输入保留 `目录名/内部相对路径`。
    final relToAbs = <String, String>{};
    for (final input in inputs) {
      final abs = p.normalize(p.absolute(input));
      final base = p.basename(abs);
      final type = FileSystemEntity.typeSync(abs, followLinks: false);
      if (type == FileSystemEntityType.notFound) {
        warnings.add('输入不存在，元数据未采集：$abs');
        continue;
      }
      if (type == FileSystemEntityType.directory) {
        relToAbs[base] = abs;
        await for (final e
            in Directory(abs).list(recursive: true, followLinks: false)) {
          final rel = p.join(base, p.relative(e.path, from: abs));
          relToAbs[rel] = e.path;
        }
      } else {
        relToAbs[base] = abs;
      }
    }
    if (relToAbs.isEmpty) {
      return (metaDir: null, warnings: [...warnings, '没有可采集的输入']);
    }

    final paths = relToAbs.values.toList();
    final statByPath = await _batchStat(paths, warnings);
    final aclByPath = await _batchAcl(paths, warnings);
    final xattrByPath = await _batchXattr(paths, warnings);

    // 硬链接分组：同 (dev, ino) 且 nlink > 1 的常规文件。
    final groupByKey = <String, int>{};
    final entries = <PosixMetaEntry>[];
    for (final rel in relToAbs.keys) {
      final abs = relToAbs[rel]!;
      final st = statByPath[abs];
      if (st == null) {
        warnings.add('stat 失败，元数据缺失：$abs');
        continue;
      }
      final type = FileSystemEntity.typeSync(abs, followLinks: false);
      String kind;
      String? linkTarget;
      int? group;
      if (type == FileSystemEntityType.link) {
        kind = 'symlink';
        try {
          linkTarget = Link(abs).targetSync();
        } catch (_) {
          warnings.add('无法读取符号链接目标：$abs');
        }
      } else if (type == FileSystemEntityType.directory) {
        kind = 'dir';
      } else {
        kind = 'file';
        if (st.nlink > 1) {
          final key = '${st.dev}:${st.ino}';
          group = groupByKey.putIfAbsent(key, () => groupByKey.length);
        }
      }
      entries.add(PosixMetaEntry(
        path: rel,
        type: kind,
        mode: st.mode,
        uid: st.uid,
        gid: st.gid,
        atime: st.atime,
        mtime: st.mtime,
        symlink: linkTarget,
        hardlinkGroup: group,
        acl: aclByPath[abs],
        xattrs: xattrByPath[abs],
      ));
    }

    final manifest = {
      'schema': schemaVersion,
      'generator': 'ARCHIVE 7',
      'createdAt': DateTime.now().toUtc().toIso8601String(),
      'filenameEncoding': 'utf-8',
      'entries': entries.map((e) => e.toJson()).toList(),
    };
    final tmp = await Directory.systemTemp.createTemp('a7_meta_');
    final metaDir = Directory(p.join(tmp.path, manifestDirName))
      ..createSync(recursive: true);
    File(p.join(metaDir.path, manifestFileName))
        .writeAsStringSync(const JsonEncoder.withIndent('  ').convert(manifest));
    return (metaDir: metaDir.path, warnings: warnings);
  }

  /// 解压目录中存在清单时按顺序恢复元数据，随后删除清单目录。
  /// 不存在清单返回 null（普通归档，无操作）。
  static Future<PosixMetaRestoreReport?> restoreIfPresent(
    String targetDir,
  ) async {
    final manifestFile =
        File(p.join(targetDir, manifestDirName, manifestFileName));
    if (!manifestFile.existsSync()) return null;
    final report = PosixMetaRestoreReport();
    List<PosixMetaEntry> entries;
    try {
      final j = jsonDecode(manifestFile.readAsStringSync());
      if (j is! Map || j['schema'] != schemaVersion) {
        report.issues.add(const PosixMetaRestoreIssue(
          path: manifestFileName,
          stage: 'manifest',
          detail: '清单 schema 版本不受支持',
          advice: '请用创建该归档的 ARCHIVE 7 版本解压',
        ));
        return report;
      }
      entries = (j['entries'] as List? ?? [])
          .whereType<Map>()
          .map((e) => PosixMetaEntry.fromJson(e.cast<String, dynamic>()))
          .whereType<PosixMetaEntry>()
          .toList();
    } catch (e) {
      report.issues.add(PosixMetaRestoreIssue(
        path: manifestFileName,
        stage: 'manifest',
        detail: '清单解析失败：$e',
        advice: '归档可能在传输中损坏，请校验完整性',
      ));
      return report;
    }

    // 路径安全：拒绝绝对路径与穿越，绝不写解压目录之外。
    final safe = <PosixMetaEntry>[];
    for (final e in entries) {
      final norm = p.normalize(e.path);
      if (p.isAbsolute(norm) || norm == '..' || norm.startsWith('../')) {
        report.issues.add(PosixMetaRestoreIssue(
          path: e.path,
          stage: 'manifest',
          detail: '清单路径越界，已拒绝',
          advice: '该归档可能被篡改，请运行安全扫描',
        ));
        continue;
      }
      safe.add(e);
    }

    String absOf(PosixMetaEntry e) => p.join(targetDir, e.path);
    final present = safe
        .where((e) =>
            FileSystemEntity.typeSync(absOf(e), followLinks: false) !=
            FileSystemEntityType.notFound)
        .toList();
    for (final e in safe) {
      if (!present.contains(e)) {
        report.issues.add(PosixMetaRestoreIssue(
          path: e.path,
          stage: 'missing',
          detail: '条目未解压出来（可能被冲突策略跳过）',
          advice: '用“覆盖全部”重新解压可恢复该条目的元数据',
        ));
      }
    }

    // 1) 符号链接：校验/重建目标。
    for (final e in present.where((e) => e.type == 'symlink')) {
      final abs = absOf(e);
      final want = e.symlink;
      if (want == null) continue;
      try {
        final isLink =
            FileSystemEntity.typeSync(abs, followLinks: false) ==
                FileSystemEntityType.link;
        if (!isLink || Link(abs).targetSync() != want) {
          if (FileSystemEntity.typeSync(abs, followLinks: false) !=
              FileSystemEntityType.notFound) {
            File(abs).deleteSync();
          }
          Link(abs).createSync(want, recursive: true);
        }
        report.symlinks++;
      } catch (err) {
        report.issues.add(PosixMetaRestoreIssue(
          path: e.path,
          stage: 'symlink',
          detail: '$err',
          advice: '检查目标目录写权限',
        ));
      }
    }

    final regular = present.where((e) => e.type != 'symlink').toList();

    // 2) mode / uid / gid / 时间。
    final current = await _batchStat(
      regular.map(absOf).toList(),
      const [],
    );
    for (final e in regular) {
      final abs = absOf(e);
      report.entries++;
      final isDir = e.type == 'dir';
      final chmod = await _run('chmod', [e.mode, abs]);
      if (chmod.exitCode != 0) {
        report.issues.add(PosixMetaRestoreIssue(
          path: e.path,
          stage: 'mode',
          detail: chmod.stderr.trim(),
          advice: isDir ? '检查目录写权限' : '检查文件所有权与写权限',
        ));
      }
      final cur = current[abs];
      if (cur == null || cur.uid != e.uid || cur.gid != e.gid) {
        final chown = await _run('chown', ['${e.uid}:${e.gid}', abs]);
        if (chown.exitCode != 0) {
          report.issues.add(PosixMetaRestoreIssue(
            path: e.path,
            stage: 'owner',
            detail: 'uid/gid ${e.uid}:${e.gid} 设置失败：${chown.stderr.trim()}',
            advice: '修改所有者需要 root 权限；可用 sudo 重跑或接受当前所有者',
          ));
        }
      }
    }
    // 时间按 (atime, mtime) 分组批量 touch，减少子进程数量。
    final timeGroups = <String, List<String>>{};
    for (final e in present) {
      timeGroups
          .putIfAbsent('${e.atime}:${e.mtime}', () => [])
          .add(absOf(e));
    }
    for (final key in timeGroups.keys) {
      final parts = key.split(':');
      final atime = parts[0];
      final mtime = parts[1];
      final files = timeGroups[key]!;
      for (final chunk in _chunks(files)) {
        final a = await _run('touch', ['-h', '-a', '-d', '@$atime', ...chunk]);
        final m = await _run('touch', ['-h', '-m', '-d', '@$mtime', ...chunk]);
        if (a.exitCode != 0 || m.exitCode != 0) {
          for (final f in chunk) {
            report.issues.add(PosixMetaRestoreIssue(
              path: p.relative(f, from: targetDir),
              stage: 'times',
              detail: (a.exitCode != 0 ? a.stderr : m.stderr).trim(),
              advice: '检查文件是否存在及目录写权限',
            ));
          }
        }
      }
    }

    // 3) ACL：相同 ACL 文本的条目批量 setfacl。
    final aclGroups = <String, List<String>>{};
    for (final e in regular) {
      if (e.acl != null && e.acl!.trim().isNotEmpty) {
        aclGroups.putIfAbsent(e.acl!, () => []).add(absOf(e));
      }
    }
    for (final acl in aclGroups.keys) {
      final tmp = await File('${Directory.systemTemp.path}/'
              'a7_acl_${DateTime.now().microsecondsSinceEpoch}')
          .create();
      try {
        tmp.writeAsStringSync(acl.endsWith('\n') ? acl : '$acl\n');
        for (final chunk in _chunks(aclGroups[acl]!)) {
          final r = await _run('setfacl', ['--set-file=${tmp.path}', ...chunk]);
          if (r.exitCode == 0) {
            report.aclApplied += chunk.length;
          } else {
            for (final f in chunk) {
              report.issues.add(PosixMetaRestoreIssue(
                path: p.relative(f, from: targetDir),
                stage: 'acl',
                detail: r.stderr.trim(),
                advice: '文件系统需支持 ACL（ext4/xfs/btrfs 默认支持）；'
                    '设置他人 ACL 条目需要文件所有权',
              ));
            }
          }
        }
      } finally {
        if (tmp.existsSync()) tmp.deleteSync();
      }
    }

    // 4) xattr：按 (名称, 值) 分组批量 setfattr。
    final xattrGroups = <String, List<String>>{};
    for (final e in regular) {
      final xs = e.xattrs;
      if (xs == null) continue;
      for (final name in xs.keys) {
        xattrGroups
            .putIfAbsent('$name\u0000${xs[name]}', () => [])
            .add(absOf(e));
      }
    }
    for (final key in xattrGroups.keys) {
      final sep = key.indexOf('\u0000');
      final name = key.substring(0, sep);
      final value = key.substring(sep + 1);
      for (final chunk in _chunks(xattrGroups[key]!)) {
        final r =
            await _run('setfattr', ['-n', name, '-v', value, '--', ...chunk]);
        if (r.exitCode == 0) {
          report.xattrApplied += chunk.length;
        } else {
          final privileged =
              name.startsWith('security.') || name.startsWith('trusted.');
          for (final f in chunk) {
            report.issues.add(PosixMetaRestoreIssue(
              path: p.relative(f, from: targetDir),
              stage: 'xattr',
              detail: '$name 设置失败：${r.stderr.trim()}',
              advice: privileged
                  ? 'security.*/trusted.* 扩展属性需要 root/CAP_SYS_ADMIN'
                  : 'user.* 扩展属性需要文件所有权且文件系统开启 xattr',
            ));
          }
        }
      }
    }

    // 5) 硬链接：组内以首个条目为基准重建链接关系。
    final hardGroups = <int, List<PosixMetaEntry>>{};
    for (final e in regular) {
      final g = e.hardlinkGroup;
      if (g != null) hardGroups.putIfAbsent(g, () => []).add(e);
    }
    for (final g in hardGroups.keys) {
      final members = hardGroups[g]!;
      if (members.length < 2) continue;
      final rep = absOf(members.first);
      var ok = true;
      for (final e in members.skip(1)) {
        final abs = absOf(e);
        final r = await _run('ln', ['-f', rep, abs]);
        if (r.exitCode != 0) {
          ok = false;
          report.issues.add(PosixMetaRestoreIssue(
            path: e.path,
            stage: 'hardlink',
            detail: r.stderr.trim(),
            advice: '硬链接要求同一文件系统且目标可写',
          ));
        }
      }
      if (ok) report.hardlinkGroups++;
    }

    // 清单是应用内部元数据，恢复后从解压产物中移除。
    try {
      Directory(p.join(targetDir, manifestDirName)).deleteSync(recursive: true);
    } catch (_) {}
    return report;
  }

  // ── 内部工具 ──────────────────────────────────────────────

  static Future<ProcessResult> _run(String exe, List<String> args) async {
    try {
      return await Process.run(
        exe,
        args,
        environment: {...Platform.environment, 'LC_ALL': 'C'},
        stdoutEncoding: utf8,
        stderrEncoding: utf8,
      );
    } catch (e) {
      return ProcessResult(0, 127, '', '$exe 不可用：$e');
    }
  }

  static Iterable<List<T>> _chunks<T>(List<T> list) sync* {
    for (var i = 0; i < list.length; i += _batchSize) {
      yield list.sublist(
        i,
        i + _batchSize > list.length ? list.length : i + _batchSize,
      );
    }
  }

  static Future<Map<String, _Stat>> _batchStat(
    List<String> paths,
    List<String> warnings,
  ) async {
    final out = <String, _Stat>{};
    for (final chunk in _chunks(paths)) {
      final r = await _run('stat', ['-c', '%n|%a|%u|%g|%X|%Y|%h|%i|%d', ...chunk]);
      if (r.exitCode != 0 && '${r.stdout}'.trim().isEmpty) {
        warnings.add('stat 不可用，所有权/硬链接信息未采集');
        return out;
      }
      for (final line in '${r.stdout}'.split('\n')) {
        if (line.trim().isEmpty) continue;
        final parts = line.split('|');
        if (parts.length < 8) continue;
        out[parts[0]] = _Stat(
          mode: parts[1],
          uid: int.tryParse(parts[2]) ?? 0,
          gid: int.tryParse(parts[3]) ?? 0,
          atime: int.tryParse(parts[4]) ?? 0,
          mtime: int.tryParse(parts[5]) ?? 0,
          nlink: int.tryParse(parts[6]) ?? 1,
          ino: int.tryParse(parts[7]) ?? 0,
          dev: parts.length > 8 ? parts[8] : '0',
        );
      }
    }
    return out;
  }

  /// 仅记录扩展 ACL（命名用户/组条目或 default ACL），基础三段
  /// 权限已由 mode 表达，避免清单膨胀。
  static Future<Map<String, String>> _batchAcl(
    List<String> paths,
    List<String> warnings,
  ) async {
    final out = <String, String>{};
    var toolMissing = false;
    for (final chunk in _chunks(paths)) {
      final r = await _run('getfacl', ['-p', '--absolute-names', '--', ...chunk]);
      if (r.exitCode == 127) {
        toolMissing = true;
        break;
      }
      String? current;
      final buf = StringBuffer();
      void flush() {
        if (current == null) return;
        final text = buf.toString().trim();
        final extended = text.split('\n').any((l) =>
            RegExp(r'^(user|group):[^:]+:').hasMatch(l) ||
            l.startsWith('default:'));
        if (extended) out[current] = text;
      }

      for (final line in '${r.stdout}'.split('\n')) {
        if (line.startsWith('# file: ')) {
          flush();
          current = line.substring(8).trim();
          buf.clear();
        } else if (line.startsWith('#') || line.trim().isEmpty) {
          continue;
        } else if (current != null) {
          buf.writeln(line);
        }
      }
      flush();
    }
    if (toolMissing) warnings.add('getfacl 不可用，ACL 未采集（安装 acl 包后可保留）');
    return out;
  }

  static Future<Map<String, Map<String, String>>> _batchXattr(
    List<String> paths,
    List<String> warnings,
  ) async {
    final out = <String, Map<String, String>>{};
    var toolMissing = false;
    for (final chunk in _chunks(paths)) {
      final r = await _run(
        'getfattr',
        ['-d', '-m', '-', '-e', 'base64', '--absolute-names', '--', ...chunk],
      );
      if (r.exitCode == 127) {
        toolMissing = true;
        break;
      }
      String? current;
      for (final line in '${r.stdout}'.split('\n')) {
        if (line.startsWith('# file: ')) {
          current = line.substring(8).trim();
        } else if (current != null && line.contains('=')) {
          final idx = line.indexOf('=');
          final name = line.substring(0, idx);
          // ACL 的 xattr 表示与清单 acl 字段重复，跳过。
          if (name.startsWith('system.posix_acl_')) continue;
          (out[current] ??= {})[name] = line.substring(idx + 1);
        }
      }
    }
    if (toolMissing) {
      warnings.add('getfattr 不可用，xattr 未采集（安装 attr 包后可保留）');
    }
    return out;
  }
}

class _Stat {
  const _Stat({
    required this.mode,
    required this.uid,
    required this.gid,
    required this.atime,
    required this.mtime,
    required this.nlink,
    required this.ino,
    required this.dev,
  });

  final String mode;
  final int uid;
  final int gid;
  final int atime;
  final int mtime;
  final int nlink;
  final int ino;
  final String dev;
}