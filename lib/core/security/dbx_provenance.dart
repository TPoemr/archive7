import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

/// Microsoft 官方 DBX JSON 的来源校验结果。
class DbxProvenanceResult {
  const DbxProvenanceResult({
    required this.ok,
    this.commitSha = '',
    this.blobSha = '',
    this.reason = '',
  });

  final bool ok;
  final String commitSha;
  final String blobSha;
  final String reason;
}

/// 校验在线 DBX JSON 的仓库来源与字节完整性。
///
/// 上游 `dbx_info_msft_latest.json` **没有附带独立的分离签名文件**，
/// 因此采用两级校验：
/// 1. GitHub 对该仓库提交返回 `verification.verified == true` 且 `reason == valid`，
///    即该提交的 tree 由已验证密钥签名；
/// 2. 本地对下载字节计算 Git blob SHA-1，与签名提交中该文件的 blob sha 比对，
///    防止传输过程或代理替换内容。
///
/// 信任边界：依赖 GitHub 的提交签名验证与 Microsoft 官方仓库的访问控制；
/// 本类不解析 PGP 签名，也不验证具体密钥指纹。
class DbxProvenance {
  const DbxProvenance._();

  static const String owner = 'microsoft';
  static const String repo = 'secureboot_objects';
  static const String dbxPath =
      'PreSignedObjects/DBX/dbx_info_msft_latest.json';
  static const String apiRoot = 'https://api.github.com';

  static List<int> _gitBlobHeader(int length) =>
      utf8.encode('blob $length\x00');

  static String gitBlobSha(List<int> bytes) =>
      sha1.convert(<int>[..._gitBlobHeader(bytes.length), ...bytes]).toString();

  static Future<DbxProvenanceResult> verify({
    required List<int> bytes,
    required http.Client client,
  }) async {
    final commitsUri = Uri.parse(
      '$apiRoot/repos/$owner/$repo/commits?path=$dbxPath&per_page=1',
    );
    final listResponse = await client.get(
      commitsUri,
      headers: const {'User-Agent': 'archive7-dbx-provenance'},
    );
    if (listResponse.statusCode != 200) {
      return DbxProvenanceResult(
        ok: false,
        reason: '查询 DBX 提交失败：HTTP ${listResponse.statusCode}',
      );
    }
    final list = jsonDecode(listResponse.body);
    if (list is! List || list.isEmpty || list.first is! Map) {
      return const DbxProvenanceResult(
        ok: false,
        reason: 'DBX 提交列表为空或格式错误',
      );
    }
    final commit = list.first as Map<String, dynamic>;
    final commitSha = commit['sha']?.toString() ?? '';
    final inner = commit['commit'];
    final verification = inner is Map
        ? inner['verification']
        : null;
    final verified = verification is Map &&
        verification['verified'] == true &&
        verification['reason'] == 'valid';
    if (commitSha.isEmpty || !verified) {
      return DbxProvenanceResult(
        ok: false,
        commitSha: commitSha,
        reason: 'DBX 提交未通过 GitHub 已验证签名检查',
      );
    }

    final detailResponse = await client.get(
      Uri.parse('$apiRoot/repos/$owner/$repo/commits/$commitSha'),
      headers: const {'User-Agent': 'archive7-dbx-provenance'},
    );
    if (detailResponse.statusCode != 200) {
      return DbxProvenanceResult(
        ok: false,
        commitSha: commitSha,
        reason: '查询 DBX 签名提交详情失败：HTTP ${detailResponse.statusCode}',
      );
    }
    final detail = jsonDecode(detailResponse.body);
    String? expected;
    if (detail is Map && detail['files'] is List) {
      for (final file in detail['files'] as List) {
        if (file is Map && file['filename'] == dbxPath) {
          expected = file['sha']?.toString();
          break;
        }
      }
    }
    if (expected == null || expected.isEmpty) {
      return DbxProvenanceResult(
        ok: false,
        commitSha: commitSha,
        reason: '签名提交未包含 DBX JSON 的 blob 摘要',
      );
    }
    final actual = gitBlobSha(bytes);
    if (actual != expected) {
      return DbxProvenanceResult(
        ok: false,
        commitSha: commitSha,
        blobSha: actual,
        reason: 'DBX 字节与已验证提交不一致（blob $actual != $expected）',
      );
    }
    return DbxProvenanceResult(
      ok: true,
      commitSha: commitSha,
      blobSha: actual,
      reason: 'GitHub 已验证提交 + Git blob SHA-1 一致',
    );
  }
}
