import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../crypto/a7_digest.dart';
import '../crypto/ed25519.dart';
import 'delta_patch.dart';
import 'release_config.dart';
import 'version.dart';

/// 相对于某个旧版本的可验证增量补丁。
class UpdateDelta {
  const UpdateDelta({
    required this.fromVersion,
    required this.url,
    required this.size,
    required this.sha256,
    required this.signature,
  });

  final String fromVersion;
  final String url;
  final int size;
  final String sha256;
  final String signature;
}

/// 更新清单中的一个平台产物。
class UpdateArtifact {
  const UpdateArtifact({
    required this.platform,
    required this.arch,
    required this.url,
    required this.size,
    required this.sha256,
    required this.signature,
    this.format = 'tar.gz',
    this.delta,
  });

  /// `linux` / `windows` / `macos` / `ohos`。
  final String platform;

  /// `x64` / `arm64` / `universal`。
  final String arch;
  final String url;
  final int size;

  /// 十六进制 SHA-256（小写）。
  final String sha256;

  /// 对**产物文件内容**的 Ed25519 签名（十六进制或 Base64）。
  final String signature;

  /// `tar.gz` / `zip` / `AppImage` / `hap`。
  final String format;

  /// 可选的增量补丁；缺失时客户端自动使用全量包。
  final UpdateDelta? delta;

  /// 是否适用于当前运行环境。
  bool get matchesHost =>
      platform == _hostPlatform && (arch == 'universal' || arch == _hostArch);

  /// 当前平台标签（`linux` / `windows` / `macos`）。
  ///
  /// 对外暴露是为了让调用方与测试能构造、断言「当前平台的产物」，
  /// 而不必在各处重复平台判断。
  @visibleForTesting
  static String get hostPlatformForTest => _hostPlatform;

  static String get _hostPlatform {
    if (Platform.isLinux) return 'linux';
    if (Platform.isWindows) return 'windows';
    if (Platform.isMacOS) return 'macos';
    return 'unknown';
  }

  static String get _hostArch {
    final arch = Platform.version; // 仅用于兜底日志
    // Dart 没有直接的 CPU 架构查询；用 `Platform.resolvedExecutable` 的 ELF 头判断。
    try {
      final raf = File(Platform.resolvedExecutable).openSync();
      try {
        final header = raf.readSync(64);
        if (Platform.isWindows && header.length >= 64) {
          final peOffset = header[60] |
              (header[61] << 8) |
              (header[62] << 16) |
              (header[63] << 24);
          if (peOffset >= 0 && peOffset <= raf.lengthSync() - 6) {
            raf.setPositionSync(peOffset + 4);
            final machine = peMachine(header, raf.readSync(2));
            if (machine == 0xAA64) return 'arm64';
            if (machine == 0x8664) return 'x64';
          }
        } else if (header.length >= 20) {
          // e_machine 位于 ELF 头偏移 18（小端）。
          final machine = header[18] | (header[19] << 8);
          if (machine == 0xB7) return 'arm64'; // AArch64
          if (machine == 0x3E) return 'x64'; // x86-64
        }
      } finally {
        raf.closeSync();
      }
    } catch (_) {}
    return arch.contains('arm64') ? 'arm64' : 'x64';
  }

  /// 从 DOS 头与 COFF 机器字段识别 PE 架构；非法输入返回 null。
  @visibleForTesting
  static int? peMachine(List<int> header, List<int> machineBytes) {
    if (header.length < 64 ||
        header[0] != 0x4D ||
        header[1] != 0x5A ||
        machineBytes.length != 2) {
      return null;
    }
    final peOffset = header[60] |
        (header[61] << 8) |
        (header[62] << 16) |
        (header[63] << 24);
    if (peOffset < 0) return null;
    return machineBytes[0] | (machineBytes[1] << 8);
  }
}

/// 更新清单解析结果。
class UpdateManifest {
  const UpdateManifest({
    required this.version,
    required this.releasedAt,
    required this.artifacts,
    this.notes = '',
    this.notesUrl = '',
    this.minVersion = '',
    this.mandatory = false,
    this.keyId = '',
  });

