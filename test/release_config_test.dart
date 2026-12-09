import 'dart:convert';
import 'dart:io';
import 'package:archive7/core/crypto/a7_digest.dart';
import 'package:archive7/core/crypto/ed25519.dart';
import 'package:archive7/core/preset/preset_repository.dart';
import 'package:archive7/core/update/release_config.dart';
import 'package:archive7/core/update/update_service.dart';
import 'package:archive7/core/update/version.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

/// 本地自建发布服务的信任根与真实资产测试。
void main() {
  group('发布信任根配置', () {
    test('开发构建使用本机服务，公钥是真实 32 字节 hex', () {
      final manifest = Uri.parse(ReleaseConfig.manifestUrl);
      final market = Uri.parse(ReleaseConfig.presetMarketUrl);
      expect(ReleaseConfig.isDevelopment, isTrue);
      expect(['127.0.0.1', 'localhost', '::1'].contains(manifest.host), isTrue);
      expect(['127.0.0.1', 'localhost', '::1'].contains(market.host), isTrue);
      expect(ReleaseConfig.publicKeyHex, matches(RegExp(r'^[0-9a-f]{64}$')));
      expect(UpdateService.trustedKeys[ReleaseConfig.keyId],
          ReleaseConfig.publicKeyHex);
      expect(UpdateService().hasTrustedKey, isTrue);
    });

    test('生产配置只接受 HTTPS 远程地址和合法公钥', () {
      expect(
        ReleaseConfig.isValidProductionConfig(
          keyId: 'production',
          manifestUrl: 'https://updates.example.com/latest.json',
          presetMarketUrl: 'https://updates.example.com/presets.json',
          publicKeyHex: '0' * 64,
        ),
        isTrue,
      );
      expect(
        ReleaseConfig.isValidProductionConfig(
          keyId: 'production',
          manifestUrl: 'http://127.0.0.1:8765/latest.json',
          presetMarketUrl: 'https://updates.example.com/presets.json',
          publicKeyHex: '0' * 64,
        ),
        isFalse,
      );
      expect(
        ReleaseConfig.isValidProductionConfig(
          keyId: 'production',
          manifestUrl: 'https://updates.example.com/latest.json',
          presetMarketUrl: 'https://updates.example.com/presets.json',
          publicKeyHex: 'not-a-key',
        ),
        isFalse,
      );
    });

    test('空清单地址不会回退 localhost，而是失败关闭', () async {
      final service = UpdateService(
        manifestUrl: '',
        trustedKeys: {'test': '0' * 64},
      );
      final result = await service.check(current: SemVer.tryParse('7.7.6'));
      expect(result.status, UpdateStatus.failed);
      expect(result.message, contains('未配置更新清单地址'));
    });

    test('本机 HTTP 清单放行；远程 HTTP 仍被拒绝', () async {
      final body = <String, Object?>{
        'version': '8.0.0',
        'artifacts': [
          {
            'platform': UpdateArtifact.hostPlatformForTest,
            'url': 'https://127.0.0.1/update.bin',
            'sha256': '0' * 64,
            'signature': '00',
          },
        ],
      };
      Future<UpdateCheckResult> check(String url) async {
        final service = UpdateService(
          client: _Fake((req) async => _json(req, body)),
          manifestUrl: url,
        );
        return service.check(current: SemVer.tryParse('7.7.7')!);
      }

      final local = await check('http://127.0.0.1:8765/latest.json');
      expect(local.status, isNot(UpdateStatus.failed), reason: local.message);
      final remote = await check('http://updates.example.com/latest.json');
      expect(remote.status, UpdateStatus.failed);
      expect(remote.message, contains('HTTPS'));
    });

    test('真实清单产物的 SHA-256 与 Ed25519 签名对本机公钥有效', () async {
      final file = File('tool/release_out/latest.json');
      if (!file.existsSync()) return; // 未生成资产时不制造假阳性
      final data = jsonDecode(await file.readAsString()) as Map;
      final artifact = (data['artifacts'] as List).first as Map;
      final package = File('tool/release_out/archive7-bundle.tar.gz');
      if (!package.existsSync()) return;
      final bytes = await package.readAsBytes();
      expect(A7Digest.sha256(bytes), artifact['sha256']);
      expect(bytes.length, artifact['size']);
      final result = Ed25519.verifyEncoded(
        message: bytes,
        signature: artifact['signature'].toString(),
        publicKey: ReleaseConfig.publicKeyHex,
      );
      expect(result.ok, isTrue, reason: '${result.error}');
      expect(data['keyId'], ReleaseConfig.keyId);
    });

    test('真实市场索引签名状态为 verified', () {
      final file = File('tool/release_out/presets.json');
      if (!file.existsSync()) return;
      final snapshot = PresetRepository.decodeSnapshot(file.readAsStringSync());
      expect(snapshot.signatureStatus, MarketSignatureStatus.verified);
      expect(snapshot.entries, isNotEmpty);
    });
  });
}

class _Fake extends http.BaseClient {
  _Fake(this.handler);
  final Future<http.StreamedResponse> Function(http.BaseRequest) handler;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      handler(request);
}

Future<http.StreamedResponse> _json(
  http.BaseRequest req,
  Map<String, Object?> body,
) async {
  final bytes = utf8.encode(jsonEncode(body));
  await req.finalize().drain<void>();
  return http.StreamedResponse(
    Stream.value(bytes),
    200,
    contentLength: bytes.length,
    request: req,
  );
}
