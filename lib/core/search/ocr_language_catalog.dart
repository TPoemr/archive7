import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../crypto/a7_digest.dart';
import '../state/app_paths.dart';

/// OCR 模型类型。三种模型使用相同的 traineddata 文件名，
/// 因此同一语言同时只能安装一种模型，切换即覆盖。
enum OcrModel {
  fast(
    'tessdata_fast',
    '快速',
    '8-bit 整数模型：体积最小（2-4 MB）、速度最快，精度略低。多数用户首选。',
  ),
  standard(
    'tessdata',
    '标准',
    '含旧版 Legacy + LSTM 双引擎数据：体积最大（中英各 20-44 MB），精度低于最佳。',
  ),
  best(
    'tessdata_best',
    '最佳',
    '纯浮点 LSTM：精度最高、速度较慢，体积居中（12-15 MB），比标准小。',
  );

  const OcrModel(this.repo, this.label, this.description);

  /// 官方仓库名，用于拼接下载 URL。
  final String repo;
  final String label;
  final String description;
}

/// 一个可下载的 OCR 语言包（语言 × 模型）。
class OcrLanguagePack {
  const OcrLanguagePack({
    required this.code,
    required this.label,
    required this.model,
    required this.size,
    required this.sha256,
  });

  final String code;
  final String label;
  final OcrModel model;
  final int size;
  final String sha256;

  /// tesseract 只按文件名找语言，三种模型共用同一文件名。
  String get fileName => '$code.traineddata';

  String get sizeLabel => '${(size / 1024 / 1024).toStringAsFixed(1)} MB';
}

/// 下载源定义：URL 模板含 `{repo}` 与 `{lang}` 占位符。
class OcrDownloadSource {
  const OcrDownloadSource({
    required this.id,
    required this.label,
    required this.urlTemplate,
    this.isCustom = false,
  });

  final String id;
  final String label;
  final String urlTemplate;
  final bool isCustom;

  static const official = OcrDownloadSource(
    id: 'official',
    label: '官方 GitHub',
    urlTemplate:
        'https://raw.githubusercontent.com/tesseract-ocr/{repo}/main/{lang}.traineddata',
  );
  static const ghproxyNet = OcrDownloadSource(
    id: 'ghproxy.net',
    label: 'ghproxy.net 镜像',
    urlTemplate:
        'https://ghproxy.net/https://raw.githubusercontent.com/tesseract-ocr/{repo}/main/{lang}.traineddata',
  );
  static const ghProxyCom = OcrDownloadSource(
    id: 'gh-proxy.com',
    label: 'gh-proxy.com 镜像',
    urlTemplate:
        'https://gh-proxy.com/https://raw.githubusercontent.com/tesseract-ocr/{repo}/main/{lang}.traineddata',
  );
  static const jsdelivr = OcrDownloadSource(
    id: 'jsdelivr',
    label: 'jsDelivr 镜像',
    urlTemplate:
        'https://fastly.jsdelivr.net/gh/tesseract-ocr/{repo}@main/{lang}.traineddata',
  );

  static const presets = <OcrDownloadSource>[
    ghproxyNet,
    ghProxyCom,
    jsdelivr,
    official,
  ];

  static OcrDownloadSource byId(String id) {
    for (final source in presets) {
      if (source.id == id) return source;
    }
    return ghproxyNet;
  }

  static OcrDownloadSource custom(String urlTemplate) => OcrDownloadSource(
        id: 'custom',
        label: '自定义',
        urlTemplate: urlTemplate.trim(),
        isCustom: true,
      );

  /// 校验模板合法性：必须 HTTPS 且含两个占位符。
  String? validate() {
    final uri = Uri.tryParse(urlTemplate);
    if (uri == null || !uri.hasAuthority || uri.scheme != 'https') {
      return '下载源必须是 HTTPS 地址';
    }
    if (!urlTemplate.contains('{repo}') || !urlTemplate.contains('{lang}')) {
      return '地址需包含 {repo} 与 {lang} 占位符';
    }
    return null;
  }

