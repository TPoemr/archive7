import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../crypto/a7_digest.dart';
import '../search/bundled_tool_resolver.dart';
import '../state/app_paths.dart';
import 'tool_pin.dart';

/// 外部工具（rar / arj / dpkg-deb / lha）的自动安装。
///
/// 安全模型（三层，缺一不可）：
/// 1. **传输层**：只允许 HTTPS，拒绝明文源；
/// 2. **完整性层**：下载后强制校验字节数与 SHA-256，不符即删除并拒绝安装，
///    绝不「校验失败仍继续解包」；
/// 3. **信任来源层**：摘要必须来自 [ToolPins]（Arch 官方包经 PGP 签名验证）
///    或已签名清单；无摘要锚点的工具按 TOFU 处理，先记录后校验。
///
/// 摘要清单可放在 `${dataDir}/tools/manifest.json` + `.sig` 覆盖内置值，
/// 由同一把 Ed25519 公钥验签——这样上游版本更新时无需重新发布应用。
class ToolInstallerService {
  const ToolInstallerService._();

  /// 测试缝：非 null 时替代真实 HTTP 客户端。
  static http.Client? clientOverride;

  /// 测试缝：非 null 时替代数据目录（隔离 TOFU 与清单文件）。
  static String? dataDirOverride;

  static String get _dataDir => dataDirOverride ?? AppPaths.ensureDataDir();

  static File get _manifestFile => File('$_dataDir/tools/manifest.json');
  static File get _manifestSigFile => File('$_dataDir/tools/manifest.sig');
  static File get _tofuFile => File('$_dataDir/tools/tofu.json');

  /// 读取本地签名清单；不存在或验签失败时返回 null（回落到内置摘要表）。
  static Future<ToolPinManifest?> loadSignedManifest({
    required String publicKeyHex,
  }) async {
    try {
      if (!await _manifestFile.exists()) return null;
      final sig = (await _manifestSigFile.exists())
          ? (await _manifestSigFile.readAsString()).trim()
          : '';
      if (sig.isEmpty) return null;
      final decoded = jsonDecode(await _manifestFile.readAsString());
      final manifest = ToolPinManifest.parse(decoded);
      if (manifest == null) return null;
      if (!manifest.verify(publicKeyHex, signatureOverride: sig)) return null;
      return manifest;
    } catch (_) {
      return null;
    }
  }

  /// 无签名清单时使用内置表。
  static ToolPin? _resolvePin(String name, ToolPinManifest? manifest) {
    final fromManifest = manifest?.pins[name];
    if (fromManifest != null) return fromManifest;
    return ToolPins.builtin[name];
  }

  /// 安装 rar。
  ///
  /// [force] 为 true 时忽略"已存在"短路，强制重新下载并校验——
  /// 用于重新验证已装工具有效性，或摘要清单更新后重新核对。
  static Future<String> installRar({String? publicKeyHex, bool force = false}) async {
    if (!force) {
      final existing = BundledToolResolver.execute('rar');
      if (existing != null) return existing;
    }
    return _install(name: 'rar', publicKeyHex: publicKeyHex);
  }

  static Future<String> installOptional(
    String tool, {
    String? publicKeyHex,
    bool force = false,
  }) async {
    if (!force) {
      final existing = BundledToolResolver.execute(tool);
      if (existing != null) return existing;
    }
    // 是否可装有 _install 内的摘要查找决定，便于签名清单扩展工具集。
    return _install(name: tool, publicKeyHex: publicKeyHex);
  }

