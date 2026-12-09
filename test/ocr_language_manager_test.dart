import 'dart:io';
import 'dart:typed_data';

import 'package:archive7/core/crypto/a7_digest.dart';
import 'package:archive7/core/search/ocr_language_catalog.dart';
import 'package:archive7/core/state/app_paths.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

void main() {
  late Directory temp;
  late OcrLanguagePack pack;
  late OcrDownloadSource source;

  const testCode = 'tst';
  late Uint8List testBytes;
  late String testSha;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('a7_ocr_pack_test_');
    AppPaths.overrideDataDir = temp.path;
    testBytes = Uint8List.fromList(List<int>.generate(512, (i) => i % 251));
    testSha = A7Digest.sha256(testBytes);
    pack = OcrLanguagePack(
      code: testCode,
      label: '测试语言',
      model: OcrModel.fast,
      size: testBytes.length,
      sha256: testSha,
    );
    source = OcrDownloadSource.custom(
      'https://tessdata.example.com/{repo}/{lang}.traineddata',
    );
  });

  tearDown(() async {
    AppPaths.overrideDataDir = null;
    try {
      await temp.delete(recursive: true);
    } catch (_) {}
  });

  http.StreamedResponse response(
    http.BaseRequest request,
    List<int> body, {
    int status = 200,
  }) =>
      http.StreamedResponse(
        Stream<List<int>>.value(body),
        status,
        contentLength: body.length,
        request: request,
      );

  test('下载成功：校验通过后原子落盘到用户数据目录', () async {
    final client = _FakeClient((req) async => response(req, testBytes));
    final manager = OcrLanguageManager(client: client);
    final result = await manager.install(pack, source: source);
    expect(result.ok, isTrue, reason: result.error);
    final installed = File('${OcrLanguageCatalog.installDir}/${pack.fileName}');
    expect(await installed.exists(), isTrue);
    expect(A7Digest.sha256(await installed.readAsBytes()), testSha);
    manager.dispose();
  });

  test('SHA-256 不符：拒绝安装并清理临时文件', () async {
    final altered = List<int>.from(testBytes);
    altered[0] = 255;
    final client =
        _FakeClient((req) async => response(req, Uint8List.fromList(altered)));
    final manager = OcrLanguageManager(client: client);
    final result = await manager.install(pack, source: source);
    expect(result.ok, isFalse);
    expect(result.error, contains('SHA-256'));
    expect(
      File('${OcrLanguageCatalog.installDir}/${pack.fileName}').existsSync(),
      isFalse,
    );
    expect(
      File('${OcrLanguageCatalog.installDir}/${pack.fileName}.download')
          .existsSync(),
      isFalse,
    );
    manager.dispose();
  });

  test('大小不符：拒绝安装', () async {
    final client = _FakeClient(
      (req) async => response(req, testBytes.sublist(0, 10)),
    );
    final manager = OcrLanguageManager(client: client);
    final result = await manager.install(pack, source: source);
    expect(result.ok, isFalse);
    expect(result.error, contains('大小不符'));
    manager.dispose();
  });

  test('HTTP 错误：拒绝安装并提示切换源', () async {
    final client =
        _FakeClient((req) async => response(req, testBytes, status: 404));
    final manager = OcrLanguageManager(client: client);
    final result = await manager.install(pack, source: source);
    expect(result.ok, isFalse);
    expect(result.error, contains('404'));
    expect(result.error, contains('切换下载源'));
    manager.dispose();
  });

  test('重复安装幂等：已装且校验通过时不再请求网络', () async {
    final dir = Directory(OcrLanguageCatalog.installDir);
    await dir.create(recursive: true);
    await File('${dir.path}/${pack.fileName}').writeAsBytes(testBytes);

    var called = 0;
    final client = _FakeClient((req) async {
      called++;
      return response(req, testBytes);
    });
    final manager = OcrLanguageManager(client: client);
    final result = await manager.install(pack, source: source);
    expect(result.ok, isTrue);
    expect(called, 0, reason: '已安装且校验通过不应重复下载');
    manager.dispose();
  });

  test('已装但损坏：重新下载覆盖', () async {
    final dir = Directory(OcrLanguageCatalog.installDir);
    await dir.create(recursive: true);
    await File('${dir.path}/${pack.fileName}')
        .writeAsBytes(Uint8List.fromList([1, 2, 3]));

    final client = _FakeClient((req) async => response(req, testBytes));
    final manager = OcrLanguageManager(client: client);
    final result = await manager.install(pack, source: source);
    expect(result.ok, isTrue);
    expect(
      A7Digest.sha256(await File('${dir.path}/${pack.fileName}').readAsBytes()),
      testSha,
    );
    manager.dispose();
  });

  test('verify/uninstall：校验与删除行为正确', () async {
    final dir = Directory(OcrLanguageCatalog.installDir);
    await dir.create(recursive: true);
    final file = File('${dir.path}/${pack.fileName}');
    final manager = OcrLanguageManager(
      client: _FakeClient((req) async => response(req, testBytes)),
    );

    expect(await manager.verify(pack), isFalse);
    await file.writeAsBytes(testBytes);
    expect(await manager.verify(pack), isTrue);
    expect(await manager.uninstall('tst'), isTrue);
    expect(await manager.verify(pack), isFalse);
    manager.dispose();
  });

  test('下载源 URL 模板按模型仓库与语言正确展开', () {
    final chi = OcrLanguageCatalog.find('chi_sim', OcrModel.fast)!;
    final best = OcrLanguageCatalog.find('chi_sim', OcrModel.best)!;
    expect(
      OcrDownloadSource.ghproxyNet.urlFor(chi),
      contains('/tessdata_fast/main/chi_sim.traineddata'),
    );
    expect(
      OcrDownloadSource.jsdelivr.urlFor(best),
      contains('/tessdata_best@main/chi_sim.traineddata'),
    );
    final custom = OcrDownloadSource.custom(
      'https://mirror.example.com/{repo}/{lang}.traineddata',
    );
    expect(
      custom.urlFor(chi),
      'https://mirror.example.com/tessdata_fast/chi_sim.traineddata',
    );
  });

  test('下载源校验：必须 HTTPS 且含 {repo} 与 {lang}', () {
    expect(OcrDownloadSource.custom('http://x/{repo}/{lang}').validate(),
        contains('HTTPS'));
    expect(OcrDownloadSource.custom('https://x/foo').validate(),
        contains('{repo}'));
    expect(
      OcrDownloadSource.custom('https://x/{repo}/{lang}').validate(),
      isNull,
    );
    for (final preset in OcrDownloadSource.presets) {
      expect(preset.validate(), isNull, reason: preset.label);
    }
  });

  test('清单：三种模型 × 两种语言，SHA-256 与大小齐全', () {
    expect(OcrLanguageCatalog.packs.length, 6);
    for (final pack in OcrLanguageCatalog.packs) {
      expect(pack.sha256.length, 64, reason: '${pack.code}/${pack.model.name}');
      expect(pack.size, greaterThan(1000000));
      expect(pack.fileName, '${pack.code}.traineddata');
    }
    for (final model in OcrModel.values) {
      expect(OcrLanguageCatalog.find('chi_sim', model), isNotNull);
      expect(OcrLanguageCatalog.find('eng', model), isNotNull);
    }
    expect(OcrLanguageCatalog.forLanguage('chi_sim').length, 3);
  });

  test('installedModel：无文件返回 null，未知摘要归为标准包', () async {
    final dir = Directory(OcrLanguageCatalog.installDir);
    await dir.create(recursive: true);
    final fast = OcrLanguageCatalog.find('chi_sim', OcrModel.fast)!;

    expect(OcrLanguageCatalog.installedModel('chi_sim'), isNull);
    await File('${dir.path}/chi_sim.traineddata')
        .writeAsBytes(Uint8List.fromList(List<int>.filled(fast.size, 0)));
    // 摘要不匹配任何模型（用户手动放入的旧包）时归为标准。
    expect(OcrLanguageCatalog.installedModel('chi_sim'), OcrModel.standard);
  });
}

class _FakeClient extends http.BaseClient {
  _FakeClient(this._handler);

  final Future<http.StreamedResponse> Function(http.BaseRequest) _handler;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) => _handler(request);
}
