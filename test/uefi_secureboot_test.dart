import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive7/core/security/dbx_provenance.dart';
import 'package:archive7/core/security/pe_image_inspector.dart';
import 'package:archive7/core/security/uefi_media_validator.dart';
import 'package:archive7/core/security/uefi_revocation.dart';
import 'package:archive7/core/state/app_paths.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

const samplePath = 'test/fixtures/uefi_bootx64_sample.efi';
const expectedAuth = 'ED319FE0466829B06EDE30D62648AD19B99CEE985D3B11AD35DB9186EE430D0B';
const expectedFlat = '5E22E6209EA557FCE49CDBAB7D06BE4FC99E65D45C4FBA01DA928E763776BB94';

Map<String, dynamic> dbxJson({
  String auth = '',
  String flat = '',
  List<Map<String, dynamic>>? svns,
}) {
  return {
    'images': {
      'x64': [
        {
          'authenticodeHash': auth,
          'flatHash': flat,
          'filename': 'revoked-test.efi',
          'description': '单测撤销项',
          'dateOfAddition': '2026-01-01',
          'signingAuthority': 'test',
        },
      ],
    },
    'certificates': [
      {
        'value': 'test.der',
        'subjectName': 'CN = Test Revoked CA',
        'issuerName': 'CN = Test Root',
        'thumbprint': '00',
        'description': '单测吊销证书',
      },
    ],
    'svns': svns ?? const [],
  };
}

class _FakeClient extends http.BaseClient {
 _FakeClient(this.body, {this.verified = true});
 final String body;
 final bool verified;

 @override
 Future<http.StreamedResponse> send(http.BaseRequest request) async {
   final uri = request.url.toString();
   String responseBody = body;
   if (uri.contains('/commits?path=')) {
     responseBody = jsonEncode([
       {
         'sha': 'abc123',
         'commit': {
           'verification': {
             'verified': verified,
             'reason': verified ? 'valid' : 'bad',
           },
         },
       },
     ]);
   } else if (RegExp(r'/commits/[^/]+$').hasMatch(uri)) {
     responseBody = jsonEncode({
       'files': [
         {
           'filename': DbxProvenance.dbxPath,
           'sha': DbxProvenance.gitBlobSha(utf8.encode(body)),
         },
       ],
     });
   }
   final bytes = utf8.encode(responseBody);
   await request.finalize().drain<void>();
   return http.StreamedResponse(
     Stream<List<int>>.value(bytes),
     200,
     headers: {'content-type': 'application/json; charset=utf-8'},
     contentLength: bytes.length,
     request: request,
   );
 }
}

