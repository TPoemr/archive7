/// UEFI 启动媒体的运行时安全校验。
///
/// 能力：
///  1. 加载随包 DBX 快照，并可从 Microsoft 官方仓库刷新（HTTPS，best-effort）；
///  2. 扫描目录或 ISO 中的 EFI 引导文件，比对 Authenticode/整文件哈希、
///     svn 版本撤销值、SBAT/Windows SVN 最低版本与证书主题名；
///  3. 输出结构化报告，供 USB 向导在写入前展示与要求确认。
///
/// 信任模型：随包快照由 `tool/gen_dbx_snapshot.dart` 从官方 JSON 生成；
/// 在线更新通过 GitHub 对 Microsoft 官方仓库的**已验证提交签名**与 Git blob
/// SHA-1 双重校验来源与字节完整性，但不直接解析 PGP 签名/密钥指纹。
/// 报告仍定位为风险提示，不能替代固件自身的 Secure Boot 校验。
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart' show rootBundle;
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

import '../search/bundled_tool_resolver.dart';
import '../state/app_paths.dart';
import 'dbx_provenance.dart';
import 'pe_image_inspector.dart';
import 'sbat_levels.dart';
import 'uefi_revocation.dart';

/// 官方 DBX JSON 地址（Microsoft secureboot_objects）。
const kDbxRemoteUrl =
    'https://raw.githubusercontent.com/microsoft/secureboot_objects/main/PreSignedObjects/DBX/dbx_info_msft_latest.json';

/// 随包精简快照路径。
const kDbxBundledAsset = 'assets/dbx_snapshot.json';

/// 一次媒体校验的完整结果。
class UefiValidationReport {
  const UefiValidationReport({
    required this.target,
    required this.dbxSource,
    required this.checkedAt,
    required this.files,
    required this.errors,
  });

  final String target;
  final String dbxSource;
  final DateTime checkedAt;
  final List<UefiFileFinding> files;
  final List<String> errors;

  bool get isClean => errors.isEmpty && files.every((f) => !f.isRevoked);
  int get revokedCount => files.where((f) => f.isRevoked).length;

  List<String> get allReasons => files.expand((f) => f.reasons).toList();
}

/// DBX 快照管理与媒体扫描器。
class UefiMediaValidator {
  UefiMediaValidator({
    http.Client? client,
    String? sevenZipPath,
    String bundledAsset = kDbxBundledAsset,
  })  : _client = client ?? http.Client(),
        _sevenZipPath = sevenZipPath,
        _bundledAsset = bundledAsset;

  final http.Client _client;
  final String? _sevenZipPath;
  final String _bundledAsset;

  String get _remoteCachePath =>
      p.join(AppPaths.ensureDataDir(), 'secureboot', 'dbx_remote.json');

  /// 加载快照：优先使用已缓存的在线快照，失败时回退随包快照。
  Future<DbxSnapshot> loadSnapshot({String arch = 'x64'}) async {
    final cached = File(_remoteCachePath);
    if (cached.existsSync()) {
      try {
        final decoded =
            jsonDecode(await cached.readAsString()) as Map<String, dynamic>;
        return DbxSnapshot.fromJson(decoded, arch: arch, source: 'cache');
      } catch (_) {
        // 缓存损坏则忽略，继续尝试随包快照。
      }
    }
    return _loadBundled(arch: arch);
  }

  Future<DbxSnapshot> _loadBundled({String arch = 'x64'}) async {
    final file = File(_bundledAsset);
    String raw;
    if (file.existsSync()) {
      raw = await file.readAsString();
    } else {
      raw = await rootBundle.loadString(_bundledAsset);
    }
    final decoded = jsonDecode(raw) as Map<String, dynamic>;
    return DbxSnapshot.fromJson(decoded, arch: arch, source: 'bundled');
  }

  /// 从官方源刷新 DBX；失败时抛出，调用方应回退 [loadSnapshot]。
  Future<DbxSnapshot> refreshSnapshot({String arch = 'x64'}) async {
    final response = await _client
        .get(Uri.parse(kDbxRemoteUrl))
        .timeout(const Duration(seconds: 20));
    if (response.statusCode != 200) {
      throw HttpException('DBX 更新失败：HTTP ${response.statusCode}');
    }
    // 上游 JSON 没有独立签名文件：用 GitHub 已验证提交 + blob SHA-1 证明来源。
    final bytes = response.bodyBytes;
    final provenance = await DbxProvenance.verify(
      bytes: bytes,
      client: _client,
    );
    if (!provenance.ok) {
      throw HttpException('DBX 来源校验失败：${provenance.reason}');
    }
    final decoded = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
    final snapshot =
        DbxSnapshot.fromJson(decoded, arch: arch, source: 'remote');
    final cached = File(_remoteCachePath);
    await cached.parent.create(recursive: true);
    final tmp = '$_remoteCachePath.tmp';
    final cachedJson = snapshot.toJson()
      ..['source'] = 'cache'
      ..['fetchedAt'] = DateTime.now().toUtc().toIso8601String()
      ..['provenance'] = {
        'commitSha': provenance.commitSha,
        'blobSha': provenance.blobSha,
        'reason': provenance.reason,
      };
    await File(tmp).writeAsString(jsonEncode(cachedJson));
    await File(tmp).rename(cached.path);
    return snapshot;
  }

