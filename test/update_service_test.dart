import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive7/core/crypto/a7_digest.dart';
import 'package:archive7/core/crypto/ed25519.dart';
import 'package:archive7/core/update/update_service.dart';
import 'package:archive7/core/update/version.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

/// 自动更新与签名验证测试。
///
/// 三层安全模型必须逐层生效，任一层不过都要拒绝并清理已下载文件：
/// 1. 清单与产物只走 HTTPS；
/// 2. 下载后重算 SHA-256 必须与清单一致；
/// 3. 产物内容的 Ed25519 签名必须能被内置公钥验证。
void main() {
  // 本文件测试的是更新服务的通用安全语义（含「未配置信任根时拒绝」），
  // 需要显式隔离应用内置的信任公钥，避免被 ReleaseConfig 的真实值干扰。
  late final Map<String, String> savedKeys;
  setUpAll(() {
    savedKeys = UpdateService.trustedKeys;
    UpdateService.trustedKeys = const {};
  });
  tearDownAll(() {
    UpdateService.trustedKeys = savedKeys;
  });

  group('语义化版本', () {
    test('解析正式版、构建号与预发布版', () {
      final v = SemVer.tryParse('1.2.3+27')!;
      expect(v.major, 1);
      expect(v.minor, 2);
      expect(v.patch, 3);
      expect(v.build, 27);

      final pre = SemVer.tryParse('2.0.0-beta.1')!;
      expect(pre.preRelease, ['beta', '1']);

      // 前缀 v 与前导空格容错。
      expect(SemVer.tryParse('v3.4.5')!.patch, 5);
      expect(SemVer.tryParse(' 3.4.5 ')!.minor, 4);
    });

    test('非法字符串返回 null，不退化成「同为 0.0.0」', () {
      for (final bad in ['', '1.2', 'a.b.c', '1.2.3.4', '1..3']) {
        expect(SemVer.tryParse(bad), isNull, reason: '应拒绝「$bad」');
      }
    });

    test('比较：主次补丁、构建号、预发布低于正式版', () {
      expect(SemVer.tryParse('1.0.1')! > SemVer.tryParse('1.0.0')!, isTrue);
      expect(SemVer.tryParse('1.1.0')! > SemVer.tryParse('1.0.9')!, isTrue);
      expect(SemVer.tryParse('2.0.0')! > SemVer.tryParse('1.99.99')!, isTrue);
      // 同号正式版高于预发布版。
      expect(
        SemVer.tryParse('1.0.0')! > SemVer.tryParse('1.0.0-rc.1')!,
        isTrue,
      );
      // 构建号参与比较。
      expect(SemVer.tryParse('1.0.0+2')! > SemVer.tryParse('1.0.0+1')!, isTrue);
      // 相同版本互不小于。
      final a = SemVer.tryParse('7.7.7+27')!;
      final b = SemVer.tryParse('7.7.7+27')!;
      expect(a > b, isFalse);
      expect(a.compareTo(b), 0);
    });

    test('预发布内部：数字标识低于字母标识（SemVer §11）', () {
      expect(
        SemVer.tryParse('1.0.0-alpha')! > SemVer.tryParse('1.0.0-1')!,
        isTrue,
      );
      expect(
        SemVer.tryParse('1.0.0-alpha.2')! > SemVer.tryParse('1.0.0-alpha.1')!,
        isTrue,
      );
    });

    test('AppVersion 与构建号自洽', () {
      expect(AppVersion.currentSemVer.major, 7);
      expect(AppVersion.currentSemVer.build, AppVersion.currentBuild);
      expect(SemVer.tryParse(AppVersion.current), isNotNull);
    });
  });

  group('清单解析', () {
    test('缺少 sha256 或 signature 的产物被丢弃', () {
      final raw = jsonEncode({
        'version': '8.0.0',
        'artifacts': [
          // 正常产物
          {
            'platform': 'linux',
            'arch': 'x64',
            'url': 'https://updates.example.com/a.tar.gz',
            'size': 10,
            'sha256': _sha(),
            'signature': 'sig-ok',
          },
          // 缺 sha256
          {
            'platform': 'windows',
            'url': 'https://updates.example.com/b.zip',
            'signature': 'sig',
          },
          // sha256 长度不对
          {
            'platform': 'macos',
            'url': 'https://updates.example.com/c.zip',
            'sha256': 'abc',
            'signature': 'sig',
          },
          // 缺 signature
          {
            'platform': 'linux',
            'arch': 'arm64',
            'url': 'https://updates.example.com/d.tar.gz',
            'sha256': 'b' * 64,
          },
        ],
      });
      final manifest = UpdateManifest.tryParse(raw)!;
      expect(manifest.artifacts.length, 1);
      expect(manifest.artifacts.single.url, endsWith('a.tar.gz'));
    });

    test('没有任何可验证产物时整体判为无效', () {
      final raw = jsonEncode({
        'version': '8.0.0',
        'artifacts': [
          {'platform': 'linux', 'url': 'https://x/a.tar.gz'},
        ],
      });
      expect(UpdateManifest.tryParse(raw), isNull);
    });

    test('版本无法解析或 artifacts 不是数组时返回 null', () {
      expect(
        UpdateManifest.tryParse(jsonEncode({'version': 'oops', 'artifacts': []})),
        isNull,
      );
      expect(
        UpdateManifest.tryParse(jsonEncode({'version': '1.0.0', 'artifacts': {}})),
        isNull,
      );
      expect(UpdateManifest.tryParse('not json'), isNull);
    });

    test('解析 minVersion、mandatory、keyId 与发布说明', () {
      final manifest = UpdateManifest.tryParse(jsonEncode({
        'version': '8.1.0',
        'releasedAt': '2026-12-01T00:00:00Z',
        'minVersion': '7.0.0',
        'mandatory': true,
        'keyId': 'release-2026',
        'notes': '修复若干问题',
        'artifacts': [
          {
            'platform': 'linux',
            'url': 'https://updates.example.com/a.tar.gz',
            'sha256': _sha(),
            'signature': 'sig',
            'size': 123,
          },
        ],
      }))!;
      expect(manifest.minVersion, '7.0.0');
      expect(manifest.mandatory, isTrue);
      expect(manifest.keyId, 'release-2026');
      expect(manifest.notes, '修复若干问题');
      expect(manifest.releasedAt, DateTime.utc(2026, 12, 1));
    });
  });

  group('检查更新', () {
    test('未配置信任公钥时拒绝检查，不发任何请求', () async {
      var hits = 0;
      final service = UpdateService(
        client: _FakeClient((req) async {
          hits++;
          return _json(req, {'version': '8.0.0', 'artifacts': []});
        }),
        manifestUrl: 'https://updates.example.com/latest.json',
      );
      final result = await service.check();
      expect(result.status, UpdateStatus.failed);
      expect(result.message, contains('未配置更新签名公钥'));
      expect(hits, 0);
    });

    test('清单地址不是 HTTPS 时拒绝（除非显式放开）', () async {
      final service = UpdateService(
        client: _FakeClient((req) async => _json(req, {})),
        manifestUrl: 'http://updates.example.com/latest.json',
        trustedKeys: {'k': _dummyKey()},
      );
      final result = await service.check();
      expect(result.status, UpdateStatus.failed);
      expect(result.message, contains('HTTPS'));

      // allowInsecure 时才放行明文地址（会走到网络层）。
      final insecure = UpdateService(
        client: _FakeClient((req) async => _raw(req, _manifestBody('8.0.0'))),
        manifestUrl: 'http://updates.example.com/latest.json',
        trustedKeys: {'k': _dummyKey()},
        allowInsecure: true,
      );
      final ok = await insecure.check(current: SemVer.tryParse('7.7.7')!);
      expect(ok.status, isNot(UpdateStatus.failed));
    });

    test('已是最新版本时不提示更新', () async {
      final service = UpdateService(
        client: _FakeClient((req) async => _raw(req, _manifestBody('7.7.7'))),
        manifestUrl: 'https://updates.example.com/latest.json',
        trustedKeys: {'k': _dummyKey()},
      );
      final result = await service.check(current: SemVer.tryParse('7.7.7')!);
      expect(result.status, UpdateStatus.upToDate, reason: result.message);
      expect(result.hasUpdate, isFalse);
    });

    test('发现新版时返回 available 与匹配当前平台的产物', () async {
      final service = UpdateService(
        client: _FakeClient((req) async => _raw(req, _manifestBody('8.0.0'))),
        manifestUrl: 'https://updates.example.com/latest.json',
        trustedKeys: {'k': _dummyKey()},
      );
      final result = await service.check(current: SemVer.tryParse('7.7.7')!);
      expect(result.status, UpdateStatus.available);
      expect(result.hasUpdate, isTrue);
      expect(result.manifest!.version.major, 8);
      // 测试环境的平台标签与产物 platform 一致才应选中。
      final expected = UpdateArtifact.hostPlatformForTest;
      expect(result.artifact!.platform, expected);
    });

    test('新版发布但没有当前平台产物时给出明确状态', () async {
      final service = UpdateService(
        client: _FakeClient(
          (req) async => _json(req, {
            'version': '8.0.0',
            'artifacts': [
              {
                'platform': 'plan9',
                'url': 'https://updates.example.com/a.tar.gz',
                'sha256': _sha(),
                'signature': 'sig',
              },
            ],
          }),
        ),
        manifestUrl: 'https://updates.example.com/latest.json',
        trustedKeys: {'k': _dummyKey()},
      );
      final result = await service.check(current: SemVer.tryParse('7.7.7')!);
      expect(result.status, UpdateStatus.unsupportedPlatform);
      expect(result.message, contains('没有适用于当前平台'));
    });

    test('HTTP 失败与清单格式错误都返回 failed，不抛异常', () async {
      final failing = UpdateService(
        client: _FakeClient((req) async => _json(req, {}, status: 500)),
        manifestUrl: 'https://updates.example.com/latest.json',
        trustedKeys: {'k': _dummyKey()},
      );
      final r1 = await failing.check();
      expect(r1.status, UpdateStatus.failed);
      expect(r1.message, contains('HTTP 500'));

      final broken = UpdateService(
        client: _FakeClient((req) async => _raw(req, 'not json')),
        manifestUrl: 'https://updates.example.com/latest.json',
        trustedKeys: {'k': _dummyKey()},
      );
      final r2 = await broken.check();
      expect(r2.status, UpdateStatus.failed);
      expect(r2.message, contains('格式无效'));
    });

    test('当前版本低于 minVersion 时必须升级，即使已是最新号', () async {
      final service = UpdateService(
        client: _FakeClient((req) async => _json(req, {
          'version': '7.7.7',
          'minVersion': '8.0.0',
          'artifacts': [
            {
              'platform': UpdateArtifact.hostPlatformForTest,
              'url': 'https://updates.example.com/a.tar.gz',
              'sha256': _sha(),
              'signature': 'sig',
            },
          ],
        })),
        manifestUrl: 'https://updates.example.com/latest.json',
        trustedKeys: {'k': _dummyKey()},
      );
      final result = await service.check(current: SemVer.tryParse('7.7.7')!);
      expect(result.status, UpdateStatus.available);
      expect(result.message, contains('必须升级'));
    });
  });

  group('下载与验证', () {
    late _KeyPair keys;
    late Directory tmp;

    setUp(() {
      keys = _KeyPair.generate();
      tmp = Directory.systemTemp.createTempSync('a7_update_');
    });

    tearDown(() {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });

    test('摘要与签名都正确时通过，并保留文件', () async {
      final payload = Uint8List.fromList(List<int>.generate(4096, (i) => i % 251));
      final artifact = _artifactOf(payload, keys);
      final service = UpdateService(
        client: _FakeClient((req) async => _bytes(payload)),
        manifestUrl: 'https://updates.example.com/latest.json',
        trustedKeys: {'test-key': keys.publicKeyHex},
      );
      final result = await service.downloadAndVerify(
        artifact: artifact,
        targetDir: tmp.path,
        keyId: 'test-key',
      );
      expect(result.ok, isTrue, reason: result.error);
      expect(result.verifiedDigest, isTrue);
      expect(result.verifiedSignature, isTrue);
      expect(File(result.path).existsSync(), isTrue);
      expect(File(result.path).readAsBytesSync().length, payload.length);
    });

    test('SHA-256 不符时失败并删除已下载文件', () async {
      final payload = Uint8List.fromList(List<int>.filled(256, 1));
      final artifact = _artifactOf(payload, keys);
      // 服务端返回的字节与清单摘要不一致。
      final tampered = Uint8List.fromList(List<int>.filled(256, 2));
      final service = UpdateService(
        client: _FakeClient((req) async => _bytes(tampered)),
        manifestUrl: 'https://updates.example.com/latest.json',
        trustedKeys: {'test-key': keys.publicKeyHex},
      );
      final result = await service.downloadAndVerify(
        artifact: artifact,
        targetDir: tmp.path,
        keyId: 'test-key',
      );
      expect(result.ok, isFalse);
      expect(result.error, contains('SHA-256'));
      expect(_filesIn(tmp), isEmpty, reason: '校验失败不得留下可执行文件');
    });

    test('签名不匹配时失败并删除文件', () async {
      final payload = Uint8List.fromList(List<int>.filled(512, 9));
      final artifact = _artifactOf(payload, keys);
      // 摘要对得上，但用另一把私钥签的内容。
      final other = _KeyPair.generate();
      final wrongSig = other.sign(payload);
      final service = UpdateService(
        client: _FakeClient((req) async => _bytes(payload)),
        manifestUrl: 'https://updates.example.com/latest.json',
        trustedKeys: {'test-key': keys.publicKeyHex},
      );
      final result = await service.downloadAndVerify(
        artifact: UpdateArtifact(
          platform: artifact.platform,
          arch: artifact.arch,
          url: artifact.url,
          size: artifact.size,
          sha256: artifact.sha256,
          signature: wrongSig,
        ),
        targetDir: tmp.path,
        keyId: 'test-key',
      );
      expect(result.ok, isFalse);
      expect(result.error, contains('签名校验失败'));
      expect(_filesIn(tmp), isEmpty);
    });

    test('大小与清单不符时失败，不进入校验阶段', () async {
      final payload = Uint8List.fromList(List<int>.filled(100, 3));
      final artifact = UpdateArtifact(
        platform: UpdateArtifact.hostPlatformForTest,
        arch: 'universal',
        url: 'https://updates.example.com/a.tar.gz',
        size: 999,
        sha256: A7Digest.sha256(payload),
        signature: keys.sign(payload),
      );
      final service = UpdateService(
        client: _FakeClient((req) async => _bytes(payload)),
        manifestUrl: 'https://updates.example.com/latest.json',
        trustedKeys: {'test-key': keys.publicKeyHex},
      );
      final result = await service.downloadAndVerify(
        artifact: artifact,
        targetDir: tmp.path,
        keyId: 'test-key',
      );
      expect(result.ok, isFalse);
      expect(result.error, contains('大小不符'));
      expect(_filesIn(tmp), isEmpty);
    });

    test('未知 keyId 或缺少公钥时拒绝下载', () async {
      final payload = Uint8List.fromList([1, 2, 3]);
      final artifact = _artifactOf(payload, keys);
      final service = UpdateService(
        client: _FakeClient((req) async => _bytes(payload)),
        manifestUrl: 'https://updates.example.com/latest.json',
        trustedKeys: {'test-key': keys.publicKeyHex},
      );
      final unknown = await service.downloadAndVerify(
        artifact: artifact,
        targetDir: tmp.path,
        keyId: 'other-key',
      );
      expect(unknown.ok, isFalse);
      expect(unknown.error, contains('未知的签名密钥'));

      final none = await service.downloadAndVerify(
        artifact: artifact,
        targetDir: tmp.path,
        keyId: '',
      );
      // keyId 为空且只有一把钥匙时会用它；这里换成两把来验证拒绝。
      expect(none.ok, isTrue, reason: '仅一把公钥时应允许空 keyId');

      final twoKeys = UpdateService(
        client: _FakeClient((req) async => _bytes(payload)),
        manifestUrl: 'https://updates.example.com/latest.json',
        trustedKeys: {
          'a': keys.publicKeyHex,
          'b': keys.publicKeyHex,
        },
      );
      final ambiguous = await twoKeys.downloadAndVerify(
        artifact: artifact,
        targetDir: tmp.path,
        keyId: '',
      );
      expect(ambiguous.ok, isFalse);
      expect(ambiguous.error, contains('未配置可信公钥'));
    });

    test('产物地址非 HTTPS 时拒绝下载', () async {
      final payload = Uint8List.fromList([1]);
      final artifact = UpdateArtifact(
        platform: UpdateArtifact.hostPlatformForTest,
        arch: 'universal',
        url: 'http://updates.example.com/a.tar.gz',
        size: 1,
        sha256: A7Digest.sha256(payload),
        signature: keys.sign(payload),
      );
      final service = UpdateService(
        client: _FakeClient((req) async => _bytes(payload)),
        manifestUrl: 'https://updates.example.com/latest.json',
        trustedKeys: {'test-key': keys.publicKeyHex},
      );
      final result = await service.downloadAndVerify(
        artifact: artifact,
        targetDir: tmp.path,
        keyId: 'test-key',
      );
      expect(result.ok, isFalse);
      expect(result.error, contains('HTTPS'));
    });

    test('文件名取自 URL 末段，且剥离路径穿越片段', () async {
      final payload = Uint8List.fromList([5, 5, 5]);
      final artifact = UpdateArtifact(
        platform: UpdateArtifact.hostPlatformForTest,
        arch: 'universal',
        url: 'https://updates.example.com/dl/..%2F..%2Fevil.tar.gz',
        size: payload.length,
        sha256: A7Digest.sha256(payload),
        signature: keys.sign(payload),
      );
      final service = UpdateService(
        client: _FakeClient((req) async => _bytes(payload)),
        manifestUrl: 'https://updates.example.com/latest.json',
        trustedKeys: {'test-key': keys.publicKeyHex},
      );
      final result = await service.downloadAndVerify(
        artifact: artifact,
        targetDir: tmp.path,
        keyId: 'test-key',
      );
      expect(result.ok, isTrue, reason: result.error);
      // 落盘路径必须在 targetDir 之内。
      expect(
        File(result.path).parent.resolveSymbolicLinksSync(),
        Directory(tmp.path).resolveSymbolicLinksSync(),
      );
      expect(result.path.contains('evil'), isTrue);
    });
  });
}

