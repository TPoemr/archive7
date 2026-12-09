import 'package:flutter/foundation.dart';

/// 发布信任根配置。
///
/// 开发构建默认指向本机服务；Release 构建必须通过 --dart-define 注入
/// HTTPS 清单/市场地址、密钥 ID 和 Ed25519 公钥。未配置时更新与工具
/// 签名校验会失败关闭，绝不会回退到 localhost。
class ReleaseConfig {
  ReleaseConfig._();

  static const String keyId = String.fromEnvironment(
    'A7_RELEASE_KEY_ID',
    defaultValue: kReleaseMode ? '' : 'a7-local-release',
  );

  static const String manifestUrl = String.fromEnvironment(
    'A7_MANIFEST_URL',
    defaultValue: kReleaseMode ? '' : 'http://127.0.0.1:8765/latest.json',
  );

  static const String presetMarketUrl = String.fromEnvironment(
    'A7_PRESET_MARKET_URL',
    defaultValue: kReleaseMode ? '' : 'http://127.0.0.1:8765/presets.json',
  );

  static const String publicKeyHex = String.fromEnvironment(
    'A7_RELEASE_PUBLIC_KEY_HEX',
    defaultValue: kReleaseMode
        ? ''
        : '1c59a9ccfa3a45eafbd8305ffda7eaaf9ff7a86ae7287b14f2e32ca4dfa5c0a3',
  );

  static bool get isDevelopment =>
      !kReleaseMode &&
      manifestUrl.startsWith('http://127.0.0.1:') &&
      presetMarketUrl.startsWith('http://127.0.0.1:');

  static bool get isConfigured =>
      keyId.isNotEmpty &&
      manifestUrl.isNotEmpty &&
      presetMarketUrl.isNotEmpty &&
      RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(publicKeyHex);

  static Map<String, String> get trustedKeys =>
      keyId.isNotEmpty && publicKeyHex.isNotEmpty
          ? {keyId: publicKeyHex}
          : const {};

  static bool isValidProductionConfig({
    required String keyId,
    required String manifestUrl,
    required String presetMarketUrl,
    required String publicKeyHex,
  }) {
    if (keyId.trim().isEmpty ||
        !RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(publicKeyHex)) {
      return false;
    }
    for (final raw in [manifestUrl, presetMarketUrl]) {
      final uri = Uri.tryParse(raw);
      if (uri == null || uri.scheme != 'https' || uri.host.isEmpty) {
        return false;
      }
      if (uri.host == '127.0.0.1' ||
          uri.host == 'localhost' ||
          uri.host == '::1') {
        return false;
      }
    }
    return true;
  }
}