  String urlFor(OcrLanguagePack pack) => urlTemplate
      .replaceAll('{repo}', pack.model.repo)
      .replaceAll('{lang}', pack.code);
}

/// OCR 语言包静态清单。
class OcrLanguageCatalog {
  OcrLanguageCatalog._();

  /// 所有可下载组合。所有 SHA-256 均来自官方仓库真实文件下载实测。
  static const List<OcrLanguagePack> packs = <OcrLanguagePack>[
    OcrLanguagePack(
      code: 'chi_sim',
      label: '简体中文',
      model: OcrModel.fast,
      size: 2469156,
      sha256: 'a5fcb6f0db1e1d6d8522f39db4e848f05984669172e584e8d76b6b3141e1f730',
    ),
    OcrLanguagePack(
      code: 'eng',
      label: '英语',
      model: OcrModel.fast,
      size: 4113088,
      sha256: '7d4322bd2a7749724879683fc3912cb542f19906c83bcc1a52132556427170b2',
    ),
    OcrLanguagePack(
      code: 'chi_sim',
      label: '简体中文',
      model: OcrModel.standard,
      size: 44366093,
      sha256: 'fc05d89ab31d8b4e226910f16a8bcbf78e43bae3e2580bb5feefd052efdab363',
    ),
    OcrLanguagePack(
      code: 'eng',
      label: '英语',
      model: OcrModel.standard,
      size: 23466654,
      sha256: 'daa0c97d651c19fba3b25e81317cd697e9908c8208090c94c3905381c23fc047',
    ),
    OcrLanguagePack(
      code: 'chi_sim',
      label: '简体中文',
      model: OcrModel.best,
      size: 13077423,
      sha256: '4fef2d1306c8e87616d4d3e4c6c67faf5d44be3342290cf8f2f0f6e3aa7e735b',
    ),
    OcrLanguagePack(
      code: 'eng',
      label: '英语',
      model: OcrModel.best,
      size: 15400601,
      sha256: '8280aed0782fe27257a68ea10fe7ef324ca0f8d85bd2fd145d1c2b560bcb66ba',
    ),
  ];

  /// 用户下载的语言包目录（可写，位于 XDG 数据目录）。
  static String get installDir => '${AppPaths.ensureDataDir()}/tessdata';

  static OcrLanguagePack? find(String code, OcrModel model) {
    for (final pack in packs) {
      if (pack.code == code && pack.model == model) return pack;
    }
    return null;
  }

  static List<OcrLanguagePack> forLanguage(String code) =>
      packs.where((p) => p.code == code).toList();

  /// 按当前文件摘要判断该语言已安装的是哪个模型。
  static OcrModel? installedModel(String code) {
    final file = File('$installDir/$code.traineddata');
    if (!file.existsSync()) return null;
    try {
      final sha = A7Digest.sha256(file.readAsBytesSync()).toLowerCase();
      for (final pack in packs) {
        if (pack.code == code && pack.sha256.toLowerCase() == sha) {
          return pack.model;
        }
      }
      // 文件存在但不属于任何已知模型（例如用户手动放入的旧包）。
      return OcrModel.standard;
    } catch (_) {
      return null;
    }
  }
}

/// 一次语言包下载/安装的结果。
class OcrPackResult {
  const OcrPackResult({required this.ok, this.error, this.path});

  final bool ok;
  final String? error;
  final String? path;

  static const success = OcrPackResult(ok: true);
}

/// 语言包下载管理器。
class OcrLanguageManager {
  OcrLanguageManager({http.Client? client})
      : _client = client,
        _ownsClient = client == null;

  final http.Client? _client;
  final bool _ownsClient;

  /// 释放本管理器自行创建的 HTTP 客户端。
  void dispose() {
    if (_ownsClient) _client?.close();
  }