class _KeyPair {
  _KeyPair(this.seed, this.publicKeyHex);

  final Uint8List seed;
  final String publicKeyHex;

  /// 计数器保证每次生成的种子互不相同。
  ///
  /// 早期版本用固定公式生成种子，导致两次 `generate()` 产出的其实是
  /// 同一把密钥，「换一把私钥签名」的用例会被静默判为通过。
  static int _counter = 0;

  factory _KeyPair.generate() {
    final salt = _counter++;
    final seed = Uint8List.fromList(
      List<int>.generate(32, (i) => (i * 37 + 11 + salt * 97) % 256),
    );
    final pub = Ed25519.derivePublicKey(seed);
    final hex = pub.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    return _KeyPair(seed, hex);
  }

  String sign(List<int> message) {
    final sig = Ed25519.sign(
      message: Uint8List.fromList(message),
      seed: seed,
    );
    return sig.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }
}

UpdateArtifact _artifactOf(List<int> payload, _KeyPair keys) => UpdateArtifact(
      platform: UpdateArtifact.hostPlatformForTest,
      arch: 'universal',
      url: 'https://updates.example.com/archive7-8.0.0.tar.gz',
      size: payload.length,
      sha256: A7Digest.sha256(payload),
      signature: keys.sign(payload),
    );