  final SemVer version;
  final DateTime? releasedAt;
  final List<UpdateArtifact> artifacts;
  final String notes;
  final String notesUrl;

  /// 低于该版本的应用必须升级（用于阻断有安全问题的旧版）。
  final String minVersion;
  final bool mandatory;

  /// 清单声明的签名密钥标识；用于校验「是否由预期密钥签名」。
  final String keyId;

  static UpdateManifest? tryParse(String raw) {
    try {
      final data = jsonDecode(raw);
      if (data is! Map) return null;
      final version = SemVer.tryParse(data['version']?.toString() ?? '');
      if (version == null) return null;
      final rawArtifacts = data['artifacts'];
      if (rawArtifacts is! List) return null;
      final artifacts = <UpdateArtifact>[];
      for (final item in rawArtifacts) {
        if (item is! Map) continue;
        final platform = item['platform']?.toString().trim() ?? '';
        final url = item['url']?.toString().trim() ?? '';
        final sha = item['sha256']?.toString().trim().toLowerCase() ?? '';
        final sig = item['signature']?.toString().trim() ?? '';
        final size = int.tryParse('${item['size'] ?? 0}') ?? 0;
        if (platform.isEmpty || url.isEmpty) continue;
        // 缺少校验材料的产物一律丢弃：宁可提示「无可用更新包」，
        // 也不能安装一个无法验证的文件。
        if (sha.length != 64 || sig.isEmpty) continue;
        if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(sha)) continue;
        UpdateDelta? delta;
        final rawDelta = item['delta'];
        if (rawDelta is Map) {
          final dSha =
              rawDelta['sha256']?.toString().trim().toLowerCase() ?? '';
          final dSig = rawDelta['signature']?.toString().trim() ?? '';
          final dUrl = rawDelta['url']?.toString().trim() ?? '';
          final from = rawDelta['fromVersion']?.toString().trim() ?? '';
          // 增量材料缺任何一项就当作不存在，绝不降级为「不校验」。
          if (dUrl.isNotEmpty &&
              from.isNotEmpty &&
              dSig.isNotEmpty &&
              RegExp(r'^[0-9a-f]{64}$').hasMatch(dSha)) {
            delta = UpdateDelta(
              fromVersion: from,
              url: dUrl,
              size: int.tryParse('${rawDelta['size'] ?? 0}') ?? 0,
              sha256: dSha,
              signature: dSig,
            );
          }
        }
        artifacts.add(UpdateArtifact(
          platform: platform,
          arch: item['arch']?.toString().trim() ?? 'universal',
          url: url,
          size: size,
          sha256: sha,
          signature: sig,
          format: item['format']?.toString().trim() ?? 'tar.gz',
          delta: delta,
        ));
      }
      if (artifacts.isEmpty) return null;
      return UpdateManifest(
        version: version,
        releasedAt: DateTime.tryParse(data['releasedAt']?.toString() ?? ''),
        artifacts: artifacts,
        notes: data['notes']?.toString() ?? '',
        notesUrl: data['notesUrl']?.toString() ?? '',
        minVersion: data['minVersion']?.toString() ?? '',
        mandatory: data['mandatory'] == true,
        keyId: data['keyId']?.toString() ?? '',
      );
    } catch (_) {
      return null;
    }
  }
}

/// 一次更新检查的结论。
class UpdateCheckResult {
  const UpdateCheckResult({
    required this.status,
    this.manifest,
    this.artifact,
    this.message = '',
  });

  final UpdateStatus status;
  final UpdateManifest? manifest;

  /// 当前平台可用的产物（可能为 null，表示有更新但无适配包）。
  final UpdateArtifact? artifact;
  final String message;

  bool get hasUpdate => status == UpdateStatus.available;
}

enum UpdateStatus {
  /// 已是最新版本。
  upToDate,

  /// 有可用更新且存在当前平台产物。
  available,

  /// 有新版本，但清单里没有当前平台的包。
  unsupportedPlatform,

  /// 检查失败（网络/解析/签名）。
  failed,
}

