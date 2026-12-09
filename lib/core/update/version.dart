// 语义化版本与版本比较。
//
// 更新检查的所有判断都建立在这里，因此这块必须严格：
// - 必须能比较 `1.2.3`、`1.2.3+27`、`1.2.3-beta.1` 这三种形式；
// - 预发布版本**低于**同号正式版（`1.0.0-beta` < `1.0.0`）；
// - 解析失败必须明确报错，绝不退化成「版本相同」（那会漏掉更新）。

/// 语义化版本（主.次.修订 + 可选预发布 + 可选构建号）。
class SemVer implements Comparable<SemVer> {
  const SemVer({
    required this.major,
    required this.minor,
    required this.patch,
    this.preRelease = const [],
    this.build = 0,
  });

  final int major;
  final int minor;
  final int patch;

  /// 预发布标识，如 `beta.1` 拆成 `['beta', '1']`。空表示正式版。
  final List<String> preRelease;

  /// 构建号（`+27` 中的 27）。不参与顺序比较，只用于判断「同版本重发布」。
  final int build;

  bool get isPreRelease => preRelease.isNotEmpty;

  /// 解析失败返回 null（调用方据此报错，而不是猜一个版本号）。
  static SemVer? tryParse(String raw) {
    final text = raw.trim();
    if (text.isEmpty) return null;
    // 允许前缀 v。
    final cleaned = text.startsWith('v') || text.startsWith('V')
        ? text.substring(1)
        : text;
    final match = RegExp(
      r'^(\d+)\.(\d+)\.(\d+)'
      r'(?:-([0-9A-Za-z.-]+))?'
      r'(?:\+(\d+|[0-9A-Za-z.-]+))?$',
    ).firstMatch(cleaned);
    if (match == null) return null;
    final major = int.tryParse(match.group(1)!);
    final minor = int.tryParse(match.group(2)!);
    final patch = int.tryParse(match.group(3)!);
    if (major == null || minor == null || patch == null) return null;
    if (major < 0 || minor < 0 || patch < 0) return null;
    final pre = match.group(4);
    final buildRaw = match.group(5);
    return SemVer(
      major: major,
      minor: minor,
      patch: patch,
      preRelease: pre == null || pre.isEmpty ? const [] : pre.split('.'),
      build: int.tryParse(buildRaw ?? '') ?? 0,
    );
  }

  static SemVer parse(String raw) {
    final v = tryParse(raw);
    if (v == null) throw FormatException('无法解析版本号：$raw');
    return v;
  }

  @override
  int compareTo(SemVer other) {
    if (major != other.major) return major.compareTo(other.major);
    if (minor != other.minor) return minor.compareTo(other.minor);
    if (patch != other.patch) return patch.compareTo(other.patch);
    // 正式版 > 预发布版。
    if (preRelease.isEmpty && other.preRelease.isNotEmpty) return 1;
    if (preRelease.isNotEmpty && other.preRelease.isEmpty) return -1;
    for (var i = 0; i < preRelease.length || i < other.preRelease.length; i++) {
      if (i >= preRelease.length) return -1;
      if (i >= other.preRelease.length) return 1;
      final a = preRelease[i];
      final b = other.preRelease[i];
      final na = int.tryParse(a);
      final nb = int.tryParse(b);
      if (na != null && nb != null) {
        final c = na.compareTo(nb);
        if (c != 0) return c;
        continue;
      }
      // 数字标识优先级低于字母标识（SemVer 规范 §11）。
      if (na != null && nb == null) return -1;
      if (na == null && nb != null) return 1;
      final c = a.compareTo(b);
      if (c != 0) return c;
    }
    // 构建号只在主.次.修订与预发布全都相同时才作为最后的区分依据。
    // 忽略它会使得「同版本号、更大构建号」的重发版被判为「已是最新」，
    // 而这类重发正是热修复常用的做法。
    return build.compareTo(other.build);
  }

  bool operator >(SemVer other) => compareTo(other) > 0;
  bool operator <(SemVer other) => compareTo(other) < 0;
  bool operator >=(SemVer other) => compareTo(other) >= 0;
  bool operator <=(SemVer other) => compareTo(other) <= 0;

  @override
  bool operator ==(Object other) =>
      other is SemVer && compareTo(other) == 0 && build == other.build;

  @override
  int get hashCode => Object.hash(
        major,
        minor,
        patch,
        Object.hashAll(preRelease),
        build,
      );

  /// 主.次.修订形式（不含预发布与构建号），用于「同主版本」等判断。
  String get base => '$major.$minor.$patch';

  @override
  String toString() {
    final pre = preRelease.isEmpty ? '' : '-${preRelease.join('.')}';
    final b = build > 0 ? '+$build' : '';
    return '$base$pre$b';
  }
}

/// 当前运行中的应用版本。
///
/// 与 `pubspec.yaml` 的 `version:` 保持一致；改版本时必须同步这里，
/// 否则更新检查会把自己判成旧版。
class AppVersion {
  const AppVersion._();

  static const String current = '7.14.0';

  static const int currentBuild = 95;

  static SemVer get currentSemVer => const SemVer(
        major: 7,
        minor: 14,
        patch: 0,
        build: currentBuild,
      );
}