/// 64 位十六进制摘要占位（只要求格式合法，不参与真实校验）。
String _sha() => List<String>.filled(64, 'a').join();

String _manifestBody(String version) => jsonEncode({
      'version': version,
      'artifacts': [
        {
          'platform': UpdateArtifact.hostPlatformForTest,
          'arch': 'universal',
          'url': 'https://updates.example.com/archive7-$version.tar.gz',
          'size': 1024,
          'sha256': _sha(),
          'signature': 'sig',
        },
      ],
    });

/// 一份格式合法但内容任意的 32 字节公钥（仅用于「不走到验签」的用例）。
String _dummyKey() => List<String>.filled(32, 'p').join();

List<File> _filesIn(Directory dir) =>
    dir.listSync().whereType<File>().toList();

class _FakeClient extends http.BaseClient {
  _FakeClient(this._handler);

  final Future<http.StreamedResponse> Function(http.BaseRequest) _handler;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) => _handler(request);
}

http.StreamedResponse _json(
  http.BaseRequest request,
  Object body, {
  int status = 200,
}) =>
    _raw(request, jsonEncode(body), status: status);

http.StreamedResponse _raw(
  http.BaseRequest request,
  String body, {
  int status = 200,
}) {
  final bytes = utf8.encode(body);
  return http.StreamedResponse(
    Stream<List<int>>.value(bytes),
    status,
    // 必须声明长度：http 包据此判断响应体是否完整，
    // 缺省时 check() 读到的 body 会是空串，清单解析必然失败。
    contentLength: bytes.length,
    headers: const {'content-type': 'application/json; charset=utf-8'},
    request: request,
  );
}

http.StreamedResponse _bytes(List<int> payload) => http.StreamedResponse(
      Stream<List<int>>.value(payload),
      200,
      contentLength: payload.length,
    );