  /// 统一安装流程：查摘要 → 下载 → 校验 → 解包安装。
  static Future<String> _install({
    required String name,
    String? publicKeyHex,
  }) async {
    ToolPinManifest? manifest;
    if (publicKeyHex != null && publicKeyHex.length == 64) {
      manifest = await loadSignedManifest(publicKeyHex: publicKeyHex);
    }
    final pin = _resolvePin(name, manifest);
    if (pin == null) {
      throw UnsupportedError('没有 $name 的可信摘要，拒绝自动安装');
    }
    if (pin.trust == ToolTrust.none) {
      throw UnsupportedError('$name 未配置摘要来源，拒绝自动安装');
    }

    final uri = Uri.parse(pin.url);
    if (uri.scheme != 'https') {
      throw const HttpException('工具下载必须使用 HTTPS');
    }

    final client = clientOverride ?? http.Client();
    try {
      final response = await client
          .get(uri)
          .timeout(const Duration(seconds: 120));
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw HttpException('$name 下载失败：HTTP ${response.statusCode}');
      }
      final bytes = response.bodyBytes;
      await _verifyArtifact(name, bytes, pin);

      final isTarball = pin.url.endsWith('.tar.gz') || pin.url.endsWith('.tgz');
      final temp = await Directory.systemTemp.createTemp('a7_tool_install_');
      try {
        return isTarball
            ? await _unpackRar(bytes, temp)
            : await _unpackArchPackage(name, bytes, temp);
      } finally {
        try {
          await temp.delete(recursive: true);
        } catch (_) {}
      }
    } finally {
      if (clientOverride == null) client.close();
    }
  }

  /// 校验字节数与 SHA-256；TOFU 工具首次下载时登记摘要。
  static Future<void> _verifyArtifact(
    String name,
    List<int> bytes,
    ToolPin pin,
  ) async {
    final actualSha = A7Digest.sha256(bytes);

    // 已固定摘要（PGP 验证或清单指定）：必须严格匹配。
    if (pin.isPinned) {
      if (bytes.length != pin.sizeBytes) {
        throw const ToolIntegrityException('工件大小与摘要清单不符，已拒绝安装');
      }
      if (actualSha.toLowerCase() != pin.sha256.toLowerCase()) {
        throw const ToolIntegrityException('SHA-256 与摘要清单不符，工件可能被替换');
      }
      return;
    }

    // TOFU：首��下载登记，之后内容变化即拒绝。
    final recorded = await _readTofu(name);
    if (recorded == null) {
      await _writeTofu(name, actualSha, bytes.length);
      return;
    }
    if (recorded.sha256.toLowerCase() != actualSha.toLowerCase() ||
        recorded.size != bytes.length) {
      throw const ToolIntegrityException(
        '内容与首次下载记录不一致，可能上游已更新或被篡改；'
        '如确认上游正常升级，请删除 tools/tofu.json 中对应条目后重试',
      );
    }
  }

  static Future<({String sha256, int size})?> _readTofu(String name) async {
    try {
      if (!await _tofuFile.exists()) return null;
      final decoded = jsonDecode(await _tofuFile.readAsString());
      if (decoded is! Map) return null;
      final entry = decoded[name];
      if (entry is! Map) return null;
      final sha = entry['sha256']?.toString() ?? '';
      final size = int.tryParse(entry['size']?.toString() ?? '') ?? 0;
      if (sha.length != 64 || size <= 0) return null;
      return (sha256: sha, size: size);
    } catch (_) {
      return null;
    }
  }

  static Future<void> _writeTofu(String name, String sha256, int size) async {
    try {
      final file = _tofuFile;
      await file.parent.create(recursive: true);
      Map<String, Object?> data = {};
      if (await file.exists()) {
        final decoded = jsonDecode(await file.readAsString());
        if (decoded is Map) data = decoded.cast<String, Object?>();
      }
      data[name] = {
        'sha256': sha256.toLowerCase(),
        'size': size,
        'recordedAt': DateTime.now().toUtc().toIso8601String(),
      };
      await file.writeAsString(jsonEncode(data));
    } catch (_) {
      // 记录失败不阻断安装：最坏退化为「下次重新登记」。
    }
  }

  /// rarlab 的 tar.gz：解出 `rar/rar` 与授权文件。
  static Future<String> _unpackRar(List<int> bytes, Directory temp) async {
    final archive = File('${temp.path}/rar.tar.gz');
    await archive.writeAsBytes(bytes, flush: true);
    // -m：不恢复修改时间。某些文件系统（只读时间戳、容器卷）会因 utime
    // 失败导致整个解包中止，而工具包无需保留原始时间戳。
    final unpack =
        await Process.run('tar', ['-xzmf', archive.path, '-C', temp.path]);
    if (unpack.exitCode != 0) {
      throw ProcessException('tar', [archive.path], '${unpack.stderr}');
    }
    File? source;
    for (final candidate in [
      File('${temp.path}/rar/rar'),
      File('${temp.path}/rar'),
    ]) {
      if (candidate.existsSync()) {
        source = candidate;
        break;
      }
    }
    if (source == null) throw const FileSystemException('RAR 包中未找到 rar');
    final targetDir = Directory('$_dataDir/tools/rar/bin');
    await targetDir.create(recursive: true);
    final target = File('${targetDir.path}/rar');
    await source.copy(target.path);
    await Process.run('chmod', ['755', target.path]);
    final licenseRoot = Directory('$_dataDir/tools/rar');
    for (final name in ['license.txt', 'readme.txt']) {
      final file = File('${temp.path}/rar/$name');
      if (await file.exists()) {
        await file.copy('${licenseRoot.path}/$name');
      }
    }
    return target.path;
  }

  /// Arch 包：解出 `usr/bin/<tool>` 与依赖的 `.so`。
  static Future<String> _unpackArchPackage(
    String tool,
    List<int> bytes,
    Directory temp,
  ) async {
    final package = File('${temp.path}/tool.pkg.tar.zst');
    await package.writeAsBytes(bytes, flush: true);
    final unpack =
        await Process.run('bsdtar', ['-xf', package.path, '-C', temp.path, '-m']);
    if (unpack.exitCode != 0) {
      throw ProcessException('bsdtar', [package.path], '${unpack.stderr}');
    }
    final source = File('${temp.path}/usr/bin/$tool');
    if (!await source.exists()) {
      throw FileSystemException('工具包中未找到 $tool');
    }
    final targetDir = Directory('$_dataDir/tools/optional/bin');
    await targetDir.create(recursive: true);
    final target = File('${targetDir.path}/$tool');
    await source.copy(target.path);
    await Process.run('chmod', ['755', target.path]);

    final libDir = Directory('$_dataDir/tools/optional/lib');
    await libDir.create(recursive: true);
    final packageLib = Directory('${temp.path}/usr/lib');
    if (await packageLib.exists()) {
      await for (final entity in packageLib.list(followLinks: false)) {
        if (entity is File && entity.path.contains('.so')) {
          await entity.copy('${libDir.path}/${entity.path.split('/').last}');
        } else if (entity is Link && entity.path.contains('.so')) {
          // 符号链接目标必须指向解包目录内，拒绝 ../ 或绝对路径。
          final targetPath = entity.targetSync();
          if (targetPath.startsWith('/') ||
              targetPath.split('/').contains('..')) {
            throw FileSystemException('工具包含越界符号链接', entity.path);
          }
          await Link('${libDir.path}/${entity.path.split('/').last}')
              .create(targetPath.split('/').last);
        }
      }
    }
    return target.path;
  }
}

/// 工件完整性校验失败（大小或 SHA-256 不符）。
class ToolIntegrityException implements Exception {
  const ToolIntegrityException(this.message);

  final String message;

  @override
  String toString() => message;
}
