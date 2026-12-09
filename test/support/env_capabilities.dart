// 环境能力探测：让「依赖特定内核/文件系统能力」的测试在缺能力时
// 明确 SKIP 并说明原因，而不是伪装成 FAIL。
//
// 为什么需要这个：
// - 受限容器里没有 /dev/fuse、ext3 未开 acl、capability 被裁剪、
//   且常以 root 运行（root 无视权限位，导致「制造权限失败」的用例失效）；
// - 这些条件下测试失败并不代表代码有缺陷，但混在 FAIL 里会淹没有效信号，
//   也会让 CI 长期挂红、逐渐被无视。
//
// 用法：
//   test('...', () { ... }, skip: Cap.reasonIfNoAcl);
//   或 skip: Cap.fuse ? null : '缺少 /dev/fuse';
import 'dart:io';

class Cap {
  Cap._();

  static bool? _fuse;
  static bool? _acl;
  static bool? _mtime;

  /// 探测用的根目录。
  ///
  /// 必须与测试实际使用的目录一致：`/tmp` 常是 tmpfs（支持 ACL），
  /// 而测试可能跑在 `TMPDIR` 指向的 ext3/ext4 上——两者能力可能不同，
  /// 用错目录会导致「探测说支持、实际不支持」的误判。
  static Directory _probeRoot() {
    final tmpdir = Platform.environment['TMPDIR'];
    if (tmpdir != null && tmpdir.isNotEmpty) {
      final d = Directory(tmpdir);
      if (d.existsSync()) return d;
    }
    return Directory.systemTemp;
  }

  /// `/dev/fuse` 是否可用（ZIP/TAR 实时挂载测试依赖）。
  ///
  /// **不要用「试开文件」判断**：`/dev/fuse` 需要 `O_RDWR` 打开，
  /// 而 Dart 的 [FileMode] 没有 RDWR（`append` 是 O_WRONLY），
  /// 试开必然失败——即使设备可用。这里改用不依赖打开模式的内核事实：
  /// 设备节点存在 + fuse 已注册（`/sys/fs/fuse` 或 `/proc/filesystems`）。
  static bool get fuse {
    _fuse ??= () {
      try {
        if (!File('/dev/fuse').existsSync()) return false;
        if (Directory('/sys/fs/fuse').existsSync()) return true;
        final fs = File('/proc/filesystems');
        if (!fs.existsSync()) return false;
        return fs.readAsStringSync().contains('fuse');
      } catch (_) {
        return false;
      }
    }();
    return _fuse!;
  }

  /// POSIX ACL 是否可设置（取决于文件系统挂载选项，ext3 默认未开）。
  ///
  /// 必须用**非当前用户**的 UID 探测：`setfacl -m u:0:rw` 对 root 是 no-op，
  /// 会返回 0 造成「支持 ACL」的误判，而实际给其他用户授权时才暴露失败。
  static bool get acl {
    _acl ??= () {
      final tmp = _probeRoot().createTempSync('a7cap_acl_');
      try {
        final f = File('${tmp.path}/f')..writeAsStringSync('x');
        final r = Process.runSync('setfacl', ['-m', 'u:1000:rw', f.path]);
        return r.exitCode == 0;
      } catch (_) {
        return false;
      } finally {
        try {
          tmp.deleteSync(recursive: true);
        } catch (_) {}
      }
    }();
    return _acl!;
  }

  /// 能否修改文件 mtime（受 capability 与挂载选项影响）。
  static bool get mtime {
    _mtime ??= () {
      final tmp = _probeRoot().createTempSync('a7cap_mtime_');
      try {
        final f = File('${tmp.path}/f')..writeAsStringSync('x');
        final r = Process.runSync(
          'touch',
          ['-d', '2020-01-01T00:00:00', f.path],
        );
        return r.exitCode == 0;
      } catch (_) {
        return false;
      } finally {
        try {
          tmp.deleteSync(recursive: true);
        } catch (_) {}
      }
    }();
    return _mtime!;
  }

  /// 是否以 root 运行。
  ///
  /// root 会无视权限位，因此「把目录设为只读以制造写失败」这类用例
  /// 在 root 下无法成立，必须跳过而不是判失败。
  static bool get isRoot => Platform.environment['USER'] == 'root' ||
      _uidZero();

  static bool _uidZero() {
    try {
      final r = Process.runSync('id', ['-u']);
      return (r.stdout as String).trim() == '0';
    } catch (_) {
      return false;
    }
  }

  /// 权限语义测试需要：非 root（否则权限位无效）。
  static String? get reasonIfRootPrivileged =>
      isRoot ? '以 root 运行，权限位限制对 root 无效' : null;

  static String? get reasonIfNoFuse =>
      fuse ? null : '缺少可用的 /dev/fuse（容器常见）';

  static String? get reasonIfNoAcl =>
      acl ? null : '文件系统未启用 POSIX ACL（ext3 默认关闭）';

  static String? get reasonIfNoMtime =>
      mtime ? null : '当前环境不允许修改文件 mtime（capability 受限）';
}
