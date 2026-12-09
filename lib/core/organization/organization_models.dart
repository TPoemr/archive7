import 'dart:convert';

import 'package:crypto/crypto.dart';

class OrganizationConfig {
  const OrganizationConfig({
    required this.serverUrl,
    required this.tenantId,
    required this.username,
  });

  final String serverUrl;
  final String tenantId;
  final String username;

  String get normalizedServerUrl => serverUrl.replaceFirst(RegExp(r'/+$'), '');

  String get credentialTarget {
    final digest = sha256
        .convert(utf8.encode('$normalizedServerUrl\n$tenantId\n$username'));
    return 'archive7-organization-${digest.toString()}';
  }

  String? get validationError {
    final uri = Uri.tryParse(normalizedServerUrl);
    if (uri == null ||
        !uri.hasScheme ||
        !uri.hasAuthority ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.fragment.isNotEmpty ||
        uri.query.isNotEmpty ||
        (uri.path.isNotEmpty && uri.path != '/')) {
      return '请输入组织 API 根地址，例如 https://archive.example.com';
    }
    if (uri.scheme != 'https' &&
        !(uri.scheme == 'http' &&
            (uri.host == '127.0.0.1' || uri.host == 'localhost'))) {
      return '组织 API 必须使用 HTTPS；仅本机回环地址允许 HTTP';
    }
    if (!RegExp(
            r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$')
        .hasMatch(tenantId)) {
      return '租户 ID 必须是完整的 UUID';
    }
    if (username.trim().isEmpty) {
      return '请输入账号';
    }
    return null;
  }

  Map<String, Object?> toJson() => {
        'serverUrl': normalizedServerUrl,
        'tenantId': tenantId,
        'username': username,
      };

  factory OrganizationConfig.fromJson(Map<String, dynamic> json) {
    final config = OrganizationConfig(
      serverUrl: json['serverUrl'] as String,
      tenantId: json['tenantId'] as String,
      username: json['username'] as String,
    );
    if (config.validationError != null) {
      throw const FormatException('Invalid organization configuration');
    }
    return config;
  }
}

class OrganizationTokens {
  const OrganizationTokens({
    required this.accessToken,
    required this.refreshToken,
    required this.expiresAt,
  });

  final String accessToken;
  final String refreshToken;
  final DateTime expiresAt;

  bool get isAccessTokenUsable => expiresAt
      .isAfter(DateTime.now().toUtc().add(const Duration(seconds: 30)));

  Map<String, Object?> toJson() => {
        'accessToken': accessToken,
        'refreshToken': refreshToken,
        'expiresAt': expiresAt.toUtc().toIso8601String(),
      };

  factory OrganizationTokens.fromJson(Map<String, dynamic> json) {
    final accessToken = json['accessToken'];
    final refreshToken = json['refreshToken'];
    final expiresAt = DateTime.tryParse(json['expiresAt']?.toString() ?? '');
    if (accessToken is! String ||
        accessToken.isEmpty ||
        refreshToken is! String ||
        refreshToken.isEmpty ||
        expiresAt == null) {
      throw const FormatException('Invalid organization tokens');
    }
    return OrganizationTokens(
      accessToken: accessToken,
      refreshToken: refreshToken,
      expiresAt: expiresAt.toUtc(),
    );
  }

  factory OrganizationTokens.fromResponse(Map<String, dynamic> json) =>
      OrganizationTokens.fromJson(json);
}

class OrganizationIdentity {
  const OrganizationIdentity({
    required this.tenantId,
    required this.organizationId,
    required this.identityId,
    required this.displayName,
    required this.roles,
  });

  final String tenantId;
  final String organizationId;
  final String identityId;
  final String displayName;
  final Set<String> roles;

  factory OrganizationIdentity.fromJson(Map<String, dynamic> json) =>
      OrganizationIdentity(
        tenantId: json['tenantId'] as String,
        organizationId: json['organizationId'] as String,
        identityId: json['identityId'] as String,
        displayName: json['displayName'] as String,
        roles: (json['roles'] as List).cast<String>().toSet(),
      );
}

class OrganizationArchive {
  const OrganizationArchive({
    required this.id,
    required this.repositoryId,
    required this.accessionId,
    required this.archiveNumber,
    required this.title,
    required this.description,
    required this.accessLevel,
    required this.createdAt,
  });

  final String id;
  final String repositoryId;
  final String accessionId;
  final String archiveNumber;
  final String title;
  final String description;
  final String accessLevel;
  final DateTime createdAt;

  factory OrganizationArchive.fromJson(Map<String, dynamic> json) =>
      OrganizationArchive(
        id: json['id'] as String,
        repositoryId: json['repositoryId'] as String,
        accessionId: json['accessionId'] as String,
        archiveNumber: json['archiveNumber'] as String,
        title: json['title'] as String,
        description: json['description'] as String? ?? '',
        accessLevel: json['accessLevel'] as String? ?? 'internal',
        createdAt: DateTime.parse(json['createdAt'] as String).toUtc(),
      );
}

class OrganizationException implements Exception {
  const OrganizationException(this.message, {this.statusCode});

  final String message;
  final int? statusCode;

  @override
  String toString() => message;
}
