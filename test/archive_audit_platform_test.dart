import 'dart:convert';
import 'dart:io';

import 'package:archive7/core/archive/archive_audit_key_store.dart';
import 'package:archive7/core/archive/archive_models.dart';
import 'package:archive7/core/archive/archive_platform.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  test('管理员可导出签名审计包并独立验证保留证明', () async {
    final fixture = await _open();
    final source = Directory('${fixture.root.path}/source')..createSync();
    File('${source.path}/a.txt').writeAsStringSync('audit evidence');
    await _ingest(fixture.platform, source.path);
    final outside = Directory('${fixture.root.path}/outside')..createSync();
    final result = await fixture.platform.exportAuditPackage(outside);
    expect(
        File(p.join(result.directory.path, 'retention-proof.json'))
            .existsSync(),
        isTrue);
    final verification =
        await fixture.platform.verifyAuditPackage(result.directory);
    expect(verification.valid, isTrue);
    expect(
        verification.chainHead, fixture.platform.auditChainSummary()['head']);
    expect(
        fixture.secrets.values.keys.single, contains('archive7-audit-ed25519'));
  });

  test('合规报告记录实际观测时间与独立快照指纹', () async {
    final fixture = await _open();
    final source = Directory('${fixture.root.path}/source')..createSync();
    File('${source.path}/a.txt').writeAsStringSync('report evidence');
    await _ingest(fixture.platform, source.path);
    final outside = Directory('${fixture.root.path}/outside')..createSync();
    final first = await fixture.platform.generateComplianceReport(outside);
    final second = await fixture.platform.generateComplianceReport(outside);
    final firstReport = jsonDecode(
        File(p.join(first.directory.path, 'compliance-report.json'))
            .readAsStringSync()) as Map<String, dynamic>;
    final secondReport = jsonDecode(
        File(p.join(second.directory.path, 'compliance-report.json'))
            .readAsStringSync()) as Map<String, dynamic>;
    expect(firstReport['snapshotAsOf'], secondReport['snapshotAsOf']);
    expect(firstReport['snapshotSha256'], hasLength(64));
    expect(secondReport['snapshotSha256'], hasLength(64));
    expect(firstReport['evidenceModel'],
        'live-observation-not-historical-reconstruction');
    expect(firstReport['auditSummary'], secondReport['auditSummary']);
    expect(
        await fixture.platform.verifyComplianceReport(
          first.directory,
          trustedPublicKey: first.publicKeyHex,
        ),
        isTrue);
  });

  test('外部文件锚点可验证且篡改后失败', () async {
    final fixture = await _open();
    final source = Directory('${fixture.root.path}/source')..createSync();
    File('${source.path}/a.txt').writeAsStringSync('anchor evidence');
    await _ingest(fixture.platform, source.path);
    final anchor = File('${fixture.root.path}/anchor.jsonl');
    final record = await fixture.platform.anchorAuditChainFile(anchor);
    expect(await fixture.platform.verifyAuditAnchor(record.id), isTrue);
    anchor.writeAsStringSync(anchor.readAsStringSync().replaceFirst(
        fixture.platform.auditChainSummary()['head'] as String,
        List.filled(64, '0').join()));
    expect(await fixture.platform.verifyAuditAnchor(record.id), isFalse);
  });

  test('非管理员不能导出审计、生成报告或外部锚定', () async {
    final fixture = await _open();
    await fixture.platform.setRole(ArchiveRole.archivist);
    final outside = Directory('${fixture.root.path}/outside')..createSync();
    await expectLater(fixture.platform.exportAuditPackage(outside),
        throwsA(isA<ArchiveAccessDeniedException>()));
    await expectLater(fixture.platform.generateComplianceReport(outside),
        throwsA(isA<ArchiveAccessDeniedException>()));
    await expectLater(
        fixture.platform
            .anchorAuditChainFile(File('${fixture.root.path}/anchor.jsonl')),
        throwsA(isA<ArchiveAccessDeniedException>()));
  });
}

Future<_Fixture> _open() async {
  final root = await Directory.systemTemp.createTemp('a7-audit-platform-');
  final secrets = _MemorySecrets();
  final platform = await ArchivePlatform.open(
    dataDirectory: Directory('${root.path}/data'),
    auditKeyStore:
        ArchiveAuditKeyStore(Directory('${root.path}/data'), secrets: secrets),
  );
  addTearDown(() async {
    await platform.close();
    await root.delete(recursive: true);
  });
  return _Fixture(root, platform, secrets);
}

Future<ArchiveIngestResult> _ingest(ArchivePlatform platform, String source) =>
    platform.ingest(ArchiveIngestRequest(
      repositoryId: 'repository-local',
      accessionTitle: '审计测试',
      source: source,
      category: '测试',
      fondsCode: 'F0001',
      seriesCode: 'S001',
      title: '审计测试',
      description: '',
      creator: '测试',
      date: '2026',
      keywords: '',
      accessLevel: AccessLevel.internal,
      actor: 'admin',
      acknowledgeDegraded: true,
    ));

class _Fixture {
  const _Fixture(this.root, this.platform, this.secrets);

  final Directory root;
  final ArchivePlatform platform;
  final _MemorySecrets secrets;
}

class _MemorySecrets implements ArchiveAuditSecretStore {
  final Map<String, String> values = {};

  @override
  Future<String?> lookup(String target) async => values[target];

  @override
  Future<bool> save(String target, String secret, {String note = ''}) async {
    values[target] = secret;
    return true;
  }
}