  /// 扫描目录中的 EFI 文件。
  Future<UefiValidationReport> validateDirectory(
    String path, {
    DbxSnapshot? dbx,
    SbatLevels? sbatLevels,
  }) async {
    final snapshot = dbx ?? await loadSnapshot();
    final errors = <String>[];
    final findings = <UefiFileFinding>[];
    final dir = Directory(path);
    if (!dir.existsSync()) {
      return UefiValidationReport(
        target: path,
        dbxSource: snapshot.source,
        checkedAt: DateTime.now(),
        files: const [],
        errors: ['目录不存在：$path'],
      );
    }
    await for (final entity in dir.list(recursive: true, followLinks: false)) {
      if (entity is! File) continue;
      final name = p.basename(entity.path).toLowerCase();
      if (!name.endsWith('.efi') && !name.endsWith('.efi.signed')) continue;
      try {
        final bytes = await entity.readAsBytes();
        final rel = p.relative(entity.path, from: path);
        findings.add(
          PeImageInspector.inspect(
            relativePath: rel,
            bytes: bytes,
            dbx: snapshot,
            sbatLevels: sbatLevels,
          ),
        );
      } catch (e) {
        errors.add('读取失败 ${p.relative(entity.path, from: path)}：$e');
      }
    }
    findings.sort((a, b) => a.relativePath.compareTo(b.relativePath));
    return UefiValidationReport(
      target: path,
      dbxSource: snapshot.source,
      checkedAt: DateTime.now(),
      files: findings,
      errors: errors,
    );
  }

  /// 用 7zz 列出 ISO 中的 EFI 文件并解包到临时目录后扫描。
  Future<UefiValidationReport> validateIso(
    String isoPath, {
    DbxSnapshot? dbx,
    SbatLevels? sbatLevels,
  }) async {
    final snapshot = dbx ?? await loadSnapshot();
    final sevenZip = _sevenZipPath ??
        BundledToolResolver.executeAny(
            BundledToolResolver.archiveBackendCandidates);
    if (sevenZip == null || sevenZip.isEmpty) {
      return UefiValidationReport(
        target: isoPath,
        dbxSource: snapshot.source,
        checkedAt: DateTime.now(),
        files: const [],
        errors: ['未找到 7zz，无法读取 ISO 中的 EFI 文件'],
      );
    }

    final temp = await Directory.systemTemp.createTemp('a7_uefi_iso_');
    try {
      final listed = await Process.run(
        sevenZip,
        ['l', '-slt', isoPath],
        environment: BundledToolResolver.processEnvironment(),
        stdoutEncoding: utf8,
        stderrEncoding: utf8,
      );
      if (listed.exitCode != 0) {
        return _report(
          isoPath,
          snapshot,
          errors: ['7zz 列出 ISO 失败：${listed.stderr}'.trim()],
        );
      }
      final efiPaths = _parseEfiPaths('${listed.stdout}');
      if (efiPaths.isEmpty) {
        return _report(
          isoPath,
          snapshot,
          errors: const ['ISO 中未发现 EFI 引导文件（可能是纯 BIOS 镜像）'],
        );
      }

      final extracted = await Process.run(
        sevenZip,
        ['x', '-y', '-o${temp.path}', isoPath, ...efiPaths],
        environment: BundledToolResolver.processEnvironment(),
        stdoutEncoding: utf8,
        stderrEncoding: utf8,
      );
      if (extracted.exitCode != 0) {
        return _report(
          isoPath,
          snapshot,
          errors: ['7zz 解包 EFI 文件失败：${extracted.stderr}'.trim()],
        );
      }
      final result = await validateDirectory(
        temp.path,
        dbx: snapshot,
        sbatLevels: sbatLevels,
      );
      return UefiValidationReport(
        target: isoPath,
        dbxSource: snapshot.source,
        checkedAt: result.checkedAt,
        files: result.files,
        errors: result.errors,
      );
    } finally {
      try {
        await temp.delete(recursive: true);
      } catch (_) {}
    }
  }

  UefiValidationReport _report(
    String target,
    DbxSnapshot snapshot, {
    List<String> errors = const [],
  }) {
    return UefiValidationReport(
      target: target,
      dbxSource: snapshot.source,
      checkedAt: DateTime.now(),
      files: const [],
      errors: errors,
    );
  }

  /// 解析 `7zz l -slt` 输出中的 Path 行，只保留 EFI 文件。
  List<String> _parseEfiPaths(String output) {
    final paths = <String>[];
    for (final line in output.split(RegExp(r'\r?\n'))) {
      final trimmed = line.trim();
      if (!trimmed.startsWith('Path = ')) continue;
      final path = trimmed.substring(7).trim();
      final lower = path.toLowerCase();
      if (lower.endsWith('.efi') || lower.endsWith('.efi.signed')) {
        paths.add(path);
      }
    }
    return paths;
  }
}