/// 下载与安装校验结果。
class UpdateDownloadResult {
  const UpdateDownloadResult({
    required this.ok,
    this.path = '',
    this.error = '',
    this.verifiedSignature = false,
    this.verifiedDigest = false,
  });

  final bool ok;
  final String path;
  final String error;

  /// 签名是否通过 Ed25519 验签。
  final bool verifiedSignature;

  /// 内容 SHA-256 是否与清单一致。
  final bool verifiedDigest;
}

/// 自动更新服务。
///
/// 安全模型（三层，缺一不可）：
/// 1. **清单来源**：只接受 HTTPS（除非显式允许本地测试）；
/// 2. **内容摘要**：下载后重算 SHA-256，必须与清单一致；
/// 3. **Ed25519 签名**：对产物内容的签名必须能被内置公钥验证。
///
/// 任一层失败都会删除已下载文件并返回失败——绝不把校验不过的包交给安装器。
class UpdateService {
  UpdateService({
    http.Client? client,
    String? manifestUrl,
    Map<String, String>? trustedKeys,
    bool allowInsecure = false,
  })  : _client = client,
        _manifestUrl = manifestUrl,
        _trustedKeys = trustedKeys ?? const {},
        _allowInsecure = allowInsecure;

  final http.Client? _client;
  final String? _manifestUrl;

  /// keyId → Ed25519 公钥（十六进制或 Base64）。空表示未配置信任根，
  /// 此时**拒绝**任何更新，而不是跳过验签。
  final Map<String, String> _trustedKeys;
  final bool _allowInsecure;

  /// 默认清单地址。Release 构建未注入生产地址时为空，检查更新会失败关闭。
  static const String defaultManifestUrl = ReleaseConfig.manifestUrl;

  /// 清单响应体积上限。
  static const int maxManifestBytes = 512 * 1024;

  /// 产物大小上限（2 GiB），防止磁盘被恶意清单撑爆。
  static const int maxArtifactBytes = 2 * 1024 * 1024 * 1024;

  /// 内置信任公钥集合（真实公钥见 [ReleaseConfig]）。
  ///
  /// 仍可被构建脚本或测试整体替换；为空时 [check] 会拒绝更新，绝不跳过验签。
  static Map<String, String> trustedKeys = ReleaseConfig.trustedKeys;

  Uri get manifestUri => Uri.parse(_manifestUrl ?? defaultManifestUrl);

  /// 是否允许明文 HTTP。
  ///
  /// 本地自建服务（127.0.0.1 / localhost / ::1）允许 HTTP；
  /// 任何远程地址仍然强制 HTTPS，不能因为本地开发而放宽远程安全要求。
  bool _allowsHttp(Uri uri) =>
      _allowInsecure ||
      uri.host == '127.0.0.1' ||
      uri.host == 'localhost' ||
      uri.host == '::1';

  bool get hasTrustedKey => (_trustedKeys.isNotEmpty || trustedKeys.isNotEmpty);

  String? _keyFor(String keyId) {
    if (_trustedKeys[keyId] != null) return _trustedKeys[keyId];
    if (trustedKeys[keyId] != null) return trustedKeys[keyId];
    // keyId 为空时只有一把钥匙可用，直接用它。
    if (keyId.isEmpty) {
      final all = {..._trustedKeys, ...trustedKeys};
      if (all.length == 1) return all.values.first;
    }
    return null;
  }

