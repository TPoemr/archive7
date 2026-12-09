import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive7/core/crypto/a7_digest.dart';
import 'package:archive7/core/crypto/ed25519.dart';
import 'package:archive7/core/files/tool_installer_service.dart';
import 'package:archive7/core/files/tool_pin.dart';
import 'package:archive7/core/update/release_config.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

void main() {
  late Directory tmp;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('a7_toolpin_test_');
    ToolInstallerService.dataDirOverride = tmp.path;
  });

  tearDown(() async {
    ToolInstallerService.dataDirOverride = null;
    ToolInstallerService.clientOverride = null;
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  group('内置摘要表', () {
    test('PGP 验证条目都有 64 位摘要与正的大小', () {
      for (final entry in ToolPins.builtin.entries) {
        final pin = entry.value;
        if (pin.trust == ToolTrust.pgpVerified) {
          expect(pin.sha256.length, 64, reason: entry.key);
          expect(pin.sizeBytes, greaterThan(0), reason: entry.key);
          expect(pin.isPinned, isTrue, reason: entry.key);
        }
        expect(pin.url.startsWith('https://'), isTrue, reason: entry.key);
      }
      // arj / dpkg-deb / lha 来自 Arch 官方（PGP），rar 只能 TOFU。
      expect(ToolPins.builtin['arj']!.trust, ToolTrust.pgpVerified);
      expect(ToolPins.builtin['dpkg-deb']!.trust, ToolTrust.pgpVerified);
      expect(ToolPins.builtin['lha']!.trust, ToolTrust.pgpVerified);
      expect(ToolPins.builtin['rar']!.trust, ToolTrust.tofu);
    });
  });

  group('签名清单', () {
    late Uint8List seed;
    late String publicKeyHex;

    setUp(() {
      seed = Uint8List.fromList(List<int>.generate(32, (i) => (i * 13 + 7) % 256));
      publicKeyHex = Ed25519.derivePublicKey(seed)
          .map((b) => b.toRadixString(16).padLeft(2, '0'))
          .join();
    });

    ToolPinManifest build({required int size}) {
      final pin = ToolPin(
        name: 'custom',
        version: '1.0',
        url: 'https://example.com/custom.tar.gz',
        sha256: 'a' * 64,
        sizeBytes: size,
        trust: ToolTrust.pgpVerified,
      );
      return ToolPinManifest(version: '1', pins: {'custom': pin});
    }

    String signManifest(ToolPinManifest m) {
      final sig = Ed25519.sign(
        seed: seed,
        message: Uint8List.fromList(utf8.encode(m.canonicalPayload)),
      );
      return sig.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    }

    test('序列化与解析往返一致', () {
      final manifest = build(size: 123);
      final parsed = ToolPinManifest.parse(
        jsonDecode(jsonEncode(manifest.toJson())),
      );
      expect(parsed, isNotNull);
      expect(parsed!.pins['custom']!.sizeBytes, 123);
      expect(parsed.canonicalPayload, manifest.canonicalPayload);
    });

    test('正确签名通过，篡改任意字段即失败', () {
      final manifest = build(size: 123);
      final sig = signManifest(manifest);
      expect(manifest.verify(publicKeyHex, signatureOverride: sig), isTrue);

      // 篡改大小 → 规范化内容变化 → 验签失败。
      final tampered = build(size: 124);
      expect(tampered.verify(publicKeyHex, signatureOverride: sig), isFalse);

      // 篡改签名本身 → 失败。
      final badSig = 'f' * 128;
      expect(manifest.verify(publicKeyHex, signatureOverride: badSig), isFalse);

      // 错误公钥 → 失败。
      final otherSeed = Uint8List.fromList(List<int>.filled(32, 9));
      final otherPub = Ed25519.derivePublicKey(otherSeed)
          .map((b) => b.toRadixString(16).padLeft(2, '0'))
          .join();
      expect(manifest.verify(otherPub, signatureOverride: sig), isFalse);
    });

    test('本地签名清单验签通过后被采用，签名无效则回落内置', () async {
      final manifest = build(size: 123);
      final sig = signManifest(manifest);
      final dir = Directory('${tmp.path}/tools');
      await dir.create(recursive: true);
      await File('${dir.path}/manifest.json')
          .writeAsString(jsonEncode(manifest.toJson()));
      await File('${dir.path}/manifest.sig').writeAsString(sig);

      final loaded = await ToolInstallerService.loadSignedManifest(
        publicKeyHex: publicKeyHex,
      );
      expect(loaded, isNotNull);
      expect(loaded!.pins['custom']!.sizeBytes, 123);

      // 换一把公钥 → 验签失败 → 不采用。
      final otherPub = Ed25519.derivePublicKey(
        Uint8List.fromList(List<int>.filled(32, 9)),
      ).map((b) => b.toRadixString(16).padLeft(2, '0')).join();
      expect(
        await ToolInstallerService.loadSignedManifest(publicKeyHex: otherPub),
        isNull,
      );
    });
  });

  group('跨语言清单一致性', () {
    // fixture 由 `tool/pin_tools.py` 生成：Python 从 Arch 上游 PGP 验签取摘要，
    // 用 openssl 以发布私钥签名。Dart 端必须能用同一公钥验签成功——
    // 这保证了两个实现的规范化载荷不会漂移。
    test('Python 生成的签名清单可被 Dart 验签并完整解析', () async {
      final manifestFile = File('test/fixtures/tool_pin/manifest.json');
      final sigFile = File('test/fixtures/tool_pin/manifest.sig');
      expect(manifestFile.existsSync(), isTrue);
      expect(sigFile.existsSync(), isTrue);

      final manifest = ToolPinManifest.parse(
        jsonDecode(await manifestFile.readAsString()),
      );
      expect(manifest, isNotNull);

      final sig = (await sigFile.readAsString()).trim();
      final ok = manifest!.verify(
        ReleaseConfig.publicKeyHex,
        signatureOverride: sig,
      );
      expect(ok, isTrue, reason: '跨语言签名必须可验证');

      // 三个 Arch 官方包 + 一个 TOFU 工具，都要保留下来。
      expect(
        manifest.pins.keys.toSet(),
        {'arj', 'dpkg-deb', 'lha', 'rar'},
      );
      expect(manifest.pins['arj']!.trust, ToolTrust.pgpVerified);
      expect(manifest.pins['arj']!.isPinned, isTrue);
      // TOFU 条目的空摘要不得导致整条被丢弃。
      expect(manifest.pins['rar']!.trust, ToolTrust.tofu);
      expect(manifest.pins['rar']!.isPinned, isFalse);

      // 内置摘要与清单必须一致，否则说明上游变更未同步。
      for (final name in ['arj', 'dpkg-deb', 'lha']) {
        expect(
          manifest.pins[name]!.sha256,
          ToolPins.builtin[name]!.sha256,
          reason: '$name 内置摘要与签名清单不一致',
        );
      }
    });
  });

  group('下载完整性校验', () {
    http.Client fakeReturning(List<int> bytes) => _FakeClient(bytes);

    test('SHA-256 不符时拒绝安装（不做解包）', () async {
      // arj 是 PGP 固定摘要，返回错误内容必然失败。
      ToolInstallerService.clientOverride =
          fakeReturning(Uint8List.fromList(List<int>.filled(1000, 7)));
      await expectLater(
        ToolInstallerService.installOptional('arj', force: true),
        throwsA(isA<ToolIntegrityException>()),
      );
    });

    test('大小不符时拒绝安装', () async {
      final pin = ToolPins.builtin['lha']!;
      // 内容长度与清单不同（即使随意内容）。
      ToolInstallerService.clientOverride =
          fakeReturning(Uint8List.fromList(List<int>.filled(pin.sizeBytes + 1, 1)));
      await expectLater(
        ToolInstallerService.installOptional('lha', force: true),
        throwsA(isA<ToolIntegrityException>()),
      );
    });

    test('没有摘要锚点的工具拒绝自动安装', () async {
      await expectLater(
        ToolInstallerService.installOptional('no-such-tool', force: true),
        throwsA(isA<UnsupportedError>()),
      );
    });

    test('TOFU：首次登记后一致通过、内容变化拒绝', () async {
      // 造一个真实的 rar tar.gz，使安装能走到解包步骤。
      final stage = Directory('${tmp.path}/stage/rar')..createSync(recursive: true);
      File('${stage.path}/rar').writeAsStringSync('fake-rar-binary');
      final tarPath = '${tmp.path}/rar.tar.gz';
      final pack = await Process.run(
        'tar',
        ['-czf', tarPath, '-C', '${tmp.path}/stage', 'rar'],
      );
      expect(pack.exitCode, 0, reason: '${pack.stderr}');
      final bytes = await File(tarPath).readAsBytes();

      ToolInstallerService.clientOverride = fakeReturning(bytes);
      final installed = await ToolInstallerService.installOptional('rar', force: true);
      expect(File(installed).existsSync(), isTrue);
      expect(File(installed).readAsStringSync(), 'fake-rar-binary');

      // 首次登记已写入 tofu。
      final tofu = jsonDecode(
        await File('${tmp.path}/tools/tofu.json').readAsString(),
      ) as Map;
      expect(tofu['rar']['sha256'], A7Digest.sha256(bytes));

      // 同内容再次安装：通过。
      final again = await ToolInstallerService.installOptional('rar', force: true);
      expect(File(again).existsSync(), isTrue);

      // 内容变化：拒绝。
      final altered = Uint8List.fromList(bytes)..[0] = bytes[0] ^ 0xFF;
      ToolInstallerService.clientOverride = fakeReturning(altered);
      await expectLater(
        ToolInstallerService.installOptional('rar', force: true),
        throwsA(isA<ToolIntegrityException>()),
      );
    });
  });
}

class _FakeClient extends http.BaseClient {
  _FakeClient(this._bytes);

  final List<int> _bytes;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final body = _bytes;
    return http.StreamedResponse(
      Stream<List<int>>.value(body),
      200,
      contentLength: body.length,
      request: request,
    );
  }
}