  /// 下载并安装。已装同模型且校验通过则幂等跳过；
  /// 已装其他模型则覆盖（tesseract 按文件名找语言，无法共存）。
  Future<OcrPackResult> install(
    OcrLanguagePack pack, {
    required OcrDownloadSource source,
    void Function(int done, int total)? onProgress,
    Duration timeout = const Duration(minutes: 5),
  }) async {
    final validation = source.validate();
    if (validation != null) {
      return OcrPackResult(ok: false, error: validation);
    }

    final dir = Directory(OcrLanguageCatalog.installDir);
    if (!dir.existsSync()) {
      try {
        await dir.create(recursive: true);
      } catch (e) {
        return OcrPackResult(ok: false, error: '无法创建语言包目录：$e');
      }
    }

    final target = File('${dir.path}/${pack.fileName}');
    if (target.existsSync()) {
      try {
        final existing = await target.readAsBytes();
        if (A7Digest.sha256(existing).toLowerCase() ==
            pack.sha256.toLowerCase()) {
          return OcrPackResult(ok: true, path: target.path);
        }
      } catch (_) {}
    }

    final uri = Uri.tryParse(source.urlFor(pack));
    if (uri == null || !uri.hasAuthority || uri.scheme != 'https') {
      return const OcrPackResult(ok: false, error: '语言包必须通过 HTTPS 下载');
    }

    final tmp = File('${dir.path}/${pack.fileName}.download');
    final client = _client ?? http.Client();
    try {
      final request = http.Request('GET', uri);
      final streamed = await client.send(request).timeout(timeout);
      if (streamed.statusCode < 200 || streamed.statusCode >= 300) {
        return OcrPackResult(
          ok: false,
          error: '下载失败：HTTP ${streamed.statusCode}（可尝试切换下载源）',
        );
      }

      final total = streamed.contentLength ?? pack.size;
      final sink = tmp.openWrite();
      final digestInput = BytesBuilder(copy: false);
      var done = 0;
      onProgress?.call(0, total);
      try {
        await for (final chunk in streamed.stream) {
          sink.add(chunk);
          digestInput.add(chunk);
          done += chunk.length;
          if (pack.size > 0 && done > pack.size * 2) {
            await sink.close();
            await _safeDelete(tmp);
            return const OcrPackResult(
                ok: false, error: '下载体积超过上限，已中止');
          }
          onProgress?.call(done, total);
        }
      } finally {
        await sink.close();
      }

      if (pack.size > 0 && done != pack.size) {
        await _safeDelete(tmp);
        return OcrPackResult(
            ok: false,
            error: '大小不符：清单 ${pack.size} 字节，实际 $done 字节');
      }
      final actual = A7Digest.sha256(digestInput.toBytes());
      if (actual.toLowerCase() != pack.sha256.toLowerCase()) {
        await _safeDelete(tmp);
        return const OcrPackResult(
            ok: false, error: 'SHA-256 校验失败，文件可能被篡改');
      }

      try {
        await tmp.rename(target.path);
      } on FileSystemException {
        await target.writeAsBytes(await tmp.readAsBytes());
        await _safeDelete(tmp);
      }
      return OcrPackResult(ok: true, path: target.path);
    } on TimeoutException {
      await _safeDelete(tmp);
      return const OcrPackResult(ok: false, error: '下载超时（可尝试切换下载源）');
    } catch (e) {
      await _safeDelete(tmp);
      return OcrPackResult(ok: false, error: '下载失败：$e（可尝试切换下载源）');
    }
  }

  /// 删除某语言已安装的语言包（不区分模型）。
  Future<bool> uninstall(String code) async {
    final file = File('${OcrLanguageCatalog.installDir}/$code.traineddata');
    try {
      if (await file.exists()) await file.delete();
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<bool> verify(OcrLanguagePack pack) async {
    final file = File('${OcrLanguageCatalog.installDir}/${pack.fileName}');
    if (!await file.exists()) return false;
    try {
      final bytes = await file.readAsBytes();
      return A7Digest.sha256(bytes).toLowerCase() == pack.sha256.toLowerCase();
    } catch (_) {
      return false;
    }
  }

  static Future<void> _safeDelete(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }
}
