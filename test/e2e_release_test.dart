import 'dart:convert';
import 'dart:io';

import 'package:archive7/core/preset/preset_repository.dart';
import 'package:archive7/core/update/release_config.dart';
import 'package:archive7/core/update/update_installer.dart';
import 'package:archive7/core/update/update_service.dart';
import 'package:archive7/core/update/version.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

/// 本地自建发布链路端到端验证（真实资产 + 进程内 HTTP 服务）。
///
/// 沙箱网络命名空间隔离，服务与客户端必须在同一进程，因此写成集成测试。
void main() {
  test('真实资产：更新检查 → 双校验 → 市场验签 → 安装 → 回滚',
      timeout: const Timeout(Duration(minutes: 3)), () async {
    final out = Directory('tool/release_out');
    if (!out.existsSync()) {
      // 资产由 python3 tool/release_assets.py 生成；未生成时不制造假阳性。
      return;
    }
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final base = 'http://127.0.0.1:${server.port}';
    final manifest = jsonDecode(
      File('${out.path}/latest.json').readAsStringSync(),
    ) as Map;
    for (final artifact in manifest['artifacts'] as List) {
      final uri = Uri.parse(artifact['url'].toString());
      artifact['url'] = '$base${uri.path}';
      final rawDelta = artifact['delta'];
      if (rawDelta is Map) {
        final dUri = Uri.parse(rawDelta['url'].toString());
        rawDelta['url'] = '$base${dUri.path}';
      }
    }
    final rewritten = jsonEncode(manifest);
    server.listen((req) async {
      final name = req.uri.pathSegments.last;
      final bytes = name == 'latest.json'
          ? utf8.encode(rewritten)
          : await File('${out.path}/$name').readAsBytes();
      req.response.headers.contentType = ContentType(
        'application',
        name.endsWith('.json') ? 'json' : 'octet-stream',
      );
      req.response.add(bytes);
      await req.response.close();
    });

    final client = http.Client();
    final service = UpdateService(
      client: client,
      manifestUrl: '$base/latest.json',
    );
    try {
      final check = await service.check(current: SemVer.tryParse('7.7.6'));
      expect(check.status, UpdateStatus.available, reason: check.message);
      expect(check.artifact, isNotNull);
      expect(check.manifest!.keyId, ReleaseConfig.keyId);

      final tmp = await Directory.systemTemp.createTemp('a7_e2e_update_');
      final dl = await service.downloadAndVerify(
        artifact: check.artifact!,
        targetDir: tmp.path,
        keyId: check.manifest!.keyId,
      );
      expect(dl.ok, isTrue, reason: dl.error);
      expect(dl.verifiedDigest, isTrue);
      expect(dl.verifiedSignature, isTrue);

      // 若发布资产带增量补丁，验证补丁 + 基准包能重建同一份完整包。
      final delta = check.artifact!.delta;
      final basePackage = File('tool/release_out/base-bundle.tar.gz');
      if (delta != null && await basePackage.exists()) {
        final patched = await service.downloadDeltaAndApply(
          artifact: check.artifact!,
          delta: delta,
          basePath: basePackage.path,
          targetDir: tmp.path,
          keyId: check.manifest!.keyId,
        );
        expect(patched.ok, isTrue, reason: patched.error);
        expect(patched.verifiedDigest, isTrue);
        expect(patched.verifiedSignature, isTrue);
      }

      final market = await PresetRepository(client: client)
          .fetchSnapshot('$base/presets.json');
      expect(market.signatureStatus, MarketSignatureStatus.verified);
      expect(market.entries, isNotEmpty);

      // 用真实归档验证应用内安装替换和回滚。
      final root = Directory('${tmp.path}/installed')
        ..createSync(recursive: true);
      File('${root.path}/archive7').writeAsStringSync('OLD');
      File('${root.path}/lib/libapp.so').createSync(recursive: true);
      File('${root.path}/data/flutter_assets/AssetManifest.json')
        ..createSync(recursive: true)
        ..writeAsStringSync('{}');
      final installer = UpdateInstaller(installRoot: root.path);
      final installed = await installer.installTarGz(
        dl.path,
        versionLabel: check.manifest!.version.toString(),
      );
      expect(installed.ok, isTrue, reason: installed.message);
      expect(File('${root.path}/lib/libapp.so').lengthSync(), greaterThan(0));
      expect(
        File('${root.path}/archive7').readAsBytesSync(),
        isNot(utf8.encode('OLD')),
      );

      final rolled = await installer.rollback(installed.backupPath);
      expect(rolled.ok, isTrue, reason: rolled.message);
      expect(File('${root.path}/archive7').readAsStringSync(), 'OLD');
      await tmp.delete(recursive: true);
    } finally {
      client.close();
      await server.close(force: true);
    }
  }, skip: !Platform.isLinux);
}