  /// 检查更新。
  Future<UpdateCheckResult> check({
    SemVer? current,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final now = current ?? AppVersion.currentSemVer;
    if (!hasTrustedKey) {
      return const UpdateCheckResult(
        status: UpdateStatus.failed,
        message: '未配置更新签名公钥，已拒绝检查更新（防止安装未验证的包）',
      );
    }
    final rawUri = _manifestUrl ?? defaultManifestUrl;
    if (rawUri.trim().isEmpty) {
      return const UpdateCheckResult(
        status: UpdateStatus.failed,
        message: '未配置更新清单地址，已拒绝检查更新',
      );
    }
    final uri = Uri.tryParse(rawUri);
    if (uri == null) {
      return const UpdateCheckResult(
        status: UpdateStatus.failed,
        message: '更新清单地址格式无效',
      );
    }
    if (uri.scheme != 'https' && !_allowsHttp(uri)) {
      return const UpdateCheckResult(
        status: UpdateStatus.failed,
        message: '更新清单必须使用 HTTPS（本地服务除外）',
      );
    }

    final c = _client ?? http.Client();
    try {
      final response = await c.get(uri).timeout(timeout);
      if (response.statusCode < 200 || response.statusCode >= 300) {
        return UpdateCheckResult(
          status: UpdateStatus.failed,
          message: '更新清单返回 HTTP ${response.statusCode}',
        );
      }
      if (response.bodyBytes.length > maxManifestBytes) {
        return const UpdateCheckResult(
          status: UpdateStatus.failed,
          message: '更新清单过大，已拒绝解析',
        );
      }
      final manifest = UpdateManifest.tryParse(response.body);
      if (manifest == null) {
        return const UpdateCheckResult(
          status: UpdateStatus.failed,
          message: '更新清单格式无效或缺少可验证的产物',
        );
      }

      // 强制升级：当前版本低于 minVersion 时，即使不小于最新版也要提示。
      final minRaw = manifest.minVersion;
      final minVersion = minRaw.isEmpty ? null : SemVer.tryParse(minRaw);
      final mustUpgrade = minVersion != null && now < minVersion;

      final artifact = manifest.artifacts
          .where((a) => a.matchesHost)
          .cast<UpdateArtifact?>()
          .firstWhere((a) => a != null, orElse: () => null);

      if (!(manifest.version > now) && !mustUpgrade) {
        return UpdateCheckResult(
          status: UpdateStatus.upToDate,
          manifest: manifest,
          artifact: artifact,
          message: '已是最新版本 ${now.toString()}',
        );
      }
      if (artifact == null) {
        return UpdateCheckResult(
          status: UpdateStatus.unsupportedPlatform,
          manifest: manifest,
          message: '新版本 ${manifest.version} 已发布，但没有适用于当前平台的更新包',
        );
      }
      return UpdateCheckResult(
        status: UpdateStatus.available,
        manifest: manifest,
        artifact: artifact,
        message: mustUpgrade
            ? '当前版本过低（要求至少 $minRaw），必须升级到 ${manifest.version}'
            : '发现新版本 ${manifest.version}',
      );
    } on TimeoutException {
      return const UpdateCheckResult(
        status: UpdateStatus.failed,
        message: '检查更新超时',
      );
    } catch (e) {
      return UpdateCheckResult(
        status: UpdateStatus.failed,
        message: '检查更新失败：$e',
      );
    } finally {
      if (_client == null) c.close();
    }
  }

  /// 下载并校验产物。
  ///
  /// [targetDir] 用于存放下载文件；校验失败时会把文件删除，
  /// 因此调用方拿到 `ok=false` 时磁盘上不会残留不可信的文件。
  Future<UpdateDownloadResult> downloadAndVerify({
    required UpdateArtifact artifact,
    required String targetDir,
    required String keyId,
    void Function(int done, int total)? onProgress,
    Duration timeout = const Duration(minutes: 10),
  }) async {
    final key = _keyFor(keyId);
    if (key == null) {
      return UpdateDownloadResult(
        ok: false,
        error: keyId.isEmpty ? '未配置可信公钥，无法校验签名' : '未知的签名密钥：$keyId',
      );
    }
    if (artifact.size > maxArtifactBytes) {
      return const UpdateDownloadResult(ok: false, error: '更新包体积超过上限');
    }
    final uri = Uri.tryParse(artifact.url);
    if (uri == null || !uri.hasAuthority) {
      return const UpdateDownloadResult(ok: false, error: '更新包地址无效');
    }
    if (uri.scheme != 'https' && !_allowsHttp(uri)) {
      return const UpdateDownloadResult(
        ok: false,
        error: '更新包必须通过 HTTPS 下载（本地服务除外）',
      );
    }

    final dir = Directory(targetDir);
    if (!await dir.exists()) await dir.create(recursive: true);
    final fileName = _fileNameOf(uri, artifact.format);
    final target = File('${dir.path}/$fileName');

    final c = _client ?? http.Client();
    try {
      final request = http.Request('GET', uri);
      final streamed = await c.send(request).timeout(timeout);
      if (streamed.statusCode < 200 || streamed.statusCode >= 300) {
        return UpdateDownloadResult(
          ok: false,
          error: '下载失败：HTTP ${streamed.statusCode}',
        );
      }
      final total = streamed.contentLength ?? artifact.size;
      final sink = target.openWrite();
      var done = 0;
      onProgress?.call(0, total);
      try {
        // 对整个响应流加超时，而不只是 send() 建连阶段：
        // 半开连接会让 await for 永久挂起。
        await for (final chunk in streamed.stream.timeout(timeout)) {
          sink.add(chunk);
          done += chunk.length;
          if (done > maxArtifactBytes) {
            await sink.close();
            await _safeDelete(target);
            return const UpdateDownloadResult(
              ok: false,
              error: '下载体积超过上限，已中止',
            );
          }
          onProgress?.call(done, total);
        }
      } finally {
        await sink.close();
      }

      if (artifact.size > 0 && done != artifact.size) {
        await _safeDelete(target);
        return UpdateDownloadResult(
          ok: false,
          error: '大小不符：清单 ${artifact.size} 字节，实际 $done 字节',
        );
      }

      // 流式摘要：不再把整包缓存在内存里（原 BytesBuilder 对 2 GiB 包需 >2 GiB 堆）。
      final digests = await A7Digest.computeFile(target.path, ['SHA-256']);
      final actualSha = digests['SHA-256'] ?? '';
      if (actualSha.toLowerCase() != artifact.sha256.toLowerCase()) {
        await _safeDelete(target);
        return const UpdateDownloadResult(
          ok: false,
          error: 'SHA-256 校验失败，文件可能被篡改',
        );
      }

      final verify = await Ed25519.verifyFromFile(
        path: target.path,
        signature: _decodeSignature(artifact.signature),
        publicKey: _decodeSignature(key),
      );
      if (!verify.ok) {
        await _safeDelete(target);
        return UpdateDownloadResult(
          ok: false,
          error: '签名校验失败：${verify.error}',
        );
      }

      return UpdateDownloadResult(
        ok: true,
        path: target.path,
        verifiedSignature: true,
        verifiedDigest: true,
      );
    } on TimeoutException {
      await _safeDelete(target);
      return const UpdateDownloadResult(ok: false, error: '下载超时');
    } catch (e) {
      await _safeDelete(target);
      return UpdateDownloadResult(ok: false, error: '下载失败：$e');
    } finally {
      if (_client == null) c.close();
    }
  }

  /// 下载增量补丁，应用到本地基准包，并对**重建后的完整包**做双校验。
  ///
  /// 基准包是上一次安装成功后由 AppState 保存的已验证副本；
  /// 任何一步失败都会删除临时结果，调用方应回退到全量包。
  Future<UpdateDownloadResult> downloadDeltaAndApply({
    required UpdateArtifact artifact,
    required UpdateDelta delta,
    required String basePath,
    required String targetDir,
    required String keyId,
    void Function(int done, int total)? onProgress,
    Duration timeout = const Duration(minutes: 10),
  }) async {
    final key = _keyFor(keyId);
    if (key == null) {
      return UpdateDownloadResult(
        ok: false,
        error: keyId.isEmpty ? '未配置可信公钥，无法校验补丁' : '未知的签名密钥：$keyId',
      );
    }
    final base = File(basePath);
    if (!await base.exists()) {
      return const UpdateDownloadResult(
        ok: false,
        error: '缺少可用于增量的本地基准包',
      );
    }
    final uri = Uri.tryParse(delta.url);
    if (uri == null || !uri.hasAuthority) {
      return const UpdateDownloadResult(ok: false, error: '补丁地址无效');
    }
    if (uri.scheme != 'https' && !_allowsHttp(uri)) {
      return const UpdateDownloadResult(
        ok: false,
        error: '补丁必须通过 HTTPS 下载（本地服务除外）',
      );
    }

    final c = _client ?? http.Client();
    try {
      final request = http.Request('GET', uri);
      final streamed = await c.send(request).timeout(timeout);
      if (streamed.statusCode < 200 || streamed.statusCode >= 300) {
        return UpdateDownloadResult(
          ok: false,
          error: '补丁下载失败：HTTP ${streamed.statusCode}',
        );
      }
      final total = streamed.contentLength ?? delta.size;
      final builder = BytesBuilder(copy: false);
      var done = 0;
      onProgress?.call(0, total);
      await for (final chunk in streamed.stream) {
        builder.add(chunk);
        done += chunk.length;
        if (done > maxArtifactBytes) {
          return const UpdateDownloadResult(
            ok: false,
            error: '补丁体积超过上限，已中止',
          );
        }
        onProgress?.call(done, total);
      }
      final patch = builder.toBytes();
      if (delta.size > 0 && patch.length != delta.size) {
        return UpdateDownloadResult(
          ok: false,
          error: '补丁大小不符：清单 ${delta.size}，实际 ${patch.length}',
        );
      }
      final patchSha = A7Digest.sha256(patch);
      if (patchSha.toLowerCase() != delta.sha256.toLowerCase()) {
        return const UpdateDownloadResult(
          ok: false,
          error: '补丁 SHA-256 校验失败',
        );
      }
      final patchSig = Ed25519.verifyEncoded(
        message: patch,
        signature: delta.signature,
        publicKey: key,
      );
      if (!patchSig.ok) {
        return UpdateDownloadResult(
          ok: false,
          error: '补丁签名校验失败：${patchSig.error}',
        );
      }

      final rebuilt = DeltaPatch.apply(await base.readAsBytes(), patch);
      final resultSha = A7Digest.sha256(rebuilt);
      if (resultSha.toLowerCase() != artifact.sha256.toLowerCase()) {
        return const UpdateDownloadResult(
          ok: false,
          error: '重建后的完整包 SHA-256 不符',
        );
      }
      final resultSig = Ed25519.verifyEncoded(
        message: rebuilt,
        signature: artifact.signature,
        publicKey: key,
      );
      if (!resultSig.ok) {
        return UpdateDownloadResult(
          ok: false,
          error: '重建后的完整包签名校验失败：${resultSig.error}',
        );
      }

      final dir = Directory(targetDir);
      if (!await dir.exists()) await dir.create(recursive: true);
      final target = File(
          '${dir.path}/a7-delta-${DateTime.now().microsecondsSinceEpoch}.tar.gz');
      await target.writeAsBytes(rebuilt);
      return UpdateDownloadResult(
        ok: true,
        path: target.path,
        verifiedDigest: true,
        verifiedSignature: true,
      );
    } on TimeoutException {
      return const UpdateDownloadResult(ok: false, error: '补丁下载超时');
    } catch (e) {
      return UpdateDownloadResult(ok: false, error: '增量更新失败：$e');
    } finally {
      if (_client == null) c.close();
    }
  }

  static Future<void> _safeDelete(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {
      // 删除失败不应掩盖原始错误。
    }
  }

  static Uint8List _decodeSignature(String encoded) {
    final raw = encoded.trim();
    try {
      if (RegExp(r'^[0-9a-fA-F]+$').hasMatch(raw) && raw.length.isEven) {
        return Uint8List.fromList(
          List<int>.generate(raw.length ~/ 2,
              (i) => int.parse(raw.substring(i * 2, i * 2 + 2), radix: 16)),
        );
      }
      return base64.decode(raw);
    } catch (_) {
      return Uint8List.fromList(const []);
    }
  }

  static String _fileNameOf(Uri uri, String format) {
    final segments = uri.pathSegments;
    final last = segments.isEmpty ? '' : segments.last;
    if (last.isNotEmpty && last.contains('.')) {
      // 只取文件名部分，防止路径穿越。
      return last.replaceAll('..', '').split('/').last;
    }
    final ext = format.isEmpty ? 'bin' : format;
    return 'archive7-update.$ext';
  }
}

/// 用于校验的字节读取辅助（供测试与工具复用）。
Uint8List readAllBytes(String path) => File(path).readAsBytesSync();