void main() {
  late Uint8List sample;

  setUpAll(() {
    sample = File(samplePath).readAsBytesSync();
  });

  group('UEFI 撤销数据模型', () {
    test('解析官方 x64 JSON 并生成查找集合', () {
      final snapshot = DbxSnapshot.fromJson(
        dbxJson(auth: expectedAuth, flat: expectedFlat),
      );
      expect(snapshot.images, hasLength(1));
      expect(snapshot.authenticodeHashes(), contains(expectedAuth));
      expect(snapshot.flatHashes(), contains(expectedFlat));
      expect(snapshot.certificates, hasLength(1));
    });

    test('缺少目标架构时拒绝空快照', () {
      expect(
        () => DbxSnapshot.fromJson({'images': {'ia32': []}}, arch: 'x64'),
        throwsFormatException,
      );
    });

    test('SVN 撤销项解析 GUID 与最低版本', () {
      const value = '01612B139DD5598843AB1C185C3CB2EB92' '00000C000000000000000000000000';
      const rev = DbxSvnRevocation(
        value: value,
        version: '12.0',
        filename: 'bootmgfw.efi',
        guid: '{9d132b61-59d5-4388-ab1c-185c3cb2eb92}',
        description: 'test',
        dateOfLastChange: '2026-09-10',
      );
      expect(rev.bytes, isNotNull);
      expect(rev.minimumVersion, 12 * 65536);
    });
  });

  group('PE Authenticode 检查', () {
    test('识别 PE32+ 并计算正确的 Authenticode 哈希', () {
      final header = PeImageInspector.parseHeader(sample);
      expect(header, isNotNull);
      expect(header!.isPe32Plus, isTrue);
      expect(header.architecture, 'x64');
      expect(
        PeImageInspector.authenticodeSha256(sample),
        expectedAuth,
      );
      expect(PeImageInspector.flatSha256(sample), expectedFlat);
    });

    test('非 PE 文件返回 null', () {
      final raw = Uint8List.fromList(List<int>.generate(128, (i) => i));
      expect(PeImageInspector.parseHeader(raw), isNull);
      expect(PeImageInspector.authenticodeSha256(raw), isNull);
    });

    test('命中撤销哈希时给出明确理由', () {
      final finding = PeImageInspector.inspect(
        relativePath: 'EFI/Boot/bootx64.efi',
        bytes: sample,
        dbx: DbxSnapshot.fromJson(
          dbxJson(auth: expectedAuth, flat: expectedFlat),
        ),
      );
      expect(finding.isRevoked, isTrue);
      expect(finding.reasons.join(' '), contains('Authenticode 哈希已撤销'));
      expect(finding.reasons.join(' '), contains('整文件哈希已撤销'));
    });

    test('未命中时保持干净', () {
      final finding = PeImageInspector.inspect(
        relativePath: 'EFI/Boot/bootx64.efi',
        bytes: sample,
        dbx: DbxSnapshot.fromJson(dbxJson()),
      );
      expect(finding.isRevoked, isFalse);
      expect(finding.authenticodeHash, expectedAuth);
    });

    test('SVN 低于要求时命中，达到要求时放行', () {
      final guid = <int>[
        0x61, 0x2b, 0x13, 0x9d, 0xd5, 0x59, 0x88, 0x43, //
        0xab, 0x1c, 0x18, 0x5c, 0x3c, 0xb2, 0xeb, 0x92,
      ];
      List<int> withVersion(int version) => [
            0x01,
            ...guid,
            version & 0xff,
            (version >> 8) & 0xff,
            (version >> 16) & 0xff,
            (version >> 24) & 0xff,
            0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
          ];
      const rev = DbxSvnRevocation(
        value: '01612B139DD5598843AB1C185C3CB2EB92' '00000C000000000000000000000000',
        version: '12.0',
        filename: 'bootmgfw.efi',
        guid: 'guid',
        description: 'CVE-test',
        dateOfLastChange: '2026-09-10',
      );
      expect(
        PeImageInspector.checkSvn(Uint8List.fromList(withVersion(11 * 65536)), rev),
        contains('CVE-test'),
      );
      expect(
        PeImageInspector.checkSvn(Uint8List.fromList(withVersion(12 * 65536)), rev),
        isNull,
      );
    });
  });

  group('媒体校验服务', () {
    late Directory temp;

    setUp(() async {
      temp = await Directory.systemTemp.createTemp('a7_uefi_validator_');
      AppPaths.overrideDataDir = temp.path;
    });

    tearDown(() async {
      AppPaths.overrideDataDir = null;
      try {
        await temp.delete(recursive: true);
      } catch (_) {}
    });

    test('扫描目录并报告风险', () async {
      final scanDir = Directory('${temp.path}/esp/EFI/Boot')
        ..createSync(recursive: true);
      File('${scanDir.path}/bootx64.efi').writeAsBytesSync(sample);
      final validator = UefiMediaValidator(
        bundledAsset: 'assets/dbx_snapshot.json',
      );
      final snapshot = DbxSnapshot.fromJson(
        dbxJson(auth: expectedAuth),
      );
      final report = await validator.validateDirectory(
        '${temp.path}/esp',
        dbx: snapshot,
      );
      expect(report.files, hasLength(1));
      expect(report.revokedCount, 1);
      expect(report.isClean, isFalse);
      expect(report.allReasons.join(' '), contains('Authenticode 哈希已撤销'));
    });

    test('DBX blob SHA-1 与 git hash-object 一致', () {
      expect(
        DbxProvenance.gitBlobSha(utf8.encode('hello\n')),
        'ce013625030ba8dba906f756967f9e9ca394464a',
      );
    });

    test('在线源未通过已验证提交签名时拒绝刷新', () async {
      final json = dbxJson(auth: expectedAuth);
      final validator = UefiMediaValidator(
        client: _FakeClient(jsonEncode(json), verified: false),
      );
      expect(
        () => validator.refreshSnapshot(),
        throwsA(isA<HttpException>()),
      );
    });

    test('在线刷新缓存后下次加载使用缓存', () async {
      final json = dbxJson(auth: expectedAuth);
      final validator = UefiMediaValidator(client: _FakeClient(jsonEncode(json)));
      final refreshed = await validator.refreshSnapshot();
      expect(refreshed.source, 'remote');

      final loaded = await validator.loadSnapshot();
      expect(loaded.source, 'cache');
      expect(loaded.authenticodeHashes(), contains(expectedAuth));
    });
  });
}
